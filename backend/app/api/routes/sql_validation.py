import re
from typing import Annotated, Literal
from zoneinfo import ZoneInfo

from fastapi import APIRouter, HTTPException, Query, Response
from pydantic import Field, StringConstraints
from sqlalchemy import func, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.config import Settings
from app.core.dependencies import CurrentSettings, CurrentUser, DbSession
from app.models.auth import SystemRole, User
from app.models.sql_validation import SqlValidationProject, SqlValidationRun, SqlValidationSchedule, sql_now
from app.models.team import TeamMemberRole
from app.schemas.base import ApiModel
from app.services import team_service
from app.services.external_notification_service import external_notifications_enabled
from app.services.sql_validation_service import (
    ACTIVE,
    Scanner,
    ScannerError,
    active_recipients,
    delete_project_cascade,
    enqueue_run,
    knowledge_path,
    next_daily_run,
    utc_string,
)

router = APIRouter(prefix="/sql-validation", tags=["sql-validation"])
Identifier = Annotated[str, StringConstraints(min_length=1, max_length=36)]
MANAGERS = (TeamMemberRole.ADMIN, TeamMemberRole.OWNER)


class BindRepository(ApiModel):
    git_config_id: int = Field(gt=0)


class RunRequest(ApiModel):
    project_id: Identifier
    branch: str | None = Field(default=None, max_length=100)


class ScheduleRequest(RunRequest):
    daily_time: str = Field(pattern=r"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$")
    recipient_ids: list[Identifier] = Field(min_length=1, max_length=100)
    enabled: bool = True


class ScheduleState(ApiModel):
    enabled: bool


def branch_name(value: str) -> str:
    value = value.strip()
    invalid = (
        not value or len(value) > 100 or value.startswith("-") or value.endswith(".")
        or ".." in value or "@{" in value or value == "@"
        or re.search(r"[\x00-\x20\x7f~^:?*\[\\]", value)
        or any(not part or part.startswith(".") or part.endswith(".lock") for part in value.split("/"))
    )
    if invalid:
        raise HTTPException(422, "请填写有效的 Git 分支")
    return value


def scanner_at(settings: Settings, project: SqlValidationProject | None = None) -> Scanner:
    if not settings.sql_validator_url:
        raise HTTPException(503, "请先配置 SQL 校验服务地址")
    if project is not None and project.scanner_url != settings.sql_validator_url:
        raise HTTPException(409, "SQL 校验服务地址已变化，请重新绑定仓库")
    return Scanner(settings.sql_validator_url)


def fetch_repositories(settings: Settings):
    scanner = scanner_at(settings)
    try:
        return scanner.repositories()
    except ScannerError as exc:
        raise HTTPException(502, "无法读取校验服务的 Git 仓库配置") from exc


def project_in_team(db: Session, team_id: str, project_id: str) -> SqlValidationProject:
    project = db.scalar(select(SqlValidationProject).where(
        SqlValidationProject.id == project_id, SqlValidationProject.team_id == team_id,
    ))
    if project is None:
        raise HTTPException(404, "找不到该团队的仓库绑定")
    return project


def run_in_team(db: Session, user: User, run_id: str):
    row = db.execute(
        select(SqlValidationRun, SqlValidationProject)
        .join(SqlValidationProject, SqlValidationProject.id == SqlValidationRun.project_id)
        .where(SqlValidationRun.id == run_id)
    ).one_or_none()
    if row is None:
        raise HTTPException(404, "找不到该扫描记录")
    run, project = row
    team_service.require_team_access(db, project.team_id, user.id)
    return run, project


def managed_schedule(db: Session, user: User, schedule_id: str):
    row = db.execute(
        select(SqlValidationSchedule, SqlValidationProject)
        .join(SqlValidationProject, SqlValidationProject.id == SqlValidationSchedule.project_id)
        .where(SqlValidationSchedule.id == schedule_id)
    ).one_or_none()
    if row is None:
        raise HTTPException(404, "找不到该定时计划")
    schedule, project = row
    team_service.require_role(db, project.team_id, user.id, *MANAGERS)
    return schedule, project


def project_read(project: SqlValidationProject) -> dict:
    return {
        "id": project.id, "name": project.name, "gitConfigId": project.git_config_id,
        "defaultBranch": project.default_branch,
    }


def run_read(run: SqlValidationRun, project: SqlValidationProject) -> dict:
    return {
        "id": run.id, "teamId": project.team_id, "projectId": project.id, "projectName": project.name,
        "branch": run.branch, "status": run.status, "scheduled": run.scheduled,
        "counts": {key: run.counts.get(key, 0) for key in ("total", "pass", "fail", "skip", "error")},
        "errorMessage": run.error_message, "createdAt": utc_string(run.created_at),
        "finishedAt": utc_string(run.finished_at), "hasResults": run.scanner_task_id is not None,
        "reportPath": knowledge_path(project.team_id, run.report_note_id) if run.report_note_id else None,
        "externalQueued": run.external_count,
    }


def schedule_read(
    schedule: SqlValidationSchedule,
    project: SqlValidationProject,
    member_names: dict[str, str] | None = None,
) -> dict:
    names = [member_names[uid] for uid in schedule.recipient_ids if member_names and uid in member_names]
    return {
        "id": schedule.id, "projectId": project.id, "projectName": project.name, "branch": schedule.branch,
        "dailyTime": schedule.daily_time, "enabled": schedule.enabled, "recipientIds": schedule.recipient_ids,
        "recipientNames": names, "nextRunAt": utc_string(schedule.next_run_at),
    }


def recipient_name_map(db: Session, ids: list[str]) -> dict[str, str]:
    unique_ids = list(dict.fromkeys(ids))
    if not unique_ids:
        return {}
    users = db.scalars(select(User).where(User.id.in_(unique_ids)))
    return {user.id: user.nickname or user.username for user in users}


def selected_recipients(db: Session, team_id: str, ids: list[str]) -> list[str]:
    requested_ids = list(dict.fromkeys(ids))
    if {member.id for member in active_recipients(db, team_id, requested_ids)} != set(requested_ids):
        raise HTTPException(422, "收件人必须是当前团队的启用成员")
    return requested_ids


@router.get("/teams/{team_id}/workspace")
def workspace(team_id: str, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    member = team_service.require_team_access(db, team_id, user.id)
    can_manage = member is None or member.role in MANAGERS
    projects = db.scalars(select(SqlValidationProject).where(
        SqlValidationProject.team_id == team_id, SqlValidationProject.scanner_url == settings.sql_validator_url,
    ).order_by(SqlValidationProject.name))
    return {
        "configured": bool(settings.sql_validator_url),
        "externalEnabled": external_notifications_enabled(settings),
        "timezone": ZoneInfo(settings.notification_timezone).key,
        "canManage": can_manage, "canBind": user.system_role == SystemRole.ROOT,
        "projects": [project_read(project) for project in projects],
        "members": [{"id": member.id, "name": member.nickname or member.username}
                    for member in active_recipients(db, team_id)] if can_manage else [],
    }


@router.get("/repositories")
def scanner_repositories(user: CurrentUser, settings: CurrentSettings):
    if user.system_role != SystemRole.ROOT:
        raise HTTPException(403, "仅系统管理员可以绑定扫描仓库")
    return fetch_repositories(settings)


@router.post("/teams/{team_id}/projects", status_code=201)
def bind_repository(team_id: str, payload: BindRepository, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    if user.system_role != SystemRole.ROOT:
        raise HTTPException(403, "仅系统管理员可以绑定扫描仓库")
    team_service.require_team_access(db, team_id, user.id)
    source = next((repo for repo in fetch_repositories(settings) if repo.id == payload.git_config_id), None)
    if not source:
        raise HTTPException(404, "找不到该 Git 仓库配置")
    project = SqlValidationProject(
        team_id=team_id, scanner_url=settings.sql_validator_url, git_config_id=source.id,
        name=source.name, default_branch=branch_name(source.branch or "main"),
    )
    db.add(project)
    try:
        db.commit()
    except IntegrityError as exc:
        db.rollback()
        raise HTTPException(409, "当前团队已经绑定这个仓库") from exc
    return project_read(project)


@router.delete("/teams/{team_id}/projects/{project_id}", status_code=204)
def unbind_repository(team_id: str, project_id: str, user: CurrentUser, db: DbSession):
    if user.system_role != SystemRole.ROOT:
        raise HTTPException(403, "仅系统管理员可以解绑扫描仓库")
    team_service.require_team_access(db, team_id, user.id)
    project = project_in_team(db, team_id, project_id)
    delete_project_cascade(db, project.id)
    db.commit()
    return Response(status_code=204)


@router.get("/teams/{team_id}/runs")
def list_runs(
    team_id: str, user: CurrentUser, db: DbSession,
    page: Annotated[int, Query(ge=1)] = 1, size: Annotated[int, Query(ge=1, le=100)] = 20,
):
    team_service.require_team_access(db, team_id, user.id)
    query = select(SqlValidationRun, SqlValidationProject).join(
        SqlValidationProject, SqlValidationProject.id == SqlValidationRun.project_id,
    ).where(SqlValidationProject.team_id == team_id)
    total = db.scalar(select(func.count()).select_from(query.subquery()))
    rows = db.execute(query.order_by(SqlValidationRun.created_at.desc(), SqlValidationRun.id)
                      .offset((page - 1) * size).limit(size))
    return {"total": total, "items": [run_read(run, project) for run, project in rows]}


@router.post("/teams/{team_id}/runs", status_code=201)
def start_run(team_id: str, payload: RunRequest, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    team_service.require_team_access(db, team_id, user.id)
    project = project_in_team(db, team_id, payload.project_id)
    scanner_at(settings, project)
    run = enqueue_run(db, project, branch_name(payload.branch or project.default_branch), user.id)
    db.commit()
    return run_read(run, project)


@router.get("/runs/{run_id}")
def get_run(run_id: str, user: CurrentUser, db: DbSession):
    run, project = run_in_team(db, user, run_id)
    return run_read(run, project)


@router.post("/runs/{run_id}/cancel")
def cancel_run(run_id: str, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    run, project = run_in_team(db, user, run_id)
    if run.status not in ACTIVE:
        raise HTTPException(409, "该扫描任务已结束，无法取消")
    if run.scanner_task_id is not None and settings.sql_validator_url and project.scanner_url == settings.sql_validator_url:
        scanner = Scanner(settings.sql_validator_url)
        try:
            scanner.cancel(run.scanner_task_id, run.id)
        except ScannerError as exc:
            if exc.status not in (400, 404):
                raise HTTPException(502, "通知校验服务取消任务失败，请稍后重试") from exc
    now = sql_now()
    updated = db.execute(
        update(SqlValidationRun)
        .where(SqlValidationRun.id == run.id, SqlValidationRun.status.in_(ACTIVE))
        .values(status="CANCELLED", error_message="已手动取消扫描", finished_at=now, next_check_at=now)
    )
    db.commit()
    fresh = db.get(SqlValidationRun, run.id)
    if fresh is None:
        raise HTTPException(404, "找不到该扫描记录")
    if not updated.rowcount and fresh.status not in ACTIVE and fresh.status != "CANCELLED":
        raise HTTPException(409, "该扫描任务已完成，无法取消")
    return run_read(fresh, project)


@router.get("/runs/{run_id}/results")
def scan_results(
    run_id: str, user: CurrentUser, db: DbSession, settings: CurrentSettings,
    page: Annotated[int, Query(ge=1)] = 1, size: Annotated[int, Query(ge=1, le=100)] = 30,
    status: Literal["PASS", "FAIL", "SKIP", "ERROR"] | None = None,
    keyword: Annotated[str | None, Query(max_length=200)] = None,
    sql_type: Annotated[Literal["SELECT", "INSERT", "UPDATE", "DELETE", "UNKNOWN"] | None, Query(alias="sqlType")] = None,
):
    run, project = run_in_team(db, user, run_id)
    if run.scanner_task_id is None:
        return {"items": [], "total": 0}
    scanner = scanner_at(settings, project)
    try:
        result = scanner.results(run.scanner_task_id, run.id, page, size, status, keyword=keyword, sql_type=sql_type)
    except ScannerError as exc:
        raise HTTPException(502, "暂时无法读取 SQL 校验明细") from exc
    return {"items": [item.model_dump(exclude={"taskId"}) for item in result.content], "total": result.totalElements}


@router.get("/teams/{team_id}/schedules")
def schedules(team_id: str, user: CurrentUser, db: DbSession):
    team_service.require_team_access(db, team_id, user.id)
    rows = db.execute(select(SqlValidationSchedule, SqlValidationProject).join(
        SqlValidationProject, SqlValidationProject.id == SqlValidationSchedule.project_id,
    ).where(SqlValidationProject.team_id == team_id).order_by(SqlValidationProject.name, SqlValidationSchedule.daily_time)).all()
    all_recipient_ids = [uid for schedule, _ in rows for uid in schedule.recipient_ids]
    names = recipient_name_map(db, all_recipient_ids)
    return [schedule_read(schedule, project, names) for schedule, project in rows]


def apply_schedule(
    db: Session, settings: Settings, schedule: SqlValidationSchedule,
    project: SqlValidationProject, payload: ScheduleRequest,
) -> dict:
    scanner_at(settings, project)
    schedule.project_id = project.id
    schedule.branch = branch_name(payload.branch or project.default_branch)
    schedule.daily_time = payload.daily_time
    schedule.recipient_ids = selected_recipients(db, project.team_id, payload.recipient_ids)
    schedule.enabled = payload.enabled
    schedule.next_run_at = (
        next_daily_run(payload.daily_time, settings.notification_timezone, sql_now()) if payload.enabled else None
    )
    db.add(schedule)
    db.commit()
    return schedule_read(schedule, project, recipient_name_map(db, schedule.recipient_ids))


@router.post("/teams/{team_id}/schedules", status_code=201)
def new_schedule(team_id: str, payload: ScheduleRequest, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    team_service.require_role(db, team_id, user.id, *MANAGERS)
    project = project_in_team(db, team_id, payload.project_id)
    return apply_schedule(db, settings, SqlValidationSchedule(), project, payload)


@router.put("/schedules/{schedule_id}")
def change_schedule(schedule_id: str, payload: ScheduleRequest, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    schedule, previous = managed_schedule(db, user, schedule_id)
    project = project_in_team(db, previous.team_id, payload.project_id)
    return apply_schedule(db, settings, schedule, project, payload)


@router.patch("/schedules/{schedule_id}/enabled")
def set_schedule_enabled(
    schedule_id: str, payload: ScheduleState, user: CurrentUser, db: DbSession, settings: CurrentSettings,
):
    schedule, project = managed_schedule(db, user, schedule_id)
    if payload.enabled and not schedule.enabled:
        scanner_at(settings, project)
        selected_recipients(db, project.team_id, schedule.recipient_ids)
        schedule.next_run_at = next_daily_run(schedule.daily_time, settings.notification_timezone, sql_now())
    elif not payload.enabled:
        schedule.next_run_at = None
    schedule.enabled = payload.enabled
    db.commit()
    return schedule_read(schedule, project, recipient_name_map(db, schedule.recipient_ids))


@router.delete("/schedules/{schedule_id}", status_code=204)
def delete_schedule(schedule_id: str, user: CurrentUser, db: DbSession):
    schedule, _project = managed_schedule(db, user, schedule_id)
    db.delete(schedule)
    db.commit()
    return Response(status_code=204)


@router.post("/schedules/{schedule_id}/run", status_code=201)
def run_schedule_now(schedule_id: str, user: CurrentUser, db: DbSession, settings: CurrentSettings):
    schedule, project = managed_schedule(db, user, schedule_id)
    scanner_at(settings, project)
    selected_recipients(db, project.team_id, schedule.recipient_ids)
    run = enqueue_run(db, project, schedule.branch, user.id, schedule)
    db.commit()
    return run_read(run, project)
