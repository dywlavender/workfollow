from __future__ import annotations

from collections import Counter
from hmac import compare_digest
import re
from typing import Annotated
from urllib.parse import urlencode, urlsplit

from fastapi import APIRouter, Header, HTTPException
from pydantic import BaseModel, ConfigDict, Field, StringConstraints
from sqlalchemy import select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.config import Settings
from app.core.dependencies import CurrentSettings, DbSession
from app.models.audit import AuditLog
from app.models.auth import SystemRole, User, UserStatus
from app.models.dsh_grant import DshTeamEnvironmentGrant
from app.models.note import Folder
from app.models.notification import NotificationType
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNoteCategory, TeamNoteSourceType
from app.schemas.note import NoteCreate
from app.schemas.team import TeamNoteCreate
from app.services.review_ledger_service import Run, StructuredReview, ingest_report
from app.services import notification_dispatcher, team_note_service
from app.services.external_notification_service import public_route_url
from app.services.note_service import create_note
from app.services.markdown_import_service import MarkdownImportError, parse_markdown


router = APIRouter(prefix="/dsh/reports", tags=["dsh"], include_in_schema=False)
AUDIT_ACTION = "DSH_CODE_REVIEW_PUBLISHED"


class ReportContent(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    title: str = Field(min_length=1, max_length=200)
    summary: str = Field(min_length=1, max_length=120)
    markdown: str = Field(min_length=1, max_length=2 * 1024 * 1024)
    idempotency_key: str = Field(min_length=1, max_length=160)


class ChatReport(ReportContent):
    sender_id: str = Field(min_length=1, max_length=36)
    team_names: list[Annotated[str, StringConstraints(min_length=1, max_length=200)]] = Field(
        min_length=1, max_length=100
    )


class CodeReviewReport(ReportContent, StructuredReview):
    env_code: str = Field(min_length=1, max_length=32, pattern=r"^[a-zA-Z0-9_-]+$")
    branch: str = Field(min_length=1, max_length=255)
    base_commit: str = Field(max_length=128)
    head_commit: str = Field(min_length=1, max_length=128)
    category_name: str = Field(default="每日代码评审", min_length=1, max_length=120)
    tags: list[Annotated[str, StringConstraints(max_length=120)]] = Field(default_factory=list, max_length=20)
    team_ids: list[Annotated[str, StringConstraints(min_length=1, max_length=36)]] = Field(
        default_factory=list, max_length=100
    )
    notify_members: bool = True


def _report_category(db: Session, team_id: str, name: str) -> TeamNoteCategory:
    query = select(TeamNoteCategory).where(TeamNoteCategory.team_id == team_id, TeamNoteCategory.name == name)
    category = db.scalar(query)
    if category is not None:
        return category
    try:
        with db.begin_nested():
            return team_note_service.create_category(db, team_id, name, sort_order=90, commit=False)
    except IntegrityError:
        category = db.scalar(query)
        if category is None:
            raise
        return category


def _report_base(settings: Settings, bridge_origin: str | None) -> str:
    # Only authenticated bridge requests supply this hint. Never use Host or forwarded headers.
    override = settings.dsh_report_public_url.strip()
    candidate = (override or bridge_origin or "").strip().rstrip("/")
    if not candidate:
        return ""
    try:
        parsed = urlsplit(candidate)
        if (parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.port == 0
                or parsed.username is not None or parsed.query or parsed.fragment
                or (parsed.path and not override) or "\\" in candidate
                or any(c.isspace() or not c.isprintable() for c in candidate)):
            raise ValueError
    except ValueError:
        raise HTTPException(status_code=422, detail="团队报告公开入口地址无效，请核对配置") from None
    return candidate


InternalToken = Annotated[str | None, Header(alias="X-WF-Internal-Token")]
ReportOrigin = Annotated[str | None, Header(alias="X-WF-Report-Origin")]


def _check_bridge(settings: Settings, internal_token: str | None) -> None:
    if not settings.dsh_enabled:
        raise HTTPException(status_code=404, detail="代码助手未启用")
    if not settings.dsh_internal_token or not internal_token or not compare_digest(
        settings.dsh_internal_token.encode(), internal_token.encode()
    ):
        raise HTTPException(status_code=401, detail="内部认证失败")


@router.post("/publish")
def publish_code_review(
    payload: CodeReviewReport, db: DbSession, settings: CurrentSettings, internal_token: InternalToken = None,
    report_origin: ReportOrigin = None,
) -> dict:
    _check_bridge(settings, internal_token)
    if payload.env_code not in settings.dsh_environments:
        raise HTTPException(status_code=422, detail="代码环境未配置")
    return _publish(db, settings, payload, _report_base(settings, report_origin))


@router.post("/send")
def send_chat_report(
    payload: ChatReport, db: DbSession, settings: CurrentSettings, internal_token: InternalToken = None,
    report_origin: ReportOrigin = None,
) -> dict:
    _check_bridge(settings, internal_token)
    return _publish(db, settings, payload, _report_base(settings, report_origin))


def _chat_teams(db: Session, payload: ChatReport) -> list[Team]:
    sender = db.get(User, payload.sender_id)
    if not sender or sender.status != UserStatus.ACTIVE:
        raise HTTPException(status_code=403, detail="发送账号已不可用")
    names = set(payload.team_names)
    query = select(Team).where(Team.status == TeamStatus.ACTIVE, Team.name.in_(names))
    if sender.system_role != SystemRole.ROOT:
        query = query.join(TeamMember, TeamMember.team_id == Team.id).where(
            TeamMember.user_id == sender.id, TeamMember.status == TeamMemberStatus.ACTIVE,
        )
    teams = db.scalars(query.order_by(Team.id).with_for_update()).all()
    # Check every name before the first write. Never partially send or guess a team.
    counts = Counter(team.name for team in teams)
    for name in dict.fromkeys(payload.team_names):
        if not counts[name]:
            raise HTTPException(status_code=422, detail=f"找不到可发送的团队「{name}」，请核对团队全名")
        if counts[name] > 1:
            raise HTTPException(status_code=409, detail=f"存在多个同名团队「{name}」，未发送，请先区分团队名称")
    return [team for team in teams if team.name in names]


def _report_document(settings: Settings, payload: ReportContent) -> dict:
    if len(payload.markdown.encode()) > settings.max_markdown_import_bytes:
        raise HTTPException(status_code=413, detail="报告超过 Markdown 导入大小限制")
    try:
        document, _ = parse_markdown(payload.markdown, "report.md", allow_images=False)
    except MarkdownImportError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc

    return document


_SEVERITY_ORDER = {"P0": 0, "P1": 1, "P2": 2}
_LOC_LINE_RE = re.compile(r":L?(\d+(?:-L?\d+)?)$", re.IGNORECASE)
_GENERIC_ROOT_DIRS = frozenset({
    "src", "app", "lib", "pkg", "internal", "cmd", "test", "tests",
    "docs", "scripts", "config", "public", "assets",
})


def _short_location(location: str) -> str:
    raw = (location or "").strip().replace("\\", "/").removeprefix("./")
    if not raw:
        return ""
    line_suffix = ""
    match = _LOC_LINE_RE.search(raw)
    if match:
        line_suffix = ":" + match.group(1).replace("L", "").replace("l", "")
        raw = raw[:match.start()]
    file_part = raw.split("#", 1)[0]
    parts = [p for p in file_part.split("/") if p]
    if not parts:
        return location.strip()
    base = parts[-1]
    app_prefix = parts[0] if len(parts) >= 2 and parts[0].lower() not in _GENERIC_ROOT_DIRS else ""
    return f"{app_prefix}/{base}{line_suffix}" if app_prefix else f"{base}{line_suffix}"


def _collect_notification_findings(payload: CodeReviewReport) -> list[tuple[str | None, object]]:
    items: list[tuple[str | None, object]] = []
    if payload.story_reviews:
        for batch in payload.story_reviews:
            for f in batch.findings or []:
                items.append((batch.story_id, f))
    elif payload.findings:
        for f in payload.findings:
            items.append((payload.story_id, f))
    items.sort(key=lambda pair: _SEVERITY_ORDER.get(pair[1].severity, 9))
    return items


def _format_finding_line(idx: int, story_id: str | None, finding: object, *, include_impact: bool) -> str:
    tags = [t for t in (story_id, getattr(finding, "author_name", None)) if t]
    who = f"[{'·'.join(tags)}]" if tags else ""
    loc = _short_location(getattr(finding, "location", ""))
    title = getattr(finding, "title", "")
    line = f"{idx}. [{finding.severity}]{who} {title}"
    if loc:
        line += f"（{loc}）"
    if include_impact:
        impact = (getattr(finding, "impact_text", "") or "").strip()
        if impact:
            short_impact = impact if len(impact) <= 45 else impact[:44] + "…"
            line += f"：{short_impact}"
    return line


def _build_review_notification_texts(payload: CodeReviewReport, label: str) -> tuple[str, str]:
    findings = _collect_notification_findings(payload)
    if not findings:
        return payload.summary, f"【{label}】{payload.summary}"

    total = len(findings)
    in_app_lines = [payload.summary]
    in_app_len = len(payload.summary)
    shown_in_app = 0
    for idx, (story_id, f) in enumerate(findings[:8], start=1):
        line = _format_finding_line(idx, story_id, f, include_impact=True)
        if in_app_len + len(line) + 1 > 1400 and shown_in_app > 0:
            break
        in_app_lines.append(line)
        in_app_len += len(line) + 1
        shown_in_app += 1
    if total > shown_in_app:
        in_app_lines.append(f"…等共 {total} 个问题，详见完整报告")

    ext_head = f"【{label}】{payload.summary}"
    ext_lines = [ext_head]
    ext_len = len(ext_head)
    shown_ext = 0
    for idx, (story_id, f) in enumerate(findings[:5], start=1):
        line = _format_finding_line(idx, story_id, f, include_impact=False)
        if len(line) > 110:
            line = line[:109] + "…"
        if ext_len + len(line) + 1 > 460 and shown_ext > 0:
            break
        ext_lines.append(line)
        ext_len += len(line) + 1
        shown_ext += 1
    if total > shown_ext:
        ext_lines.append(f"…等共 {total} 个问题")

    return "\n".join(in_app_lines), "\n".join(ext_lines)


def _review_pending_path(team_id: str, payload: CodeReviewReport, runs: list[Run]) -> str | None:
    if not runs:
        return None
    params: dict[str, str] = {"tab": "issues", "status": "PENDING", "team_id": team_id}
    has_findings = any(r.new_issue_count or r.persisted_issue_count for r in runs)
    has_questions = any(r.open_question_count for r in runs)
    if not has_findings and has_questions:
        params["item_kind"] = "OPEN_QUESTION"
    topic_ids = list(dict.fromkeys(r.topic_id for r in runs))
    if len(topic_ids) == 1:
        params["topic_id"] = topic_ids[0]
    elif payload.branch and payload.branch not in {"patrol", payload.env_code}:
        params["branch"] = payload.branch
    return f"/reviews?{urlencode(params)}"


def _publish(db: Session, settings: Settings, payload: CodeReviewReport | ChatReport, base: str) -> dict:
    document = _report_document(settings, payload)
    # Serialize publishers before checking the audit record. SQLite requires a
    # write transaction in place of row locks. The note, audit and queues commit together.
    if db.get_bind().dialect.name == "sqlite":
        db.execute(text("BEGIN IMMEDIATE"))
    result = {"ok": True, "idempotency_key": payload.idempotency_key, "published": []}
    if isinstance(payload, ChatReport):
        teams = _chat_teams(db, payload)
        publisher_id = payload.sender_id
        category_name, tags = "团队报告", ["助手报告"]
        notify_members = True
        action, event = "DSH_TEAM_REPORT_SENT", NotificationType.TEAM_REPORT
        metadata = {"sender_id": publisher_id}
        environment_label = None
        note_source = TeamNoteSourceType.ASSISTANT_REPORT
        extra_data = {}
    else:
        team_ids = payload.team_ids or select(DshTeamEnvironmentGrant.team_id).where(
            DshTeamEnvironmentGrant.env_code == payload.env_code
        )
        teams = db.scalars(
            select(Team).where(Team.id.in_(team_ids), Team.status == TeamStatus.ACTIVE)
            .order_by(Team.id).with_for_update()
        ).all()
        if not teams:
            if payload.team_ids:
                raise HTTPException(status_code=422, detail="没有有效的目标团队")
            return {**result, "skipped_reason": "no_target_teams"}
        publisher_id = db.scalar(
            select(User.id).where(User.system_role == SystemRole.ROOT, User.status == UserStatus.ACTIVE)
            .order_by(User.created_at, User.id).limit(1)
        )
        category_name, tags = payload.category_name, payload.tags
        notify_members = payload.notify_members
        action, event = AUDIT_ACTION, NotificationType.CODE_REVIEW_REPORT
        metadata = {"env_code": payload.env_code, "branch": payload.branch}
        note_source = TeamNoteSourceType.ADMIN_CREATED
        extra_data = {"envCode": payload.env_code}
        environment_label = payload.env_code
        if payload.branch not in {"patrol", payload.env_code}:
            environment_label += f"/{payload.branch}"

    for team in teams:
        note_id = db.scalar(
            select(AuditLog.resource_id).where(
                AuditLog.team_id == team.id,
                AuditLog.action == action,
                AuditLog.metadata_json["idempotency_key"].as_string() == payload.idempotency_key,
            ).limit(1)
        )
        in_app_count = external_count = 0
        deduplicated = note_id is not None
        ingested_runs: list[Run] = []
        if note_id is None:
            active_members = db.execute(
                select(TeamMember.user_id, TeamMember.role).join(User, User.id == TeamMember.user_id).where(
                    TeamMember.team_id == team.id,
                    TeamMember.status == TeamMemberStatus.ACTIVE,
                    User.status == UserStatus.ACTIVE,
                )
            ).all()
            actor_id = publisher_id or next(
                (user_id for user_id, role in active_members if role == TeamMemberRole.OWNER), None
            )
            if actor_id is None:
                raise HTTPException(status_code=409, detail=f"团队「{team.name}」没有可用的报告发布者")
            category = _report_category(db, team.id, category_name)
            note = team_note_service.create_team_note(
                db, team.id, actor_id,
                TeamNoteCreate(title=payload.title, content_json=document, category_id=category.id, tags=tags),
                source_type=note_source,
                commit=False,
            )
            note_id = note.id
            if isinstance(payload, CodeReviewReport):
                ingested_runs = ingest_report(db, team.id, payload, "PATROL", note_id=note_id)
            db.add(AuditLog(
                team_id=team.id, actor_user_id=actor_id, action=action,
                resource_type="TEAM_NOTE", resource_id=note_id,
                metadata_json={"idempotency_key": payload.idempotency_key, "notify_members": notify_members, **metadata},
            ))
        elif isinstance(payload, CodeReviewReport):
            ingested_runs = db.scalars(
                select(Run).where(Run.team_id == team.id, Run.team_note_id == note_id).order_by(Run.created_at, Run.id)
            ).all()
        query = urlencode({"view": "knowledge", "knowledge": note_id, "teamId": team.id})
        path = f"/notes?{query}"
        knowledge_url = f"{base}{path}" if base else public_route_url(path, settings)
        review_path = _review_pending_path(team.id, payload, ingested_runs) if isinstance(payload, CodeReviewReport) else None
        review_url = (f"{base}{review_path}" if base else public_route_url(review_path, settings)) if review_path else None
        notification_url = review_url or knowledge_url
        if notify_members and not deduplicated:
            event_key = f"{payload.idempotency_key}:{team.id}"
            label = (f"代码评审｜{team.name}｜{environment_label}" if environment_label
                     else f"团队报告｜{team.name}｜{payload.title}")
            if isinstance(payload, CodeReviewReport):
                notif_body, ext_msg = _build_review_notification_texts(payload, label)
            else:
                notif_body, ext_msg = payload.summary, f"【{label}】{payload.summary}"
            notif_data = {
                "eventType": event.value, "eventKey": event_key, "teamId": team.id, "teamName": team.name,
                **extra_data,
                "noteId": note_id, "teamNoteId": note_id,
                "url": notification_url, "knowledgeUrl": knowledge_url,
            }
            if review_url and review_path:
                notif_data["reviewUrl"] = review_url
                notif_data["reviewPath"] = review_path
            dispatched = notification_dispatcher.dispatch_event(
                db,
                event=event.value,
                participant_ids=[user_id for user_id, _ in active_members],
                actor_user_id=actor_id,
                include_actor=True,
                in_app_type=event,
                external_type=event,
                title=payload.title,
                body=notif_body,
                external_message=ext_msg,
                data_json=notif_data,
                event_key=event_key,
                settings=settings,
                commit=False,
            )
            in_app_count, external_count = dispatched.in_app_count, dispatched.external_count

        published_item = {
            "team_id": team.id, "team_name": team.name, "note_id": note_id,
            "knowledge_url": knowledge_url,
            "in_app_count": in_app_count, "external_count": external_count, "deduplicated": deduplicated,
            "notified": bool(in_app_count or external_count),
        }
        if review_url:
            published_item["review_url"] = review_url
        result["published"].append(published_item)
    db.commit()
    return result


class AuditDirectory(BaseModel):
    user_ids: list[Annotated[str, StringConstraints(min_length=1, max_length=36)]] = Field(max_length=500)


class AdminAudit(ReportContent):
    has_findings: bool
    notify_admins: bool | None = None
    folder_name: str = Field(default="代码助手使用审计", min_length=1, max_length=200)
    target_usernames: list[Annotated[str, StringConstraints(min_length=1, max_length=80)]] = Field(default_factory=list)


@router.post("/user-directory")
def audit_directory(payload: AuditDirectory, db: DbSession, settings: CurrentSettings,
                    internal_token: InternalToken = None) -> dict:
    _check_bridge(settings, internal_token)
    users = {
        user.id: dict(username=user.username, nickname=user.nickname, role=user.system_role.value, teams=[])
        for user in db.scalars(select(User).where(User.id.in_(payload.user_ids)))
    }
    for user_id, name in db.execute(
        select(TeamMember.user_id, Team.name).join(Team, Team.id == TeamMember.team_id)
        .where(TeamMember.user_id.in_(payload.user_ids), TeamMember.status == TeamMemberStatus.ACTIVE,
               Team.status == TeamStatus.ACTIVE).order_by(Team.name)
    ):
        if user_id in users:
            users[user_id]["teams"].append(name)
    return {"users": users}


@router.post("/admin-audit")
def publish_admin_audit(payload: AdminAudit, db: DbSession, settings: CurrentSettings,
                        internal_token: InternalToken = None) -> dict:
    _check_bridge(settings, internal_token)
    document = _report_document(settings, payload)
    action = "DSH_USAGE_AUDIT_PUBLISHED"
    if db.get_bind().dialect.name == "sqlite":
        db.execute(text("BEGIN IMMEDIATE"))
    query = select(User).where(User.system_role == SystemRole.ROOT, User.status == UserStatus.ACTIVE)
    if payload.target_usernames:
        query = query.where(User.username.in_(payload.target_usernames))
    admins = db.scalars(query.order_by(User.id).with_for_update()).all()
    if not admins:
        raise HTTPException(status_code=422, detail="没有匹配的启用中系统管理员")
    published = []
    notify = payload.has_findings if payload.notify_admins is None else payload.notify_admins
    for admin in admins:
        existing = db.scalar(select(AuditLog.resource_id).where(
            AuditLog.action == action, AuditLog.actor_user_id == admin.id,
            AuditLog.metadata_json["idempotency_key"].as_string() == payload.idempotency_key,
        ))
        if existing:
            published.append({"note_id": existing, "deduplicated": True})
            continue
        folder = db.scalar(select(Folder).where(
            Folder.owner_id == admin.id, Folder.parent_id.is_(None), Folder.name == payload.folder_name,
        ))
        if not folder:
            folder = Folder(owner_id=admin.id, name=payload.folder_name)
            db.add(folder)
            db.flush()
        note = create_note(db, NoteCreate(folder_id=folder.id, title=payload.title, content_json=document),
                           admin.id, commit=False)
        db.add(AuditLog(actor_user_id=admin.id, action=action, resource_type="note", resource_id=note.id,
                        metadata_json={"idempotency_key": payload.idempotency_key, "has_findings": payload.has_findings}))
        if notify:
            url = public_route_url(f"/notes?view=all&note={note.id}", settings)
            notification_dispatcher.dispatch_event(
                db, event=action, participant_ids=[admin.id], actor_user_id=None,
                in_app_type=NotificationType.CODE_REVIEW_REPORT, external_type=NotificationType.CODE_REVIEW_REPORT,
                title=payload.title, body="报告已归档，点击查看个人笔记。",
                external_message=f"【{payload.title}】已归档，请登录查看个人笔记。",
                data_json={"eventType": action, "noteId": note.id, "url": url},
                event_key=f"audit:{note.id}", settings=settings, commit=False,
            )
        published.append({"note_id": note.id, "deduplicated": False})
    db.commit()
    return {"ok": True, "published": published}
