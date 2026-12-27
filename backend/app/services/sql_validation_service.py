import logging
import re
from dataclasses import dataclass
from datetime import UTC, datetime, time, timedelta
from threading import Event, Thread
from urllib.parse import urlencode
from zoneinfo import ZoneInfo

import httpx
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator
from sqlalchemy import delete, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.config import Settings
from app.db.session import SessionLocal
from app.models.auth import SystemRole, User, UserStatus
from app.models.notification import NotificationType
from app.models.sql_validation import SqlValidationProject, SqlValidationRun, SqlValidationSchedule, sql_now
from app.models.team import Team, TeamMember, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNoteCategory, TeamNoteSourceType
from app.schemas.team import TeamNoteCreate
from app.services import notification_dispatcher, team_note_service
from app.services.external_notification_service import public_route_url

logger = logging.getLogger(__name__)
ACTIVE = ("QUEUED", "STARTING", "PENDING", "RUNNING")
TERMINAL = ("DONE", "FAILED", "CANCELLED")
REPORT_CATEGORY = "SQL 校验日报"
REPORT_FAILURE_PREVIEW_LIMIT = 20


class ScannerError(Exception):
    def __init__(
        self,
        status: int | None = None,
        *,
        connection_failed: bool = False,
        detail: str | None = None,
    ):
        self.status = status
        self.connection_failed = connection_failed
        self.detail = detail
        super().__init__("SQL 校验服务请求失败")


class ScannerRepository(BaseModel):
    id: int = Field(gt=0)
    name: str = Field(min_length=1, max_length=120)
    branch: str | None = None


class ScannerTask(BaseModel):
    id: int = Field(gt=0)
    name: str
    status: str
    totalCount: int | None = None
    passCount: int | None = None
    failCount: int | None = None
    skipCount: int | None = None
    errorCount: int | None = None
    errorMsg: str | None = None

    def counts(self) -> dict[str, int]:
        return {
            "total": self.totalCount or 0,
            "pass": self.passCount or 0,
            "fail": self.failCount or 0,
            "skip": self.skipCount or 0,
            "error": self.errorCount or 0,
        }


class ScannerSummary(BaseModel):
    model_config = ConfigDict(populate_by_name=True)

    total: int = 0
    pass_count: int = Field(default=0, alias="pass")
    fail: int = 0
    skip: int = 0
    error: int = 0

    def counts(self) -> dict[str, int]:
        return {
            "total": max(self.total, 0),
            "pass": max(self.pass_count, 0),
            "fail": max(self.fail, 0),
            "skip": max(self.skip, 0),
            "error": max(self.error, 0),
        }


class ScannerResult(BaseModel):
    id: int
    taskId: int
    mapperFile: str | None = None
    mapperPath: str | None = None
    datasourceName: str | None = None
    schemaName: str | None = None
    namespace: str | None = None
    statementId: str
    sqlType: str | None = None
    status: str
    rawXml: str | None = None
    renderedSql: str | None = None
    filledSql: str | None = None
    errorMsg: str | None = None
    aiDiagnosis: str | None = None
    executeMs: int | None = None

    @field_validator("mapperPath")
    @classmethod
    def display_mapper_path(cls, path: str | None) -> str | None:
        if path is None:
            return None
        path = path.replace("\\", "/")
        return path.rsplit("/", 1)[-1] if re.match(r"^(?:[a-zA-Z]:)?/", path) else path

    @field_validator("aiDiagnosis")
    @classmethod
    def display_ai_diagnosis(cls, diagnosis: str | None) -> str | None:
        if diagnosis and diagnosis.startswith(("AI 诊断失败：", "AI 诊断超时：")):
            return "AI 诊断暂不可用，校验结果已保留。"
        return diagnosis


class ScannerResultPage(BaseModel):
    content: list[ScannerResult]
    totalElements: int


def sanitize_message(text: str | None, *, limit: int = 255) -> str | None:
    if not text:
        return None
    # Git/JDBC failures can contain connection URI parameters. Keep the readable error only.
    cleaned = re.sub(r"\b[a-zA-Z][a-zA-Z0-9+.-]*:[^\s'\"<>]+", "[连接地址]", text)
    cleaned = " ".join(cleaned.split())
    return cleaned[:limit] if cleaned else None


def scanner_task_name(run_id: str) -> str:
    return f"WorkFollow SQL {run_id}"


class Scanner:
    def __init__(self, url: str):
        self.url = url

    def _request(self, method: str, path: str, *, expect_json: bool = True, **kwargs):
        try:
            with httpx.Client(timeout=6, trust_env=False, follow_redirects=False) as client:
                response = client.request(method, self.url + path, **kwargs)
                response.raise_for_status()
                if not expect_json:
                    return None
                return response.json()
        except (httpx.ConnectError, httpx.ConnectTimeout) as exc:
            raise ScannerError(connection_failed=True) from exc
        except httpx.HTTPStatusError as exc:
            detail: str | None = None
            try:
                body = exc.response.json()
                if isinstance(body, dict) and isinstance(body.get("message"), str):
                    detail = sanitize_message(body["message"])
            except ValueError:
                detail = None
            raise ScannerError(exc.response.status_code, detail=detail) from exc
        except (httpx.HTTPError, ValueError) as exc:
            raise ScannerError() from exc

    def repositories(self) -> list[ScannerRepository]:
        rows = self._request("GET", "/api/git-configs")
        if not isinstance(rows, list):
            raise ScannerError()
        try:
            return [ScannerRepository.model_validate(row) for row in rows]
        except ValidationError as exc:
            raise ScannerError() from exc

    def _task(self, data, run_id: str) -> ScannerTask:
        try:
            task = ScannerTask.model_validate(data)
        except ValidationError as exc:
            raise ScannerError() from exc
        if task.name != scanner_task_name(run_id) or task.status not in ("PENDING", "RUNNING", *TERMINAL):
            raise ScannerError()
        return task

    def start(self, git_config_id: int, run: SqlValidationRun) -> ScannerTask:
        data = self._request("POST", "/api/tasks", json={
            "name": scanner_task_name(run.id),
            "sourceType": "GIT",
            "gitConfigId": git_config_id,
            "gitBranch": run.branch,
        })
        return self._task(data, run.id)

    def find_started(self, run_id: str) -> ScannerTask | None:
        rows = self._request("GET", "/api/tasks")
        if not isinstance(rows, list):
            raise ScannerError()
        for row in rows:
            if isinstance(row, dict) and row.get("name") == scanner_task_name(run_id):
                return self._task(row, run_id)
        return None

    def task(self, task_id: int, run_id: str) -> ScannerTask:
        task = self._task(self._request("GET", f"/api/tasks/{task_id}"), run_id)
        if task.id != task_id:
            raise ScannerError()
        return task

    def summary(self, task_id: int) -> ScannerSummary:
        try:
            return ScannerSummary.model_validate(self._request("GET", f"/api/tasks/{task_id}/summary"))
        except ValidationError as exc:
            raise ScannerError() from exc

    def cancel(self, task_id: int, run_id: str) -> None:
        self.task(task_id, run_id)
        self._request("POST", f"/api/tasks/{task_id}/cancel", expect_json=False)

    def results(
        self,
        task_id: int,
        run_id: str,
        page: int,
        size: int,
        status: str | None = None,
        keyword: str | None = None,
        sql_type: str | None = None,
    ) -> ScannerResultPage:
        self.task(task_id, run_id)
        params: dict[str, int | str] = {"page": page - 1, "size": size}
        if status:
            params["status"] = status
        if keyword and keyword.strip():
            params["keyword"] = keyword.strip()
        if sql_type and sql_type.strip():
            params["sqlType"] = sql_type.strip()
        try:
            result = ScannerResultPage.model_validate(
                self._request("GET", f"/api/tasks/{task_id}/results", params=params)
            )
        except ValidationError as exc:
            raise ScannerError() from exc
        if any(row.taskId != task_id for row in result.content):
            raise ScannerError()
        return result


def utc_string(value: datetime | None) -> str | None:
    return value.replace(tzinfo=UTC).isoformat(timespec="seconds") if value is not None else None


def next_daily_run(daily_time: str, zone: str, now: datetime) -> datetime:
    local = now.replace(tzinfo=UTC).astimezone(ZoneInfo(zone))
    due = datetime.combine(local.date(), time.fromisoformat(daily_time), local.tzinfo)
    if due <= local:
        due += timedelta(days=1)
    return due.astimezone(UTC).replace(tzinfo=None)


def active_recipients(db: Session, team_id: str, ids: list[str] | None = None) -> list[User]:
    statement = select(User).join(TeamMember, TeamMember.user_id == User.id).where(
        TeamMember.team_id == team_id, TeamMember.status == TeamMemberStatus.ACTIVE,
        User.status == UserStatus.ACTIVE,
    )
    if ids is not None:
        statement = statement.where(User.id.in_(ids))
    return list(db.scalars(statement.order_by(User.nickname, User.username)))


def enqueue_run(
    db: Session, project: SqlValidationProject, branch: str,
    requester: str | None = None, schedule: SqlValidationSchedule | None = None,
    *, now: datetime | None = None,
) -> SqlValidationRun:
    now = now or sql_now()
    run = SqlValidationRun(
        project_id=project.id, branch=branch, requested_by_id=requester,
        schedule_id=schedule.id if schedule else None,
        recipient_ids=list(schedule.recipient_ids) if schedule else [],
        created_at=now, next_check_at=now,
    )
    db.add(run)
    return run


def enqueue_due_runs(db: Session, settings: Settings, now: datetime) -> None:
    due = db.execute(
        select(SqlValidationSchedule, SqlValidationProject)
        .join(SqlValidationProject, SqlValidationProject.id == SqlValidationSchedule.project_id)
        .join(Team, Team.id == SqlValidationProject.team_id)
        .where(SqlValidationSchedule.enabled.is_(True), SqlValidationSchedule.next_run_at <= now,
               SqlValidationProject.scanner_url == settings.sql_validator_url, Team.status == TeamStatus.ACTIVE)
        .order_by(SqlValidationSchedule.next_run_at)
        .limit(25)
    ).all()
    for schedule, project in due:
        advanced = db.execute(update(SqlValidationSchedule).where(
            SqlValidationSchedule.id == schedule.id, SqlValidationSchedule.enabled.is_(True),
            SqlValidationSchedule.next_run_at == schedule.next_run_at,
        ).values(next_run_at=next_daily_run(schedule.daily_time, settings.notification_timezone, now)))
        if advanced.rowcount:
            enqueue_run(db, project, schedule.branch, schedule=schedule, now=now)
    db.commit()


def report_category(db: Session, team_id: str) -> TeamNoteCategory:
    query = select(TeamNoteCategory).where(
        TeamNoteCategory.team_id == team_id, TeamNoteCategory.name == REPORT_CATEGORY,
    )
    category = db.scalar(query)
    if category is not None:
        return category
    try:
        with db.begin_nested():
            return team_note_service.create_category(db, team_id, REPORT_CATEGORY, 90, commit=False)
    except IntegrityError:
        return db.scalars(query).one()


def scan_path(team_id: str, run_id: str) -> str:
    return "/sql-validation?" + urlencode({"teamId": team_id, "run": run_id})


def knowledge_path(team_id: str, note_id: str) -> str:
    return "/notes?" + urlencode({"view": "knowledge", "teamId": team_id, "knowledge": note_id})


def publish_report(
    db: Session,
    settings: Settings,
    run: SqlValidationRun,
    project: SqlValidationProject,
    *,
    failure_items: list[ScannerResult] | None = None,
) -> None:
    if not run.scheduled or run.report_note_id:
        return
    team = db.get(Team, project.team_id)
    if team is None or team.status != TeamStatus.ACTIVE:
        return

    completed = (run.finished_at or sql_now()).replace(tzinfo=UTC).astimezone(ZoneInfo(settings.notification_timezone))
    title = f"{completed:%Y-%m-%d} SQL 校验日报 · {project.name}"[:200]
    counts = run.counts
    state = {"DONE": "扫描完成", "FAILED": "扫描失败", "CANCELLED": "扫描已取消"}[run.status]
    totals = " · ".join(f"{label} {counts.get(key, 0)}" for key, label in (
        ("total", "共"), ("pass", "通过"), ("fail", "失败"), ("skip", "跳过"), ("error", "异常"),
    ))
    summary = f"{project.name} · {run.branch} · {state} · {totals}"
    lines = [f"仓库：{project.name}", f"分支：{run.branch}", f"结果：{state} · {totals}"]
    if run.error_message:
        lines.append(f"异常说明：{run.error_message}")

    path = scan_path(team.id, run.id)
    url = public_route_url(path, settings)
    category = report_category(db, team.id)
    content: list[dict] = [{"type": "paragraph", "content": [{"type": "text", "text": line}]} for line in lines]
    plain_lines = list(lines)

    previews = list(failure_items or [])[:REPORT_FAILURE_PREVIEW_LIMIT]
    if previews:
        problem_total = counts.get("fail", 0) + counts.get("error", 0)
        heading_text = (
            f"失败与异常明细（展示前 {len(previews)} 项，共 {problem_total} 项）"
            if problem_total > len(previews)
            else f"失败与异常明细（共 {len(previews)} 项）"
        )
        content.append({"type": "heading", "attrs": {"level": 3}, "content": [{"type": "text", "text": heading_text}]})
        plain_lines.append(heading_text)
        list_items: list[dict] = []
        for item in previews:
            location = item.mapperPath or item.mapperFile or "未知 Mapper"
            reason = sanitize_message(item.errorMsg, limit=160) or "无错误详情"
            status_label = "失败" if item.status == "FAIL" else "异常"
            item_text = f"[{status_label}] {location} · {item.statementId} — {reason}"
            plain_lines.append(item_text)
            list_items.append({
                "type": "listItem",
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": item_text}]}],
            })
        content.append({"type": "bulletList", "content": list_items})

    # Keep the in-note link as a WorkFollow-relative route so clicking it inside
    # the knowledge base always resolves to the current host/port and SPA router.
    content.append({"type": "paragraph", "content": [{
        "type": "text", "text": "查看完整扫描结果",
        "marks": [{"type": "link", "attrs": {"href": path}}],
    }]})
    note = team_note_service.create_team_note(db, team.id, team.owner_id, TeamNoteCreate(
        title=title, category_id=category.id, tags=["SQL 校验"],
        content_json={"type": "doc", "content": content}, plain_text="\n".join(plain_lines),
    ), source_type=TeamNoteSourceType.ASSISTANT_REPORT, commit=False)
    run.report_note_id = note.id

    recipients = active_recipients(db, team.id, run.recipient_ids)
    event_key = f"sql-validation:{run.id}"
    delivery = notification_dispatcher.dispatch_event(
        db, event="SQL_VALIDATION_REPORT", participant_ids=[user.id for user in recipients],
        actor_user_id=None, in_app_type=NotificationType.TEAM_REPORT, external_type=NotificationType.TEAM_REPORT,
        title=title, body=summary, external_message=f"【SQL 校验日报】{summary}",
        data_json={
            "eventType": "SQL_VALIDATION_REPORT", "eventKey": event_key, "teamId": team.id, "teamName": team.name,
            "noteId": note.id, "teamNoteId": note.id, "runId": run.id, "url": url,
            "knowledgeUrl": public_route_url(knowledge_path(team.id, note.id), settings),
        },
        event_key=event_key, settings=settings, commit=False,
    )
    run.external_count = delivery.external_count


@dataclass(frozen=True)
class PollResult:
    status: str
    task: ScannerTask | None = None
    counts: dict[str, int] | None = None
    message: str | None = None
    seconds: int = 3


def task_update(task: ScannerTask, *, live_counts: dict[str, int] | None = None) -> PollResult:
    message = sanitize_message(task.errorMsg)
    counts = task.counts()
    if live_counts and live_counts.get("total", 0) > counts.get("total", 0):
        counts = live_counts
    return PollResult(task.status, task=task, counts=counts, message=message)


def fetch_failure_preview(
    scanner: Scanner,
    task_id: int,
    run_id: str,
    counts: dict[str, int],
) -> list[ScannerResult]:
    items: list[ScannerResult] = []
    remaining = REPORT_FAILURE_PREVIEW_LIMIT
    for status_key, count_key in (("FAIL", "fail"), ("ERROR", "error")):
        if remaining <= 0 or counts.get(count_key, 0) <= 0:
            continue
        try:
            page = scanner.results(task_id, run_id, 1, remaining, status=status_key)
        except ScannerError:
            return items
        items.extend(page.content[:remaining])
        remaining = REPORT_FAILURE_PREVIEW_LIMIT - len(items)
    return items


def _task_missing_error(exc: ScannerError) -> bool:
    if exc.status == 404:
        return True
    # Spring Boot's GlobalExceptionHandler maps IllegalArgumentException("任务不存在：...") to HTTP 400.
    return exc.status == 400 and (exc.detail is None or "不存在" in exc.detail)


def _with_live_progress(scanner: Scanner, task: ScannerTask) -> PollResult:
    live_counts: dict[str, int] | None = None
    if task.status == "RUNNING" and task.counts().get("total", 0) == 0:
        try:
            live_counts = scanner.summary(task.id).counts()
        except ScannerError:
            live_counts = None
    return task_update(task, live_counts=live_counts)


def poll_scan(
    scanner: Scanner, project: SqlValidationProject, run: SqlValidationRun, previous: str, now: datetime,
) -> PollResult:
    launch_deadline = run.created_at + timedelta(minutes=2)
    try:
        if run.scanner_task_id is not None:
            return _with_live_progress(scanner, scanner.task(run.scanner_task_id, run.id))
        if previous == "QUEUED":
            return _with_live_progress(scanner, scanner.start(project.git_config_id, run))
        # A restart or lost response may have occurred after Java accepted the task.
        existing = scanner.find_started(run.id)
        if existing:
            return _with_live_progress(scanner, existing)
    except ScannerError as exc:
        if run.scanner_task_id is not None:
            if _task_missing_error(exc):
                return PollResult("FAILED", message="校验服务中找不到对应扫描任务")
            if now < run.created_at + timedelta(hours=3):
                return PollResult(previous, message="等待校验服务恢复", seconds=8)
        elif previous == "QUEUED":
            if exc.status in (400, 401, 403, 404, 422):
                return PollResult("FAILED", message=exc.detail or "校验服务拒绝了任务，请核对仓库配置和分支")
            if exc.connection_failed and now < launch_deadline:
                return PollResult("QUEUED", message="等待连接校验服务", seconds=8)
    if run.scanner_task_id is None and now < launch_deadline:
        return PollResult("STARTING", message="等待确认扫描任务", seconds=5)
    return PollResult("FAILED", message="未能取得校验服务的扫描结果")


def delete_project_cascade(db: Session, project_id: str) -> None:
    db.execute(delete(SqlValidationRun).where(SqlValidationRun.project_id == project_id))
    db.execute(delete(SqlValidationSchedule).where(SqlValidationSchedule.project_id == project_id))
    db.execute(delete(SqlValidationProject).where(SqlValidationProject.id == project_id))


class SqlValidationWorker:
    def __init__(self, settings: Settings, sessions=SessionLocal):
        self.settings = settings
        self.sessions = sessions
        self.scanner = Scanner(settings.sql_validator_url)
        self._stop = Event()
        self._thread: Thread | None = None

    def start(self) -> None:
        if self.settings.sql_validator_url and self._thread is None:
            self._thread = Thread(target=self._loop, name="workfollow-sql-validation", daemon=True)
            self._thread.start()

    def stop(self) -> None:
        if self._thread is not None:
            self._stop.set()
            self._thread.join(timeout=8)

    def _loop(self) -> None:
        while not self._stop.is_set():
            try:
                self.tick()
            except Exception:
                logger.exception("SQL 校验后台检查失败")
            self._stop.wait(2)

    def tick(self, now: datetime | None = None) -> None:
        now = now or sql_now()
        with self.sessions() as db:
            enqueue_due_runs(db, self.settings, now)
        for _ in range(8):
            if self._stop.is_set() or not self.poll_next(now):
                break

    def poll_next(self, now: datetime) -> bool:
        lease = now + timedelta(seconds=45)
        with self.sessions() as db:
            run = db.scalar(select(SqlValidationRun).where(
                SqlValidationRun.status.in_(ACTIVE), SqlValidationRun.next_check_at <= now,
            ).order_by(SqlValidationRun.next_check_at, SqlValidationRun.id).limit(1))
            if run is None:
                return False
            previous = run.status
            claimed = db.execute(update(SqlValidationRun).where(
                SqlValidationRun.id == run.id, SqlValidationRun.status == previous,
                SqlValidationRun.next_check_at == run.next_check_at,
            ).values(next_check_at=lease, status="STARTING" if previous == "QUEUED" else previous))
            if not claimed.rowcount:
                return False
            project = db.get(SqlValidationProject, run.project_id)
            if project is None:
                db.execute(update(SqlValidationRun).where(SqlValidationRun.id == run.id).values(
                    status="CANCELLED", error_message="关联仓库已解绑", finished_at=now, next_check_at=now,
                ))
                db.commit()
                return True
            team = db.get(Team, project.team_id)
            can_start = team is not None and team.status == TeamStatus.ACTIVE
            if can_start and not run.scheduled:
                requester = db.get(User, run.requested_by_id) if run.requested_by_id else None
                can_start = bool(requester and requester.status == UserStatus.ACTIVE and (
                    requester.system_role == SystemRole.ROOT or active_recipients(db, team.id, [requester.id])
                ))
            db.commit()

        if not can_start:
            result = PollResult("CANCELLED", message="此扫描的团队访问已失效")
        elif project.scanner_url != self.settings.sql_validator_url:
            result = PollResult("FAILED", message="校验服务地址已变化，请重新绑定仓库")
        else:
            result = poll_scan(self.scanner, project, run, previous, now)

        changes: dict[str, object] = dict(
            status=result.status,
            error_message=result.message,
            next_check_at=now + timedelta(seconds=result.seconds),
        )
        task_id = result.task.id if result.task else run.scanner_task_id
        effective_counts = result.counts if result.counts is not None else (result.task.counts() if result.task else run.counts)
        if result.task:
            changes["scanner_task_id"] = result.task.id
        if result.counts is not None or result.task is not None:
            changes["counts"] = effective_counts
        if result.status in TERMINAL:
            changes["finished_at"] = now

        failure_items: list[ScannerResult] = []
        if (
            result.status == "DONE"
            and run.scheduled
            and task_id is not None
            and project.scanner_url == self.settings.sql_validator_url
            and (effective_counts.get("fail", 0) > 0 or effective_counts.get("error", 0) > 0)
        ):
            failure_items = fetch_failure_preview(self.scanner, task_id, run.id, effective_counts)

        with self.sessions() as db:
            saved = db.execute(update(SqlValidationRun).where(
                SqlValidationRun.id == run.id, SqlValidationRun.next_check_at == lease,
            ).values(**changes))
            if saved.rowcount and result.status in TERMINAL:
                fresh_run = db.get(SqlValidationRun, run.id)
                fresh_project = db.get(SqlValidationProject, run.project_id)
                if fresh_run is not None and fresh_project is not None:
                    publish_report(db, self.settings, fresh_run, fresh_project, failure_items=failure_items)
            db.commit()
        return True
