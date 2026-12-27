from collections import Counter, defaultdict
from datetime import timedelta
from typing import Annotated, Literal
from urllib.parse import urlencode

import httpx
from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import func, or_, select, text
from sqlalchemy.orm import aliased

from app.api.routes.dsh_proxy import _build_bridge_headers, _upstream_http_url, resolve_access
from app.api.routes.dsh_reports import (
    InternalToken, ReportOrigin, _check_bridge, _report_base, _report_category, public_route_url,
)
from app.core.dependencies import CurrentUser, CurrentSettings, DbSession
from app.models.audit import AuditLog
from app.models.auth import User, UserStatus, SystemRole
from app.models.notification import NotificationType
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNoteSourceType
from app.models.todo import local_now
from app.schemas.team import TeamNoteCreate
from app.services import external_notification_service, notification_dispatcher, team_note_service
from app.services.markdown_import_service import MarkdownImportError, parse_markdown
from app.services.review_author_service import (
    authors_match_user,
    extract_employee_no,
    issue_belongs_to_user,
    match_user_for_author,
    match_users_for_authors,
)
from app.services.review_ledger_service import (
    Issue, Run, Topic, Occurrence, Question, Submission, Short, add_issue, ingest, metrics, breakdown, parse_authors,
)

DecisionReason = Literal["PROJECT_CONTEXT", "FRAMEWORK_GUARD", "INTERNAL_STANDARD", "AI_MISREAD", "OTHER"]
REASON_LABELS: dict[str, str] = {
    "FRAMEWORK_GUARD": "上游/网关/框架已统一兜底",
    "INTERNAL_STANDARD": "符合内部设计规范",
    "PROJECT_CONTEXT": "项目背景 / 业务有意为之",
    "AI_MISREAD": "AI 误读了代码",
    "OTHER": "其他原因",
}
CONVENTION_REASONS = ("FRAMEWORK_GUARD", "INTERNAL_STANDARD", "PROJECT_CONTEXT")
DEFAULT_REVIEW_DAYS = 30
NOISY_MIN_DECIDED = 5
NOISY_FP_THRESHOLD = 0.25
MECHANICAL_MIN_COUNT = 3
MECHANICAL_CATEGORIES = {"规范", "代码规范", "日志", "注释", "风格", "隐性规格", "命名", "格式"}

router = APIRouter(tags=["reviews"])


def teams(user):
    query = select(Team).where(Team.status == TeamStatus.ACTIVE)
    if user.system_role != SystemRole.ROOT:
        query = query.join(TeamMember).where(TeamMember.user_id == user.id, TeamMember.status == TeamMemberStatus.ACTIVE)
    return query


def accessible(db, user, model, key, lock=False):
    query = select(model).where(model.id == key, model.team_id.in_(teams(user).with_only_columns(Team.id)))
    obj = db.scalar(query.with_for_update() if lock else query)
    if not obj:
        raise HTTPException(403, "无权访问此评审")
    return obj


def begin_write(db):
    if db.get_bind().dialect.name == "sqlite" and not db.connection().connection.driver_connection.in_transaction:
        db.execute(text("BEGIN IMMEDIATE"))


class Chat(Submission):
    sender_id: str = Field(max_length=36)
    team_name: Short


@router.post("/dsh/reviews/ingest", include_in_schema=False)
def chat(payload: Chat, db: DbSession, settings: CurrentSettings, internal_token: InternalToken = None,
         report_origin: ReportOrigin = None):
    _check_bridge(settings, internal_token)
    base = _report_base(settings, report_origin)
    begin_write(db)
    user = db.get(User, payload.sender_id)
    if not user or user.status != UserStatus.ACTIVE:
        raise HTTPException(403, "账号不可用")
    targets = db.scalars(teams(user).where(Team.name == payload.team_name).with_for_update()).all()
    if len(targets) != 1:
        raise HTTPException(403 if not targets else 409, "请核对可访问的团队全名")
    run = ingest(db, targets[0].id, payload, "CHAT", user.id)
    path = "/reviews?run=" + run.id
    result = dict(ok=True, run_id=run.id, idempotency_key=payload.idempotency_key,
                  url=base + path if base else public_route_url(path, settings))
    db.commit()
    return result


@router.post("/reviews/runs")
def manual(payload: Submission, team_id: str, user: CurrentUser, db: DbSession):
    begin_write(db)
    if not db.scalar(teams(user).where(Team.id == team_id).with_for_update()):
        raise HTTPException(403, "团队不可访问")
    result = ingest(db, team_id, payload, "MANUAL", user.id)
    key = result.id
    db.commit()
    return {"run_id": key}


def filters(user: CurrentUser, db: DbSession, team_id: str = "", review_type: str = "", env_code: str = "",
            days: int = 0, topic_id: str = "", branch: str = "", q: str = ""):
    available = {t.id: t.name for t in db.scalars(teams(user).order_by(Team.name))}
    if team_id and team_id not in available:
        raise HTTPException(403, "团队不可访问")
    if days not in (0, 7, 30, 90):
        raise HTTPException(422, "时间范围无效")
    clauses = [Topic.team_id.in_([team_id] if team_id else available.keys())]
    for field, value in [(Topic.review_type, review_type), (Topic.env_code, env_code), (Topic.id, topic_id)]:
        if value:
            clauses.append(field == value)
    br = branch.strip()
    if br:
        clauses.append(or_(Run.branch == br, Topic.branch == br))
    if days:
        clauses.append(Run.created_at >= local_now() - timedelta(days=days))
    kw = q.strip()
    if kw:
        pat = f"%{kw}%"
        matching_runs = select(Occurrence.run_id).join(Issue, Issue.id == Occurrence.issue_id).where(or_(
            Issue.author_name.ilike(pat), Issue.title.ilike(pat), Issue.location.ilike(pat), Issue.source_branch.ilike(pat),
        ))
        clauses.append(or_(
            Topic.story_id.ilike(pat), Topic.title.ilike(pat), Topic.authors_json.ilike(pat),
            Run.branch.ilike(pat), Run.authors_json.ilike(pat), Run.id.in_(matching_runs),
        ))
    return available, select(Run.id).join(Topic).where(*clauses), kw, topic_id


Scope = Annotated[tuple, Depends(filters)]
Page = Annotated[int, Query(ge=1)]
Size = Annotated[int, Query(ge=1, le=100)]


def issues_in(run_ids):
    return select(Issue).where(Issue.id.in_(select(Occurrence.issue_id).where(Occurrence.run_id.in_(run_ids))))


def pending_findings_in(run_ids):
    return (
        select(Issue).select_from(Issue).join(Occurrence, Occurrence.issue_id == Issue.id)
        .where(Occurrence.run_id.in_(run_ids), Issue.item_kind == "FINDING", Issue.status == "PENDING")
    )


def pending_review_topic_ids(run_ids):
    return pending_findings_in(run_ids).with_only_columns(Issue.topic_id).distinct()


def count_pending_topics(db, run_ids):
    return db.scalar(select(func.count()).select_from(pending_review_topic_ids(run_ids).subquery()))


@router.get("/reviews/pending-runs/count")
def pending_topics_count(user: CurrentUser, db: DbSession):
    _, run_ids, _, _ = filters(user, db, days=DEFAULT_REVIEW_DAYS)
    return {"count": count_pending_topics(db, run_ids)}


def _annotate_category_noise(
    categories: list[dict],
    *,
    min_decided: int = NOISY_MIN_DECIDED,
    fp_threshold: float = NOISY_FP_THRESHOLD,
) -> list[dict]:
    out = []
    for item in categories:
        decided = int(item.get("decided_total") or 0)
        false_rate = item.get("false_rate")
        alert = decided >= min_decided and false_rate is not None and false_rate >= fp_threshold
        out.append({**item, "noise_alert": alert})
    return out


def _nudgeable_team_ids(db, user: User, available_ids: list[str]) -> list[str]:
    if not available_ids:
        return []
    if user.system_role == SystemRole.ROOT:
        return list(available_ids)
    return list(db.scalars(
        select(TeamMember.team_id).where(
            TeamMember.user_id == user.id,
            TeamMember.team_id.in_(available_ids),
            TeamMember.status == TeamMemberStatus.ACTIVE,
            TeamMember.role.in_((TeamMemberRole.OWNER, TeamMemberRole.ADMIN)),
        )
    ).all())


@router.get("/reviews/stats")
def stats(db: DbSession, user: CurrentUser, scope: Scope):
    available, ids, _, _ = scope
    count, topics = db.execute(select(func.count(), func.count(func.distinct(Run.topic_id))).where(Run.id.in_(ids))).one()
    unique = {}
    weekly = defaultdict(dict)
    # Read only the columns needed for ratios. A repeated finding counts once in each week.
    query = (select(Run.created_at, Issue.id, Issue.status, Issue.item_kind, Issue.category,
                    Issue.topic_id, Issue.author_name, Issue.author_email)
             .select_from(Run).outerjoin(Occurrence).outerjoin(Issue, Issue.id == Occurrence.issue_id)
             .where(Run.id.in_(ids)))
    for row in db.execute(query):
        day = row.created_at.date()
        bucket = weekly[(day - timedelta(days=day.weekday())).isoformat()]
        if row.id:
            bucket[row.id] = unique[row.id] = row
    rows = list(unique.values())
    categories = _annotate_category_noise(breakdown([i for i in rows if i.item_kind == "FINDING"], lambda i: i.category))
    my_pending_rows = [
        r for r in rows
        if r.item_kind == "FINDING" and r.status == "PENDING" and issue_belongs_to_user(r, user)
    ]
    return dict(
        teams=available,
        runs=count,
        topics=topics,
        pending_topics=count_pending_topics(db, ids),
        my_pending=len(my_pending_rows),
        my_pending_topics=len({r.topic_id for r in my_pending_rows}),
        nudgeable_team_ids=_nudgeable_team_ids(db, user, list(available.keys())),
        noise_policy={"min_decided": NOISY_MIN_DECIDED, "fp_threshold": NOISY_FP_THRESHOLD},
        **metrics(rows),
        weekly=[dict(label=k, **metrics(list(v.values()))) for k, v in sorted(weekly.items())],
        categories=categories,
    )


@router.get("/dsh/reviews/noisy-categories", include_in_schema=False)
def dsh_noisy_categories(
    db: DbSession,
    settings: CurrentSettings,
    internal_token: InternalToken = None,
    team_ids: str = "",
    days: int = Query(DEFAULT_REVIEW_DAYS, ge=1, le=365),
    min_decided: int = Query(NOISY_MIN_DECIDED, ge=1, le=200),
    fp_threshold: float = Query(NOISY_FP_THRESHOLD, ge=0.05, le=1.0),
):
    _check_bridge(settings, internal_token)
    cutoff = local_now() - timedelta(days=days)
    team_list = [t.strip() for t in team_ids.split(",") if t.strip()]
    clauses = [Run.created_at >= cutoff, Issue.item_kind == "FINDING"]
    if team_list:
        clauses.append(Issue.team_id.in_(team_list))
    rows = db.execute(
        select(Issue.id, Issue.category, Issue.severity, Issue.status, Issue.title)
        .select_from(Run)
        .join(Occurrence, Occurrence.run_id == Run.id)
        .join(Issue, Issue.id == Occurrence.issue_id)
        .where(*clauses)
    ).all()
    unique: dict[str, tuple] = {}
    for row in rows:
        unique[row.id] = row

    by_cat: dict[str, list] = defaultdict(list)
    mech_groups: dict[tuple[str, str], list[str]] = defaultdict(list)
    for row in unique.values():
        by_cat[row.category].append(row)
        if row.status != "FALSE_POSITIVE" and (row.severity == "P2" or row.category in MECHANICAL_CATEGORIES):
            mech_groups[(row.category, row.severity)].append(row.title)

    noisy = []
    for cat, items in by_cat.items():
        decided = sum(1 for i in items if i.status != "PENDING")
        fp = sum(1 for i in items if i.status == "FALSE_POSITIVE")
        rejected = sum(1 for i in items if i.status == "REJECTED")
        fp_rate = fp / decided if decided else 0.0
        if decided >= min_decided and fp_rate >= fp_threshold:
            noisy.append({
                "category": cat,
                "decided": decided,
                "false_positive": fp,
                "rejected": rejected,
                "fp_rate": round(fp_rate, 4),
            })
    noisy.sort(key=lambda item: (-item["fp_rate"], -item["decided"], item["category"]))

    recurring_mechanical = []
    for (cat, sev), titles in mech_groups.items():
        if len(titles) >= MECHANICAL_MIN_COUNT:
            recurring_mechanical.append({
                "category": cat,
                "severity": sev,
                "count": len(titles),
                "sample_titles": list(dict.fromkeys(titles))[:5],
            })
    recurring_mechanical.sort(key=lambda item: (-item["count"], item["category"]))

    return {
        "days": days,
        "threshold": {"min_decided": min_decided, "fp_threshold": fp_threshold},
        "noisy_categories": noisy,
        "recurring_mechanical": recurring_mechanical,
    }


@router.get("/reviews/eval-dataset")
def eval_dataset(db: DbSession, scope: Scope):
    available, run_ids, _, _ = scope
    last_run = aliased(Run)
    rows = db.execute(
        issues_in(run_ids)
        .add_columns(
            Topic.title,
            Topic.story_id,
            Topic.env_code,
            Topic.branch,
            last_run.branch,
            last_run.base_commit,
            last_run.head_commit,
        )
        .join(Topic, Topic.id == Issue.topic_id)
        .outerjoin(last_run, last_run.id == Issue.last_seen_run_id)
        .order_by(Issue.created_at.desc(), Issue.id)
    ).all()

    positives = []
    negatives = []
    for issue, topic_title, story_id, env_code, topic_branch, run_branch, base_commit, head_commit in rows:
        record = {
            "id": issue.id,
            "team_id": issue.team_id,
            "team_name": available.get(issue.team_id, ""),
            "review_type": issue.review_type,
            "env_code": env_code,
            "topic_title": topic_title,
            "story_id": story_id,
            "branch": run_branch or topic_branch,
            "source_branch": issue.source_branch,
            "base_commit": base_commit,
            "head_commit": head_commit,
            "item_kind": issue.item_kind,
            "status": issue.status,
            "severity": issue.severity,
            "category": issue.category,
            "title": issue.title,
            "location": issue.location,
            "trigger_text": issue.trigger_text,
            "mechanism_text": issue.mechanism_text,
            "impact_text": issue.impact_text,
            "suggestion_text": issue.suggestion_text,
            "decision_reason": issue.decision_reason,
            "decision_note": (issue.decision_note or "").strip(),
            "created_at": issue.created_at.isoformat() if issue.created_at else None,
        }
        if issue.item_kind == "HUMAN_MISSED" or (
            issue.item_kind == "FINDING" and issue.status in ("ADOPTED", "AUTO_FIXED")
        ):
            positives.append(record)
        elif issue.item_kind == "FINDING" and (
            issue.status == "FALSE_POSITIVE"
            or (
                issue.status == "REJECTED"
                and (issue.decision_reason in CONVENTION_REASONS or bool(record["decision_note"]))
            )
        ):
            negatives.append(record)

    return {
        "exported_at": local_now().isoformat(),
        "noise_policy": {"min_decided": NOISY_MIN_DECIDED, "fp_threshold": NOISY_FP_THRESHOLD},
        "positive_count": len(positives),
        "negative_count": len(negatives),
        "positives": positives,
        "negatives": negatives,
    }


def fields(row):
    hidden = {"idempotency_key", "changed_files_json", "authors_json"}
    return {c.name: getattr(row, c.name) for c in row.__table__.columns if c.name not in hidden}


def paginate(db, query, page, size):
    total = db.scalar(select(func.count()).select_from(query.subquery()))
    return total, db.execute(query.offset((page-1)*size).limit(size)).all()


@router.get("/reviews/runs")
def runs(db: DbSession, user: CurrentUser, scope: Scope, page: Page = 1, size: Size = 20,
         pending_only: bool = False, mine_only: bool = False):
    run_ids = scope[1]
    if pending_only:
        run_ids = pending_findings_in(run_ids).with_only_columns(Occurrence.run_id).distinct()
    query = (select(Run, Topic).join(Topic).where(Run.id.in_(run_ids))
             .order_by(Run.created_at.desc(), Run.round_no.desc(), Run.id))
    if mine_only:
        all_rows = db.execute(query).all()
        groups = defaultdict(list)
        if all_rows:
            for key, issue in db.execute(
                select(Occurrence.run_id, Issue).join(Issue, Issue.id == Occurrence.issue_id)
                .where(Occurrence.run_id.in_([r.id for r, _ in all_rows]))
            ):
                groups[key].append(issue)
        filtered = []
        for r, topic in all_rows:
            run_authors = parse_authors(r.authors_json) or parse_authors(topic.authors_json)
            if authors_match_user(run_authors, user) or any(issue_belongs_to_user(i, user) for i in groups[r.id]):
                filtered.append((r, topic))
        total = len(filtered)
        rows = filtered[(page - 1) * size: page * size]
    else:
        total, rows = paginate(db, query, page, size)
        groups = defaultdict(list)
        for key, issue in db.execute(select(Occurrence.run_id, Issue).join(Issue, Issue.id == Occurrence.issue_id)
                                    .where(Occurrence.run_id.in_([r.id for r, _ in rows]))):
            groups[key].append(issue)
    return dict(total=total, items=[
        {
            **fields(r),
            "title": topic.title,
            "story_id": topic.story_id,
            "branch": r.branch or topic.branch,
            "authors": (run_authors := parse_authors(r.authors_json) or parse_authors(topic.authors_json)),
            "is_mine": authors_match_user(run_authors, user) or any(issue_belongs_to_user(i, user) for i in groups[r.id]),
            **metrics(groups[r.id]),
        }
        for r, topic in rows
    ])


@router.get("/reviews/issues")
def issues(db: DbSession, user: CurrentUser, scope: Scope, status: str = "", category: str = "", item_kind: str = "",
           page: Page = 1, size: Size = 20, mine_only: bool = False):
    available, ids, kw, topic_id = scope
    query = issues_in(ids).add_columns(Topic.title, Topic.story_id).join(Topic)
    for column, value in [(Issue.status, status), (Issue.category, category), (Issue.item_kind, item_kind)]:
        if value:
            query = query.where(column == value)
    if kw:
        pat = f"%{kw}%"
        query = query.where(or_(
            Topic.story_id.ilike(pat), Topic.title.ilike(pat),
            Issue.author_name.ilike(pat), Issue.title.ilike(pat), Issue.location.ilike(pat), Issue.source_branch.ilike(pat),
        ))
    ordered_query = query.order_by(Issue.created_at.desc(), Issue.id)
    if mine_only:
        matched_rows = [row for row in db.execute(ordered_query).all() if issue_belongs_to_user(row[0], user)]
        total = len(matched_rows)
        rows = matched_rows[(page - 1) * size: page * size]
    else:
        total, rows = paginate(db, ordered_query, page, size)
    topic_title = (
        db.scalar(select(Topic.title).where(Topic.id == topic_id, Topic.team_id.in_(available.keys())))
        if topic_id else None
    )
    return dict(
        total=total,
        topic_title=topic_title,
        items=[
            {**fields(i), "topic_title": t, "story_id": story_id, "is_mine": issue_belongs_to_user(i, user)}
            for i, t, story_id in rows
        ],
    )


@router.get("/reviews/topics")
def topics(db: DbSession, user: CurrentUser, scope: Scope, page: Page = 1, size: Size = 20, pending_only: bool = False,
           category: str = "", mine_only: bool = False):
    _, run_ids, _, _ = scope
    query = select(Run, Topic).join(Topic).where(Run.id.in_(run_ids))
    if pending_only:
        query = query.where(Topic.id.in_(pending_review_topic_ids(run_ids)))
    if category:
        cat_topics = issues_in(run_ids).where(Issue.category == category).with_only_columns(Issue.topic_id).distinct()
        query = query.where(Topic.id.in_(cat_topics))
    scoped_runs = db.execute(query.order_by(Run.created_at.desc(), Run.round_no.desc(), Run.id)).all()
    grouped: dict[str, dict] = {}
    for run, topic in scoped_runs:
        entry = grouped.get(topic.id)
        if entry is None:
            entry = {"topic": topic, "runs": []}
            grouped[topic.id] = entry
        entry["runs"].append(run)
    ordered = list(grouped.values())

    all_topic_ids = [e["topic"].id for e in ordered]
    topic_issues: dict[str, list[Issue]] = defaultdict(list)
    if all_topic_ids:
        target_ids = all_topic_ids if mine_only else [e["topic"].id for e in ordered[(page - 1) * size: page * size]]
        if target_ids:
            for issue in db.scalars(issues_in(run_ids).where(Issue.topic_id.in_(target_ids))):
                topic_issues[issue.topic_id].append(issue)

    def _entry_authors(entry: dict) -> list[str]:
        topic: Topic = entry["topic"]
        topic_runs: list[Run] = entry["runs"]
        all_authors: list[str] = []
        seen_authors: set[str] = set()
        for name in parse_authors(topic.authors_json) + [
            a for r in topic_runs for a in parse_authors(r.authors_json)
        ]:
            key = name.lower()
            if key not in seen_authors:
                seen_authors.add(key)
                all_authors.append(name)
        return all_authors

    def _entry_is_mine(entry: dict, all_authors: list[str]) -> bool:
        tid = entry["topic"].id
        return authors_match_user(all_authors, user) or any(
            issue_belongs_to_user(i, user) for i in topic_issues[tid]
        )

    if mine_only:
        ordered = [e for e in ordered if _entry_is_mine(e, _entry_authors(e))]

    total = len(ordered)
    page_entries = ordered[(page - 1) * size: page * size]

    items = []
    for entry in page_entries:
        topic: Topic = entry["topic"]
        topic_runs: list[Run] = entry["runs"]
        latest = topic_runs[0]
        m = metrics(topic_issues[topic.id])
        all_authors = _entry_authors(entry)
        items.append({
            "topic_id": topic.id,
            "team_id": topic.team_id,
            "review_type": topic.review_type,
            "title": topic.title,
            "story_id": topic.story_id,
            "env_code": topic.env_code,
            "branch": latest.branch or topic.branch,
            "authors": all_authors,
            "is_mine": _entry_is_mine(entry, all_authors),
            "round_count": len(topic_runs),
            "total_rounds": topic.run_count,
            "latest_run_id": latest.id,
            "latest_round_no": latest.round_no,
            "latest_created_at": latest.created_at,
            "latest_summary": latest.summary,
            "latest_team_note_id": latest.team_note_id,
            **m,
            "rounds": [
                {
                    "id": r.id,
                    "round_no": r.round_no,
                    "branch": r.branch or topic.branch,
                    "created_at": r.created_at,
                    "summary": r.summary,
                    "authors": parse_authors(r.authors_json),
                    "new_issue_count": r.new_issue_count,
                    "persisted_issue_count": r.persisted_issue_count,
                    "resolved_issue_count": r.resolved_issue_count,
                    "open_question_count": r.open_question_count,
                }
                for r in topic_runs
            ],
        })
    return dict(total=total, items=items)


@router.get("/reviews/runs/{run_id}")
def detail(run_id: str, user: CurrentUser, db: DbSession):
    run = accessible(db, user, Run, run_id)
    topic = db.get(Topic, run.topic_id)
    items = db.execute(select(Issue, Occurrence.status_in_run).join(Occurrence, Occurrence.issue_id == Issue.id)
                       .where(Occurrence.run_id == run.id).order_by(Issue.severity, Issue.id)).all()
    seen_ids = {i.id for i, _ in items}
    first_run = aliased(Run)
    carried_query = (
        select(Issue).join(first_run, first_run.id == Issue.first_run_id)
        .where(Issue.topic_id == run.topic_id, Issue.status == "PENDING", first_run.round_no < run.round_no)
        .order_by(Issue.severity, Issue.id)
    )
    if seen_ids:
        carried_query = carried_query.where(Issue.id.notin_(seen_ids))
    carried = db.scalars(carried_query).all()
    return {
        **fields(run),
        "title": topic.title,
        "story_id": topic.story_id,
        "env_code": topic.env_code,
        "branch": run.branch or topic.branch,
        "authors": parse_authors(run.authors_json) or parse_authors(topic.authors_json),
        "items": [{**fields(i), "status_in_run": s} for i, s in items],
        "carried_pending": [{**fields(i), "status_in_run": "CARRIED"} for i in carried],
        "history": [dict(id=r.id, round_no=r.round_no, branch=r.branch) for r in db.scalars(
            select(Run).filter_by(topic_id=run.topic_id).order_by(Run.round_no))],
    }


@router.get("/reviews/issues/{issue_id}/code")
async def issue_code(
    issue_id: str,
    user: CurrentUser,
    db: DbSession,
    settings: CurrentSettings,
    run_id: str = "",
    context: int = Query(15, ge=3, le=60),
):
    issue = accessible(db, user, Issue, issue_id)
    topic = db.get(Topic, issue.topic_id)
    if not topic or topic.review_type != "CODE" or not topic.env_code:
        raise HTTPException(404, "该评审项没有关联的代码仓库环境")
    if not settings.dsh_enabled:
        raise HTTPException(404, "代码助手未启用，暂无法在线查看代码片段")
    run = db.get(Run, run_id) if run_id else db.get(Run, issue.last_seen_run_id)
    if run and run.team_id != issue.team_id:
        run = db.get(Run, issue.last_seen_run_id)
    last_run = db.get(Run, issue.last_seen_run_id) if (not run or run.id != issue.last_seen_run_id) else None
    raw_commits = [
        c.strip()
        for r_obj in (run, last_run)
        if r_obj and r_obj.head_commit
        for c in r_obj.head_commit.split(",")
        if c.strip()
    ]
    head_commits = list(dict.fromkeys(raw_commits))
    refs = list(dict.fromkeys(
        r for r in [
            issue.source_branch,
            topic.story_id,
            run.branch if run else None,
            last_run.branch if last_run else None,
            topic.branch,
        ]
        if r
    ))
    headers = _build_bridge_headers(
        {"Content-Type": "application/json"}, user, resolve_access(user, db, settings), settings
    )
    try:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(connect=5.0, read=12.0, write=5.0, pool=5.0),
            trust_env=False,
        ) as client:
            resp = await client.post(
                _upstream_http_url(settings, "internal/workfollow/code-snippet", ""),
                headers=headers,
                json={
                    "env_code": topic.env_code,
                    "location": issue.location,
                    "head_commits": head_commits,
                    "refs": refs,
                    "context": context,
                },
            )
    except httpx.HTTPError as exc:
        raise HTTPException(502, "代码助手服务暂不可用，无法读取代码片段") from exc
    if resp.status_code != 200:
        detail_msg = "无法读取对应分支的代码片段"
        try:
            body = resp.json()
            if isinstance(body, dict) and isinstance(body.get("detail"), str):
                detail_msg = body["detail"]
        except ValueError:
            pass
        raise HTTPException(resp.status_code if resp.status_code in (400, 403, 404) else 502, detail_msg)
    return resp.json()


class Decision(BaseModel):
    status: Literal["PENDING", "ADOPTED", "REJECTED", "FALSE_POSITIVE"]
    decision_reason: DecisionReason | None = None
    decision_note: str | None = Field(None, max_length=300)
    expected_status: Literal["PENDING", "ADOPTED", "REJECTED", "FALSE_POSITIVE"] | None = None


def audit(db, user, issue, action, data):
    db.add(AuditLog(team_id=issue.team_id, actor_user_id=user.id, resource_id=issue.id,
                    resource_type="REVIEW_ISSUE", action=action, metadata_json=data))
    result = fields(issue)
    db.commit()
    return result


@router.patch("/reviews/issues/{issue_id}/decision")
def decide(issue_id: str, payload: Decision, user: CurrentUser, db: DbSession):
    begin_write(db)
    issue = accessible(db, user, Issue, issue_id, True)
    if payload.expected_status and issue.status != payload.expected_status:
        raise HTTPException(409, "此问题状态已变化，请刷新后重试")
    before = dict(status=issue.status, reason=issue.decision_reason, note=issue.decision_note, actor=issue.decided_by)
    issue.status = payload.status
    if payload.status == "PENDING":
        if payload.decision_note is not None:
            issue.decision_note = payload.decision_note
        issue.decision_reason = None
        issue.decided_by = None
        issue.decided_at = None
    else:
        issue.decision_note = payload.decision_note
        issue.decision_reason = payload.decision_reason if payload.status in ("REJECTED", "FALSE_POSITIVE") else None
        issue.decided_by, issue.decided_at = user.id, local_now()
    return audit(db, user, issue, "REVIEW_DECIDED", dict(before=before, **payload.model_dump(exclude={"expected_status"})))


def _build_conventions_markdown(candidates: list[dict]) -> str:
    if not candidates:
        return ""
    grouped: dict[str, list[dict]] = defaultdict(list)
    for item in candidates:
        key = item["decision_reason"] or "OTHER"
        grouped[key].append(item)
    lines = [
        "## 已知架构兜底与团队约定（评审免检参考）",
        "",
        "> 由评审台账中的「不采纳 / 误报」裁决整理，审核后可合入 `<系统>-knowledge/architecture.md` 或团队知识库，供后续代码评审参考。",
        "",
    ]
    order = ["FRAMEWORK_GUARD", "INTERNAL_STANDARD", "PROJECT_CONTEXT", "OTHER"]
    for key in order:
        rows = grouped.get(key)
        if not rows:
            continue
        lines.append(f"### {REASON_LABELS.get(key, key)}")
        lines.append("")
        for row in rows:
            note = (row.get("decision_note") or "").strip()
            loc = row.get("location") or ""
            topic_title = row.get("topic_title") or ""
            summary = note if note else f"不适用「{row['title']}」类检查"
            ref_parts = [p for p in [topic_title, loc] if p]
            suffix = f"（来源：`{' · '.join(ref_parts)}`）" if ref_parts else ""
            lines.append(f"- **{row['title']}**：{summary}{suffix}")
        lines.append("")
    return "\n".join(lines).strip()


@router.get("/reviews/conventions")
def conventions(db: DbSession, scope: Scope):
    available, run_ids, _, _ = scope
    rows = db.execute(
        issues_in(run_ids)
        .add_columns(Topic.title, Topic.story_id)
        .join(Topic)
        .where(Issue.status.in_(("REJECTED", "FALSE_POSITIVE")))
        .order_by(Issue.decided_at.desc(), Issue.created_at.desc())
    ).all()
    reason_counts = Counter()
    candidates = []
    for issue, topic_title, story_id in rows:
        reason = issue.decision_reason or "UNSPECIFIED"
        reason_counts[reason] += 1
        note = (issue.decision_note or "").strip()
        if issue.decision_reason in CONVENTION_REASONS or (note and issue.decision_reason != "AI_MISREAD"):
            candidates.append({
                "id": issue.id,
                "team_id": issue.team_id,
                "team_name": available.get(issue.team_id, ""),
                "topic_id": issue.topic_id,
                "topic_title": topic_title,
                "story_id": story_id,
                "last_seen_run_id": issue.last_seen_run_id,
                "title": issue.title,
                "location": issue.location,
                "category": issue.category,
                "severity": issue.severity,
                "status": issue.status,
                "decision_reason": issue.decision_reason,
                "decision_note": note,
                "author_name": issue.author_name,
                "decided_at": issue.decided_at,
            })
    return {
        "total_rejected": len(rows),
        "reason_counts": dict(reason_counts),
        "candidates": candidates,
        "markdown_draft": _build_conventions_markdown(candidates),
    }


class PublishConventionsPayload(BaseModel):
    team_id: str = Field(min_length=1, max_length=36)
    title: str = Field(default="评审背景与免检约定汇总", min_length=1, max_length=200)
    markdown: str = Field(min_length=1, max_length=200_000)


@router.post("/reviews/conventions/publish")
def publish_conventions(payload: PublishConventionsPayload, user: CurrentUser, db: DbSession):
    begin_write(db)
    team = db.scalar(teams(user).where(Team.id == payload.team_id).with_for_update())
    if not team:
        raise HTTPException(403, "无权向该团队知识库写入约定")
    try:
        document, _ = parse_markdown(payload.markdown, "conventions.md", allow_images=False)
    except MarkdownImportError as exc:
        raise HTTPException(422, str(exc)) from exc
    category = _report_category(db, team.id, "评审背景约定")
    note = team_note_service.create_team_note(
        db,
        team.id,
        user.id,
        TeamNoteCreate(
            title=payload.title.strip(),
            content_json=document,
            category_id=category.id,
            tags=["评审约定", "项目背景"],
        ),
        source_type=TeamNoteSourceType.ADMIN_CREATED,
        commit=False,
    )
    db.add(AuditLog(
        team_id=team.id,
        actor_user_id=user.id,
        action="REVIEW_CONVENTIONS_PUBLISHED",
        resource_type="TEAM_NOTE",
        resource_id=note.id,
        metadata_json={"title": payload.title.strip()},
    ))
    db.commit()
    query = urlencode({"view": "knowledge", "knowledge": note.id, "teamId": team.id})
    return {"ok": True, "note_id": note.id, "team_id": team.id, "path": f"/notes?{query}"}


@router.post("/reviews/topics/{topic_id}/nudge")
def nudge_topic(topic_id: str, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    begin_write(db)
    topic = accessible(db, user, Topic, topic_id, True)
    if user.system_role != SystemRole.ROOT:
        is_admin = db.scalar(
            select(TeamMember.id).where(
                TeamMember.team_id == topic.team_id,
                TeamMember.user_id == user.id,
                TeamMember.status == TeamMemberStatus.ACTIVE,
                TeamMember.role.in_((TeamMemberRole.OWNER, TeamMemberRole.ADMIN)),
            )
        )
        if not is_admin:
            raise HTTPException(403, "仅团队管理员或系统管理员可发送评审催办")

    pending_issues = db.scalars(
        select(Issue)
        .where(Issue.topic_id == topic.id, Issue.item_kind == "FINDING", Issue.status == "PENDING")
        .order_by(Issue.severity.asc(), Issue.id.asc())
    ).all()
    if not pending_issues:
        raise HTTPException(422, "该主题当前没有待处理问题")

    cooldown_since = local_now() - timedelta(minutes=30)
    recent_nudge = db.scalar(
        select(AuditLog.id).where(
            AuditLog.action == "REVIEW_TOPIC_NUDGED",
            AuditLog.resource_id == topic.id,
            AuditLog.created_at >= cooldown_since,
        ).limit(1)
    )
    if recent_nudge is not None:
        raise HTTPException(429, "30 分钟内已催办过该主题，请稍后再试")

    team_users = db.scalars(
        select(User)
        .join(TeamMember, TeamMember.user_id == User.id)
        .where(
            TeamMember.team_id == topic.team_id,
            TeamMember.status == TeamMemberStatus.ACTIVE,
            User.status == UserStatus.ACTIVE,
        )
    ).all()
    owner_issues: dict[str, list[Issue]] = defaultdict(list)
    direct_emp_issues: dict[str, list[Issue]] = defaultdict(list)
    for issue in pending_issues:
        matched = match_user_for_author(team_users, issue.author_name, issue.author_email)
        if matched is not None:
            owner_issues[matched.id].append(issue)
        else:
            emp_no = extract_employee_no(issue.author_name, issue.author_email)
            if emp_no is not None:
                direct_emp_issues[emp_no].append(issue)

    if not owner_issues and not direct_emp_issues:
        topic_authors = parse_authors(topic.authors_json)
        fallback_users = match_users_for_authors(team_users, topic_authors)
        for member in fallback_users:
            owner_issues[member.id] = list(pending_issues)
        if not owner_issues:
            for author in topic_authors:
                emp_no = extract_employee_no(author, None)
                if emp_no is not None:
                    direct_emp_issues[emp_no] = list(pending_issues)

    if not owner_issues and not direct_emp_issues:
        raise HTTPException(422, "未匹配到责任开发账号或工号，请先在设置中配置成员工号")

    user_by_id = {u.id: u for u in team_users}
    ts = int(local_now().timestamp())
    notified_names: list[str] = []
    review_path = f"/reviews?{urlencode({'tab': 'issues', 'status': 'PENDING', 'team_id': topic.team_id, 'topic_id': topic.id, 'mine': '1'})}"
    review_url = public_route_url(review_path, settings)

    for target_id, target_issues in owner_issues.items():
        target_user = user_by_id.get(target_id)
        if target_user is None:
            continue
        top_titles = "、".join(f"[{i.severity}]{i.title}" for i in target_issues[:3])
        if len(target_issues) > 3:
            top_titles += f" 等 {len(target_issues)} 项"
        title = f"【评审催办】{topic.title} 有 {len(target_issues)} 个待处理问题"
        body = f"{user.nickname} 提醒你尽快处理「{topic.title}」的 {len(target_issues)} 个待处理评审问题：{top_titles}"
        ext_msg = f"【评审催办】{body}；点击处理：{review_url}"
        event_key = f"review-nudge:{topic.id}:{target_id}:{ts}"
        notification_dispatcher.dispatch_event(
            db,
            event="REVIEW_TOPIC_NUDGED",
            participant_ids=[target_id],
            actor_user_id=user.id,
            include_actor=True,
            in_app_type=NotificationType.CODE_REVIEW_REPORT,
            external_type=NotificationType.CODE_REVIEW_REPORT,
            title=title,
            body=body,
            external_message=ext_msg,
            data_json={
                "eventType": "REVIEW_TOPIC_NUDGED",
                "eventKey": event_key,
                "teamId": topic.team_id,
                "topicId": topic.id,
                "url": review_url,
                "reviewUrl": review_url,
                "reviewPath": review_path,
                "targeted": True,
                "myPendingCount": len(target_issues),
            },
            event_key=event_key,
            settings=settings,
            commit=False,
        )
        notified_names.append(target_user.nickname)

    for emp_no, target_issues in direct_emp_issues.items():
        top_titles = "、".join(f"[{i.severity}]{i.title}" for i in target_issues[:3])
        if len(target_issues) > 3:
            top_titles += f" 等 {len(target_issues)} 项"
        direct_path = f"/reviews?{urlencode({'tab': 'issues', 'status': 'PENDING', 'team_id': topic.team_id, 'topic_id': topic.id, 'q': emp_no})}"
        direct_url = public_route_url(direct_path, settings)
        body = f"{user.nickname} 提醒你尽快处理「{topic.title}」的 {len(target_issues)} 个待处理评审问题：{top_titles}"
        ext_msg = f"【评审催办】{body}；点击处理：{direct_url}"
        event_key = f"review-nudge:{topic.id}:emp:{emp_no}:{ts}"
        external_notification_service.add_direct_external_notification(
            db,
            emp_no,
            NotificationType.CODE_REVIEW_REPORT,
            ext_msg,
            delivery_key=event_key,
            data_json={
                "eventType": "REVIEW_TOPIC_NUDGED",
                "eventKey": event_key,
                "teamId": topic.team_id,
                "topicId": topic.id,
                "url": direct_url,
                "reviewUrl": direct_url,
                "reviewPath": direct_path,
                "targeted": True,
                "directEmployeeNo": emp_no,
                "myPendingCount": len(target_issues),
            },
            settings=settings,
        )
        notified_names.append(f"工号 {emp_no}")

    db.add(AuditLog(
        team_id=topic.team_id,
        actor_user_id=user.id,
        resource_id=topic.id,
        resource_type="REVIEW_TOPIC",
        action="REVIEW_TOPIC_NUDGED",
        metadata_json={
            "notified_user_ids": list(owner_issues.keys()),
            "notified_employee_nos": list(direct_emp_issues.keys()),
            "pending_count": len(pending_issues),
        },
    ))
    db.commit()
    return {"ok": True, "notified_users": notified_names, "pending_count": len(pending_issues)}


@router.post("/reviews/runs/{run_id}/missed")
def missed(run_id: str, payload: Question, user: CurrentUser, db: DbSession):
    run = accessible(db, user, Run, run_id)
    return audit(db, user, add_issue(db, run, payload, "HUMAN_MISSED"), "REVIEW_MISSED", {"run_id": run_id})
