from __future__ import annotations

from collections import Counter
from hmac import compare_digest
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
from app.services.review_ledger_service import StructuredReview, ingest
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
            if isinstance(payload, CodeReviewReport) and (payload.findings is not None or payload.open_questions is not None):
                ingest(db, team.id, payload, "PATROL", note_id=note_id)
            db.add(AuditLog(
                team_id=team.id, actor_user_id=actor_id, action=action,
                resource_type="TEAM_NOTE", resource_id=note_id,
                metadata_json={"idempotency_key": payload.idempotency_key, "notify_members": notify_members, **metadata},
            ))
        query = urlencode({"view": "knowledge", "knowledge": note_id, "teamId": team.id})
        path = f"/notes?{query}"
        url = f"{base}{path}" if base else public_route_url(path, settings)
        if notify_members and not deduplicated:
            event_key = f"{payload.idempotency_key}:{team.id}"
            label = (f"代码评审｜{team.name}｜{environment_label}" if environment_label
                     else f"团队报告｜{team.name}｜{payload.title}")
            dispatched = notification_dispatcher.dispatch_event(
                db,
                event=event.value,
                participant_ids=[user_id for user_id, _ in active_members],
                actor_user_id=actor_id,
                include_actor=True,
                in_app_type=event,
                external_type=event,
                title=payload.title,
                body=payload.summary,
                external_message=f"【{label}】{payload.summary}",
                data_json={
                    "eventType": event.value, "eventKey": event_key, "teamId": team.id, "teamName": team.name,
                    **extra_data,
                    "noteId": note_id, "teamNoteId": note_id,
                    "url": url, "knowledgeUrl": url,
                },
                event_key=event_key,
                settings=settings,
                commit=False,
            )
            in_app_count, external_count = dispatched.in_app_count, dispatched.external_count

        result["published"].append({
            "team_id": team.id, "team_name": team.name, "note_id": note_id,
            "knowledge_url": url,
            "in_app_count": in_app_count, "external_count": external_count, "deduplicated": deduplicated,
            "notified": bool(in_app_count or external_count),
        })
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
