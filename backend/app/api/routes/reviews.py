from collections import defaultdict
from datetime import timedelta
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import func, select, text

from app.api.routes.dsh_reports import InternalToken, ReportOrigin, _check_bridge, _report_base, public_route_url
from app.core.dependencies import CurrentUser, CurrentSettings, DbSession
from app.models.audit import AuditLog
from app.models.auth import User, UserStatus, SystemRole
from app.models.team import Team, TeamMember, TeamMemberStatus, TeamStatus
from app.models.todo import local_now
from app.services.review_ledger_service import (
    Issue, Run, Topic, Occurrence, Question, Submission, Short, add_issue, ingest, metrics, breakdown,
)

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
            days: int = 0, topic_id: str = ""):
    available = {t.id: t.name for t in db.scalars(teams(user).order_by(Team.name))}
    if team_id and team_id not in available:
        raise HTTPException(403, "团队不可访问")
    if days not in (0, 7, 30, 90):
        raise HTTPException(422, "时间范围无效")
    clauses = [Topic.team_id.in_([team_id] if team_id else available.keys())]
    for field, value in [(Topic.review_type, review_type), (Topic.env_code, env_code), (Topic.id, topic_id)]:
        if value:
            clauses.append(field == value)
    if days:
        clauses.append(Run.created_at >= local_now() - timedelta(days=days))
    return available, select(Run.id).join(Topic).where(*clauses)


Scope = Annotated[tuple, Depends(filters)]
Page = Annotated[int, Query(ge=1)]
Size = Annotated[int, Query(ge=1, le=100)]


def issues_in(run_ids):
    return select(Issue).where(Issue.id.in_(select(Occurrence.issue_id).where(Occurrence.run_id.in_(run_ids))))


@router.get("/reviews/stats")
def stats(db: DbSession, scope: Scope):
    available, ids = scope
    count, topics = db.execute(select(func.count(), func.count(func.distinct(Run.topic_id))).where(Run.id.in_(ids))).one()
    unique = {}
    weekly = defaultdict(dict)
    # Read only the columns needed for ratios. A repeated finding counts once in each week.
    query = (select(Run.created_at, Issue.id, Issue.status, Issue.item_kind, Issue.category)
             .select_from(Run).outerjoin(Occurrence).outerjoin(Issue, Issue.id == Occurrence.issue_id)
             .where(Run.id.in_(ids)))
    for row in db.execute(query):
        day = row.created_at.date()
        bucket = weekly[(day - timedelta(days=day.weekday())).isoformat()]
        if row.id:
            bucket[row.id] = unique[row.id] = row
    rows = list(unique.values())
    return dict(teams=available, runs=count, topics=topics, **metrics(rows),
                weekly=[dict(label=k, **metrics(list(v.values()))) for k, v in sorted(weekly.items())],
                categories=breakdown([i for i in rows if i.item_kind == "FINDING"], lambda i: i.category))


def fields(row):
    return {c.name: getattr(row, c.name) for c in row.__table__.columns if c.name not in {"idempotency_key", "changed_files_json"}}


def paginate(db, query, page, size):
    total = db.scalar(select(func.count()).select_from(query.subquery()))
    return total, db.execute(query.offset((page-1)*size).limit(size)).all()


@router.get("/reviews/runs")
def runs(db: DbSession, scope: Scope, page: Page = 1, size: Size = 20):
    query = select(Run, Topic.title).join(Topic).where(Run.id.in_(scope[1])).order_by(Run.created_at.desc(), Run.round_no.desc())
    total, rows = paginate(db, query, page, size)
    groups = defaultdict(list)
    for key, issue in db.execute(select(Occurrence.run_id, Issue).join(Issue, Issue.id == Occurrence.issue_id)
                                .where(Occurrence.run_id.in_([r.id for r, _ in rows]))):
        groups[key].append(issue)
    return dict(total=total, items=[dict(**fields(r), title=title, **metrics(groups[r.id])) for r, title in rows])


@router.get("/reviews/issues")
def issues(db: DbSession, scope: Scope, status: str = "", category: str = "", item_kind: str = "",
           page: Page = 1, size: Size = 20):
    query = issues_in(scope[1]).add_columns(Topic.title).join(Topic)
    for column, value in [(Issue.status, status), (Issue.category, category), (Issue.item_kind, item_kind)]:
        if value:
            query = query.where(column == value)
    total, rows = paginate(db, query.order_by(Issue.created_at.desc(), Issue.id), page, size)
    return dict(total=total, items=[dict(**fields(i), topic_title=t) for i, t in rows])


@router.get("/reviews/runs/{run_id}")
def detail(run_id: str, user: CurrentUser, db: DbSession):
    run = accessible(db, user, Run, run_id)
    items = db.execute(select(Issue, Occurrence.status_in_run).join(Occurrence, Occurrence.issue_id == Issue.id)
                       .where(Occurrence.run_id == run.id).order_by(Issue.severity, Issue.id))
    return dict(**fields(run), title=db.get(Topic, run.topic_id).title,
                items=[dict(**fields(i), status_in_run=s) for i, s in items],
                history=[dict(id=r.id, round_no=r.round_no) for r in db.scalars(
                    select(Run).filter_by(topic_id=run.topic_id).order_by(Run.round_no))])


class Decision(BaseModel):
    status: Literal["ADOPTED", "REJECTED", "FALSE_POSITIVE"]
    decision_note: str | None = Field(None, max_length=300)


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
    before = dict(status=issue.status, note=issue.decision_note, actor=issue.decided_by)
    issue.status, issue.decision_note = payload.status, payload.decision_note
    issue.decided_by, issue.decided_at = user.id, local_now()
    return audit(db, user, issue, "REVIEW_DECIDED", dict(before=before, **payload.model_dump()))


@router.post("/reviews/runs/{run_id}/missed")
def missed(run_id: str, payload: Question, user: CurrentUser, db: DbSession):
    run = accessible(db, user, Run, run_id)
    return audit(db, user, add_issue(db, run, payload, "HUMAN_MISSED"), "REVIEW_MISSED", {"run_id": run_id})
