from __future__ import annotations

from hmac import compare_digest
from typing import Annotated
from urllib.parse import urlencode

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
from app.models.notification import NotificationType
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNoteCategory
from app.schemas.team import TeamNoteCreate
from app.services import notification_dispatcher, team_note_service
from app.services.external_notification_service import public_route_url
from app.services.markdown_import_service import MarkdownImportError, parse_markdown


router = APIRouter(prefix="/dsh/reports", tags=["dsh"], include_in_schema=False)
EVENT = NotificationType.CODE_REVIEW_REPORT
AUDIT_ACTION = "DSH_CODE_REVIEW_PUBLISHED"


class CodeReviewReport(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    env_code: str = Field(min_length=1, max_length=32, pattern=r"^[a-zA-Z0-9_-]+$")
    branch: str = Field(min_length=1, max_length=255)
    base_commit: str = Field(max_length=128)
    head_commit: str = Field(min_length=1, max_length=128)
    title: str = Field(min_length=1, max_length=200)
    summary: str = Field(min_length=1, max_length=120)
    markdown: str = Field(min_length=1, max_length=2 * 1024 * 1024)
    category_name: str = Field(default="每日代码评审", min_length=1, max_length=120)
    tags: list[Annotated[str, StringConstraints(max_length=120)]] = Field(default_factory=list, max_length=20)
    team_ids: list[Annotated[str, StringConstraints(min_length=1, max_length=36)]] = Field(
        default_factory=list, max_length=100
    )
    idempotency_key: str = Field(min_length=1, max_length=160)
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


def _knowledge_url(settings: Settings, team_id: str, note_id: str) -> str:
    query = urlencode({"view": "knowledge", "knowledge": note_id, "teamId": team_id})
    return public_route_url(f"/notes?{query}", settings)


@router.post("/publish")
def publish_code_review(
    payload: CodeReviewReport,
    db: DbSession,
    settings: CurrentSettings,
    internal_token: Annotated[str | None, Header(alias="X-WF-Internal-Token")] = None,
) -> dict:
    if not settings.dsh_enabled:
        raise HTTPException(status_code=404, detail="代码助手未启用")
    if not settings.dsh_internal_token or not internal_token or not compare_digest(
        settings.dsh_internal_token.encode(), internal_token.encode()
    ):
        raise HTTPException(status_code=401, detail="内部认证失败")
    if payload.env_code not in settings.dsh_environments:
        raise HTTPException(status_code=422, detail="代码环境未配置")
    if len(payload.markdown.encode()) > settings.max_markdown_import_bytes:
        raise HTTPException(status_code=413, detail="评审报告超过 Markdown 导入大小限制")
    try:
        document, _ = parse_markdown(payload.markdown, f"{payload.env_code}-review.md", allow_images=False)
    except MarkdownImportError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc

    team_ids = payload.team_ids or select(DshTeamEnvironmentGrant.team_id).where(
        DshTeamEnvironmentGrant.env_code == payload.env_code
    )
    # Serialize publishers before checking the audit record. SQLite requires a
    # write transaction in place of row locks. The note, audit and queues commit together.
    if db.get_bind().dialect.name == "sqlite":
        db.execute(text("BEGIN IMMEDIATE"))
    teams = db.scalars(
        select(Team).where(Team.id.in_(team_ids), Team.status == TeamStatus.ACTIVE).order_by(Team.id).with_for_update()
    ).all()
    result = {"ok": True, "idempotency_key": payload.idempotency_key, "published": []}
    if not teams:
        if payload.team_ids:
            raise HTTPException(status_code=422, detail="没有有效的目标团队")
        return {**result, "skipped_reason": "no_target_teams"}

    root_id = db.scalar(
        select(User.id).where(User.system_role == SystemRole.ROOT, User.status == UserStatus.ACTIVE)
        .order_by(User.created_at, User.id).limit(1)
    )
    for team in teams:
        note_id = db.scalar(
            select(AuditLog.resource_id).where(
                AuditLog.team_id == team.id,
                AuditLog.action == AUDIT_ACTION,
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
            actor_id = root_id or next(
                (user_id for user_id, role in active_members if role == TeamMemberRole.OWNER), None
            )
            if actor_id is None:
                raise HTTPException(status_code=409, detail=f"团队「{team.name}」没有可用的报告发布者")
            category = _report_category(db, team.id, payload.category_name)
            note = team_note_service.create_team_note(
                db, team.id, actor_id,
                TeamNoteCreate(title=payload.title, content_json=document, category_id=category.id, tags=payload.tags),
                commit=False,
            )
            note_id = note.id
            db.add(AuditLog(
                team_id=team.id, actor_user_id=actor_id, action=AUDIT_ACTION,
                resource_type="TEAM_NOTE", resource_id=note_id,
                metadata_json={"idempotency_key": payload.idempotency_key, "env_code": payload.env_code,
                               "branch": payload.branch, "notify_members": payload.notify_members},
            ))
            if payload.notify_members:
                url = _knowledge_url(settings, team.id, note_id)
                event_key = f"{payload.idempotency_key}:{team.id}"
                environment_label = payload.env_code
                if payload.branch and payload.branch not in {"patrol", payload.env_code}:
                    environment_label = f"{environment_label}/{payload.branch}"
                dispatched = notification_dispatcher.dispatch_event(
                    db,
                    event=EVENT.value,
                    participant_ids=[user_id for user_id, _ in active_members],
                    actor_user_id=actor_id,
                    include_actor=True,
                    in_app_type=EVENT,
                    external_type=EVENT,
                    title=payload.title,
                    body=payload.summary,
                    external_message=f"【代码评审｜{team.name}｜{environment_label}】{payload.summary}",
                    data_json={
                        "eventType": EVENT.value, "eventKey": event_key, "teamId": team.id, "teamName": team.name,
                        "envCode": payload.env_code, "noteId": note_id, "teamNoteId": note_id,
                        "url": url, "knowledgeUrl": url,
                    },
                    event_key=event_key,
                    settings=settings,
                    commit=False,
                )
                in_app_count, external_count = dispatched.in_app_count, dispatched.external_count

        result["published"].append({
            "team_id": team.id, "team_name": team.name, "note_id": note_id,
            "knowledge_url": _knowledge_url(settings, team.id, note_id),
            "in_app_count": in_app_count, "external_count": external_count, "deduplicated": deduplicated,
            "notified": bool(in_app_count or external_count),
        })
    db.commit()
    return result
