from __future__ import annotations

import asyncio
import logging
import re
from dataclasses import dataclass
from typing import Literal
from urllib.parse import quote, urlparse

import httpx
import websockets
from fastapi import APIRouter, HTTPException, Query, Request, Response, WebSocket, WebSocketDisconnect, status
from fastapi.responses import RedirectResponse, StreamingResponse
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, or_, select
from sqlalchemy.orm import Session

from app.core.config import Settings, get_settings
from app.core.dependencies import CurrentSettings, CurrentUser, DbSession
from app.db.session import SessionLocal
from app.models.auth import AuthSession, SystemRole, User, UserStatus
from app.models.dsh_grant import DshTeamEnvironmentGrant
from app.models.team import Team, TeamMember, TeamMemberStatus, TeamStatus
from app.models.todo import local_now
from app.services.auth_service import SESSION_COOKIE_NAME, hash_session_token

logger = logging.getLogger(__name__)

api_router = APIRouter(prefix="/dsh", tags=["dsh"])
proxy_router = APIRouter(tags=["dsh-proxy"], include_in_schema=False)

HOP_BY_HOP_HEADERS = frozenset({
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "content-length",
    "content-encoding",
})


class UpdateTeamGrantsPayload(BaseModel):
    model_config = ConfigDict(extra="forbid")
    environments: list[str]
    log_envs: list[str] | None = None
    database_envs: list[str] | None = None


class UpdateConcurrencyLimitsPayload(BaseModel):
    model_config = ConfigDict(extra="forbid")
    max_concurrent: int = Field(ge=1, le=50)
    admin_reserved_concurrent: int = Field(default=1, ge=0, le=10)
    max_per_user: int = Field(ge=1, le=10)
    max_queue_size: int = Field(ge=0, le=200)
    queue_wait_timeout_seconds: int = Field(ge=5, le=3600)


def _require_enabled(settings: Settings) -> None:
    if not settings.dsh_enabled:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="代码助手未启用")


def _require_root(user: User) -> None:
    if user.system_role != SystemRole.ROOT:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="仅系统管理员可执行此操作")


def _user_from_cookie(token: str | None, db: Session) -> User | None:
    if not token:
        return None
    session = db.scalar(
        select(AuthSession).where(
            AuthSession.token_hash == hash_session_token(token),
            AuthSession.revoked_at.is_(None),
            AuthSession.expires_at > local_now(),
        )
    )
    if session is None:
        return None
    user = db.get(User, session.user_id)
    if user is None or user.status != UserStatus.ACTIVE:
        return None
    return user


@dataclass(frozen=True)
class DshAccess:
    code: tuple[str, ...]
    logs: tuple[str, ...] = ()
    database: tuple[str, ...] = ()


def resolve_access(user: User, db: Session, settings: Settings) -> DshAccess:
    configured = tuple(settings.dsh_environments)
    if user.system_role == SystemRole.ROOT:
        return DshAccess(configured, configured, configured)

    rows = db.scalars(
        select(DshTeamEnvironmentGrant)
        .join(Team, Team.id == DshTeamEnvironmentGrant.team_id)
        .join(TeamMember, TeamMember.team_id == Team.id)
        .where(
            Team.status == TeamStatus.ACTIVE,
            TeamMember.user_id == user.id,
            TeamMember.status == TeamMemberStatus.ACTIVE,
        )
    ).all()
    return _granted_access(rows, configured)


def _granted_access(rows, configured) -> DshAccess:
    granted = {row.env_code for row in rows}
    codes = tuple(env for env in configured if env in granted)
    return DshAccess(codes, codes, codes)


def _build_bridge_headers(
    incoming_headers: dict[str, str] | list[tuple[str, str]],
    user: User,
    allowed_envs: DshAccess,
    settings: Settings,
    *,
    is_websocket: bool = False,
) -> dict[str, str]:
    items = incoming_headers.items() if isinstance(incoming_headers, dict) else incoming_headers
    out: dict[str, str] = {}
    for key, value in items:
        low = key.lower()
        if low in HOP_BY_HOP_HEADERS:
            continue
        if low in {"cookie", "authorization", "host", "origin"} or low.startswith("x-wf-"):
            continue
        if low == "accept-encoding":
            continue
        if is_websocket and (low.startswith("sec-websocket-") or low == "upgrade"):
            continue
        out[key] = value

    if not is_websocket:
        out["Accept-Encoding"] = "identity"

    out["X-WF-Internal-Token"] = settings.dsh_internal_token
    out["X-WF-User-Id"] = user.id
    out["X-WF-User-Role"] = user.system_role.value
    out["X-WF-Allowed-Envs"] = ",".join(allowed_envs.code)
    out["X-WF-Log-Envs"] = ",".join(allowed_envs.logs)
    out["X-WF-Database-Envs"] = ",".join(allowed_envs.database)
    return out


def _upstream_http_url(settings: Settings, path: str, query: str) -> str:
    base = settings.dsh_web_url.rstrip("/")
    clean_path = path.lstrip("/")
    url = f"{base}/{clean_path}" if clean_path else f"{base}/"
    return f"{url}?{query}" if query else url


def _upstream_ws_url(settings: Settings, path: str, query: str) -> str:
    parsed = urlparse(settings.dsh_web_url.rstrip("/"))
    ws_scheme = "wss" if parsed.scheme == "https" else "ws"
    base = f"{ws_scheme}://{parsed.netloc}{parsed.path}".rstrip("/")
    clean_path = path.lstrip("/")
    url = f"{base}/{clean_path}" if clean_path else f"{base}/"
    return f"{url}?{query}" if query else url


def _display_load(load: dict | None, user: User, db: Session) -> dict | None:
    if load is None:
        return None

    groups = {key: load.get(key, []) for key in ("active_users", "queued_users")}
    user_ids = {row["user_id"] for rows in groups.values() for row in rows if row["kind"] == "user"}
    names = {}
    if user_ids:
        users = db.execute(select(User.id, User.nickname, User.username).where(User.id.in_(user_ids)))
        names = {user_id: (nickname or "").strip() or username for user_id, nickname, username in users}

    def display(row: dict) -> dict:
        user_id = row["user_id"]
        scheduled = row["kind"] == "schedule"
        return {
            "user_id": user_id,
            "display_name": "系统定时巡检" if scheduled else names.get(user_id, "其他用户"),
            "env_code": row.get("env_code"),
            "kind": "schedule" if scheduled else "user",
            "pool": "admin" if row.get("pool") == "admin" else "standard",
            "count": row["count"],
            "is_me": not scheduled and user_id == user.id,
        }

    standard_running = load.get("standard_running", load["running"])
    standard_queued = load.get("standard_queued", load["queued"])
    return {
        "running": standard_running,
        "queued": standard_queued,
        "standard_running": standard_running,
        "standard_queued": standard_queued,
        "admin_running": load.get("admin_running", 0),
        "admin_queued": load.get("admin_queued", 0),
        **{key: [display(row) for row in rows] for key, rows in groups.items()},
    }


@api_router.get("/status")
async def dsh_status(user: CurrentUser, db: DbSession, settings: CurrentSettings) -> dict:
    is_admin = user.system_role == SystemRole.ROOT
    if not settings.dsh_enabled:
        return {
            "enabled": False,
            "online": False,
            "is_admin": is_admin,
            "environments": [],
            "allowed_envs": [],
            "limits": None,
            "load": None,
        }

    allowed = resolve_access(user, db, settings)
    online = False
    limits = None
    load = None
    try:
        headers = _build_bridge_headers({}, user, allowed, settings)
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(connect=2.0, read=2.0, write=2.0, pool=2.0),
            trust_env=False,
        ) as client:
            resp = await client.get(_upstream_http_url(settings, "internal/workfollow/limits", ""), headers=headers)
            online = resp.status_code < 500
            if resp.status_code == 200:
                payload = resp.json()
                limits = payload.get("limits")
                load = _display_load(payload.get("load"), user, db)
    except (httpx.HTTPError, ValueError):
        online = False

    return {
        "enabled": True,
        "online": online,
        "is_admin": is_admin,
        "environments": list(settings.dsh_environments),
        "allowed_envs": allowed.code,
        "log_envs": allowed.logs,
        "database_envs": allowed.database,
        "limits": limits,
        "load": load,
    }


@api_router.get("/limits")
async def get_concurrency_limits(user: CurrentUser, db: DbSession, settings: CurrentSettings) -> dict:
    _require_enabled(settings)
    _require_root(user)
    allowed = resolve_access(user, db, settings)
    headers = _build_bridge_headers({}, user, allowed, settings)
    try:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(connect=5.0, read=5.0, write=5.0, pool=5.0),
            trust_env=False,
        ) as client:
            resp = await client.get(_upstream_http_url(settings, "internal/workfollow/limits", ""), headers=headers)
            if resp.status_code != 200:
                raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="读取并发配置失败")
            payload = resp.json()
            return {**payload, "load": _display_load(payload.get("load"), user, db)}
    except httpx.HTTPError as exc:
        raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="DSH 服务暂不可用") from exc


@api_router.put("/limits")
async def update_concurrency_limits(
    payload: UpdateConcurrencyLimitsPayload,
    user: CurrentUser,
    db: DbSession,
    settings: CurrentSettings,
) -> dict:
    _require_enabled(settings)
    _require_root(user)
    allowed = resolve_access(user, db, settings)
    headers = _build_bridge_headers({"Content-Type": "application/json"}, user, allowed, settings)
    try:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(connect=5.0, read=5.0, write=5.0, pool=5.0),
            trust_env=False,
        ) as client:
            resp = await client.put(
                _upstream_http_url(settings, "internal/workfollow/limits", ""),
                headers=headers,
                json=payload.model_dump(exclude_unset=True),
            )
            if resp.status_code != 200:
                raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="更新并发配置失败")
            result = resp.json()
            return {**result, "load": _display_load(result.get("load"), user, db)}
    except httpx.HTTPError as exc:
        raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="DSH 服务暂不可用") from exc


class TaskControlAction(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["list", "teams", "run", "save"]
    id: str | None = Field(default=None, max_length=200)
    enabled: bool | None = Field(default=None, strict=True)
    primary: str = Field(default="", max_length=301)
    fallback: str = Field(default="", max_length=301)
    branches: list[str] = Field(default_factory=list, max_length=16)


@api_router.post("/task-control")
async def manage_scheduled_tasks(
    payload: TaskControlAction, user: CurrentUser, db: DbSession, settings: CurrentSettings,
) -> dict:
    _require_enabled(settings)
    _require_root(user)
    headers = _build_bridge_headers({"Content-Type": "application/json"}, user, resolve_access(user, db, settings), settings)
    try:
        async with httpx.AsyncClient(timeout=15, trust_env=False) as client:
            response = await client.post(
                _upstream_http_url(settings, "internal/workfollow/task-control", ""),
                headers=headers, json=payload.model_dump(exclude_none=True, exclude_unset=True),
            )
            if response.status_code == 400:
                raise HTTPException(status_code=400, detail=response.json().get("detail", "任务操作失败"))
            if response.status_code != 200:
                raise HTTPException(status_code=502, detail="请检查 DSH 桥接版本和管理员权限")
            return response.json()
    except (httpx.HTTPError, ValueError) as exc:
        raise HTTPException(status_code=502, detail="DSH 任务管理暂不可用") from exc


class PersonalFileAction(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["list", "download", "rename", "delete", "share"]
    path: str = Field(default="", max_length=4096)
    name: str | None = Field(default=None, max_length=255)


@api_router.post("/files")
async def personal_file(
    payload: PersonalFileAction, user: CurrentUser, db: DbSession, settings: CurrentSettings,
) -> Response:
    _require_enabled(settings)
    access = resolve_access(user, db, settings)
    if not access.code and user.system_role != SystemRole.ROOT and payload.action in {"rename", "share"}:
        raise HTTPException(status_code=403, detail="尚未获准使用工作区")
    headers = _build_bridge_headers({}, user, access, settings)
    try:
        async with httpx.AsyncClient(timeout=15, trust_env=False) as client:
            upstream = await client.post(
                _upstream_http_url(settings, "internal/workfollow/files", ""),
                headers=headers, json=payload.model_dump(),
            )
    except httpx.HTTPError as exc:
        raise HTTPException(status_code=502, detail="无法连接助手文件服务") from exc
    if upstream.status_code != 200:
        try:
            message = upstream.json().get("detail")
        except (ValueError, AttributeError):
            message = None
        raise HTTPException(status_code=upstream.status_code, detail=message or "请检查 DSH 桥接版本和文件状态")
    response_headers = {"Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff"}
    if payload.action == "download":
        name = quote(payload.path.rsplit("/", 1)[-1], safe="")
        response_headers["Content-Disposition"] = f"attachment; filename*=UTF-8''{name}"
        return Response(upstream.content, media_type="application/octet-stream", headers=response_headers)
    return Response(upstream.content, media_type="application/json", headers=response_headers)


@api_router.get("/user-files/{session_id}/{filename}")
async def download_user_file(
    session_id: str, filename: str, user: CurrentUser, db: DbSession, settings: CurrentSettings,
) -> StreamingResponse:
    _require_enabled(settings)
    if (
        re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session_id) is None
        or filename in {"", ".", ".."}
        or len(filename.encode("utf-8")) > 240
        or re.search(r'[\\/:*?"<>|\x00-\x1f\x7f]', filename)
    ):
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="文件名无效")

    encoded_name = quote(filename, safe="")
    upstream = _upstream_http_url(settings, f"internal/workfollow/user-files/{session_id}/{encoded_name}", "")
    headers = _build_bridge_headers({}, user, resolve_access(user, db, settings), settings)
    client = httpx.AsyncClient(timeout=10.0, trust_env=False, follow_redirects=False)
    try:
        response = await client.send(client.build_request("GET", upstream, headers=headers), stream=True)
    except httpx.HTTPError as exc:
        await client.aclose()
        raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="DSH 服务暂不可用") from exc

    if response.status_code != 200:
        await response.aclose()
        await client.aclose()
        code = response.status_code if response.status_code in {400, 403, 404} else 502
        raise HTTPException(status_code=code, detail="无法下载该文件")

    async def stream_file():
        try:
            async for chunk in response.aiter_bytes():
                yield chunk
        finally:
            await response.aclose()
            await client.aclose()

    return StreamingResponse(
        stream_file(),
        media_type="application/octet-stream",
        headers={
            "Content-Disposition": f"attachment; filename*=UTF-8''{encoded_name}",
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "private, no-store",
        },
    )


def _team_grant(team: Team, access: DshAccess) -> dict:
    return {
        "team_id": team.id, "team_name": team.name,
        "environments": access.code, "log_envs": access.logs, "database_envs": access.database,
    }


@api_router.get("/grants")
def list_team_grants(user: CurrentUser, db: DbSession, settings: CurrentSettings) -> dict:
    _require_enabled(settings)
    _require_root(user)
    teams = db.scalars(select(Team).where(Team.status == TeamStatus.ACTIVE).order_by(Team.name)).all()
    all_grants = db.scalars(select(DshTeamEnvironmentGrant)).all()
    by_team: dict[str, list[DshTeamEnvironmentGrant]] = {}
    for grant in all_grants:
        by_team.setdefault(grant.team_id, []).append(grant)

    configured = list(settings.dsh_environments)
    return {
        "environments": configured,
        "has_any_grants": bool(all_grants),
        "default_open_all_envs": False,
        "teams": [
            _team_grant(team, _granted_access(by_team.get(team.id, []), configured))
            for team in teams
        ],
    }


@api_router.put("/grants/{team_id}")
def update_team_grants(
    team_id: str,
    payload: UpdateTeamGrantsPayload,
    user: CurrentUser,
    db: DbSession,
    settings: CurrentSettings,
) -> dict:
    _require_enabled(settings)
    _require_root(user)
    team = db.scalar(select(Team).where(Team.id == team_id, Team.status == TeamStatus.ACTIVE))
    if team is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="团队不存在")

    allowed_set = set(settings.dsh_environments)
    invalid = [code for code in payload.environments if code not in allowed_set]
    if invalid:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=f"未知环境：{', '.join(invalid)}")

    ordered = [code for code in settings.dsh_environments if code in set(payload.environments)]
    selected = set(ordered)
    # Accept legacy clients. A selected environment now always includes both diagnostics.
    if (set(payload.log_envs or []) | set(payload.database_envs or [])) - selected:
        raise HTTPException(status_code=400, detail="请先授权对应的代码环境")
    db.execute(delete(DshTeamEnvironmentGrant).where(DshTeamEnvironmentGrant.team_id == team.id))
    for env_code in ordered:
        db.add(DshTeamEnvironmentGrant(
            team_id=team.id, env_code=env_code, created_by=user.id,
            allow_logs=True, allow_database=True,
        ))
    db.commit()
    codes = tuple(ordered)
    return _team_grant(team, DshAccess(codes, codes, codes))


@api_router.get("/access-check")
async def check_access(
    user: CurrentUser, db: DbSession, settings: CurrentSettings,
    q: str = Query(min_length=1, max_length=100),
) -> dict:
    _require_enabled(settings)
    _require_root(user)
    query = q.strip()
    if not query:
        raise HTTPException(status_code=400, detail="请输入用户名或姓名")
    headers = _build_bridge_headers({}, user, resolve_access(user, db, settings), settings)
    matches = db.scalars(select(User).where(or_(
        User.username.icontains(query, autoescape=True), User.nickname.icontains(query, autoescape=True),
    )).order_by((User.username == query).desc(), User.username).limit(10)).all()
    results = []
    for target in matches:
        rows = db.execute(
            select(Team, DshTeamEnvironmentGrant).join(TeamMember, TeamMember.team_id == Team.id)
            .outerjoin(DshTeamEnvironmentGrant, DshTeamEnvironmentGrant.team_id == Team.id)
            .where(TeamMember.user_id == target.id, TeamMember.status == TeamMemberStatus.ACTIVE,
                   Team.status == TeamStatus.ACTIVE).order_by(Team.name)
        )
        teams = {}
        for team, grant in rows:
            entry = teams.setdefault(team.id, {"team_id": team.id, "team_name": team.name, "environments": []})
            if grant and grant.env_code in settings.dsh_environments:
                entry["environments"].append(grant.env_code)
        results.append({
            "user_id": target.id, "username": target.username, "nickname": target.nickname,
            "role": target.system_role.value, "status": target.status.value,
            "teams": list(teams.values()), "allowed_envs": resolve_access(target, db, settings).code,
        })
    db.close()

    async def inspect(client, row):
        params = {key: row[key] for key in ("user_id", "role", "status")}
        params["allowed_envs"] = ",".join(row["allowed_envs"])
        try:
            response = await client.get(
                _upstream_http_url(settings, "internal/workfollow/access-inspect", ""), headers=headers, params=params,
            )
            response.raise_for_status()
            info = response.json()
            row["bridge"] = {key: info[key] for key in ("can_create_session", "tool_count", "reasons")}
            row["bridge"]["tool_source"] = info.get("tool_source", "policy")
            row["bridge"]["workspaces"] = [
                {key: ws[key] for key in ("env_code", "workspace_id", "path_exists")} for ws in info["workspaces"]
            ]
        except (httpx.HTTPError, ValueError, TypeError, KeyError):
            row["bridge"] = None

    async with httpx.AsyncClient(timeout=4, trust_env=False) as client:
        await asyncio.gather(*(inspect(client, row) for row in results))
    return {"users": results}


def _proxy_allowed(path: str, user: User, access: DshAccess) -> bool:
    # Internal bridge endpoints are only for typed WorkFollow routes.
    parts = path.replace("\\", "/").lower().split("/")
    return "internal" not in parts and ".." not in parts and (bool(access.code) or user.system_role == SystemRole.ROOT)


@proxy_router.api_route("/dsh", methods=["GET", "HEAD"])
async def dsh_root_redirect(settings: CurrentSettings) -> RedirectResponse:
    _require_enabled(settings)
    return RedirectResponse(url="/dsh/", status_code=status.HTTP_302_FOUND)


@proxy_router.api_route(
    "/dsh/{path:path}",
    methods=["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
)
async def dsh_http_proxy(
    path: str,
    request: Request,
    user: CurrentUser,
    db: DbSession,
    settings: CurrentSettings,
) -> Response:
    _require_enabled(settings)
    allowed_envs = resolve_access(user, db, settings)
    if not _proxy_allowed(path, user, allowed_envs):
        logger.warning("[authz-deny] layer=http user=%.8s role=%s action=proxy target=- reason=workspace-or-route", user.id, user.system_role.value)
        raise HTTPException(status_code=403, detail="当前账号无权访问该助手资源")
    upstream_url = _upstream_http_url(settings, path, request.url.query)
    headers = _build_bridge_headers(list(request.headers.items()), user, allowed_envs, settings)
    # Release the DB connection back to the pool before awaiting long-lived
    # queued/streaming DSH RPC calls (e.g. POST /dsh/api/session/prompt).
    db.close()
    body = await request.body()

    client = httpx.AsyncClient(
        timeout=httpx.Timeout(connect=10.0, read=None, write=60.0, pool=10.0),
        follow_redirects=False,
        trust_env=False,
    )
    try:
        req = client.build_request(request.method, upstream_url, headers=headers, content=body)
        upstream_resp = await client.send(req, stream=True)
    except httpx.HTTPError as exc:
        await client.aclose()
        logger.warning("DSH upstream HTTP error: %s", exc)
        raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="DSH 服务暂不可用") from exc

    resp_headers: dict[str, str] = {}
    for key, value in upstream_resp.headers.items():
        if key.lower() in HOP_BY_HOP_HEADERS:
            continue
        if key.lower() == "set-cookie":
            continue
        resp_headers[key] = value

    content_type = upstream_resp.headers.get("content-type", "")
    if "text/event-stream" in content_type.lower():
        resp_headers.setdefault("Cache-Control", "no-cache")
        resp_headers.setdefault("X-Accel-Buffering", "no")

    async def stream_body():
        try:
            async for chunk in upstream_resp.aiter_bytes():
                yield chunk
        finally:
            await upstream_resp.aclose()
            await client.aclose()

    return StreamingResponse(
        stream_body(),
        status_code=upstream_resp.status_code,
        headers=resp_headers,
    )


@proxy_router.websocket("/dsh/{path:path}")
async def dsh_ws_proxy(websocket: WebSocket, path: str) -> None:
    settings = get_settings()
    if not settings.dsh_enabled:
        await websocket.close(code=1008, reason="DSH disabled")
        return

    cookie = websocket.cookies.get(SESSION_COOKIE_NAME)
    with SessionLocal() as db:
        user = _user_from_cookie(cookie, db)
        if user is None:
            await websocket.close(code=1008, reason="Unauthorized")
            return
        allowed_envs = resolve_access(user, db, settings)

    if not _proxy_allowed(path, user, allowed_envs):
        await websocket.close(code=1008, reason="Access denied")
        return
    query = websocket.url.query
    upstream_url = _upstream_ws_url(settings, path, query)
    headers = _build_bridge_headers(
        list(websocket.headers.items()),
        user,
        allowed_envs,
        settings,
        is_websocket=True,
    )
    requested_protocols = [
        p.strip()
        for p in websocket.headers.get("sec-websocket-protocol", "").split(",")
        if p.strip()
    ]

    try:
        upstream_ws = await websockets.connect(
            upstream_url,
            additional_headers=headers,
            subprotocols=requested_protocols or None,
            proxy=None,
            max_size=None,
            ping_interval=20,
            ping_timeout=20,
        )
    except Exception as exc:
        logger.warning("DSH upstream WebSocket connection failed: %s", exc)
        await websocket.close(code=1011, reason="Upstream unavailable")
        return

    await websocket.accept(subprotocol=upstream_ws.subprotocol)

    def authorized() -> bool:
        with SessionLocal() as db:
            current = _user_from_cookie(cookie, db)
            return bool(current and current.id == user.id and current.system_role == user.system_role
                        and resolve_access(current, db, settings) == allowed_envs)

    async def watch_access() -> None:
        # A hidden tab may not poll status. Revoke idle sockets too.
        while True:
            await asyncio.sleep(3)
            if not await asyncio.to_thread(authorized):
                return

    async def client_to_upstream() -> None:
        try:
            while True:
                msg = await websocket.receive()
                if msg["type"] == "websocket.disconnect":
                    break
                if not await asyncio.to_thread(authorized):
                    break
                if msg.get("text") is not None:
                    await upstream_ws.send(msg["text"])
                elif msg.get("bytes") is not None:
                    await upstream_ws.send(msg["bytes"])
        except WebSocketDisconnect:
            pass

    async def upstream_to_client() -> None:
        try:
            async for data in upstream_ws:
                if isinstance(data, str):
                    await websocket.send_text(data)
                else:
                    await websocket.send_bytes(data)
        except websockets.ConnectionClosed:
            pass

    tasks = [
        asyncio.create_task(client_to_upstream()),
        asyncio.create_task(upstream_to_client()),
        asyncio.create_task(watch_access()),
    ]
    try:
        done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, *done, return_exceptions=True)
    finally:
        await upstream_ws.close()
        try:
            await websocket.close()
        except Exception:
            pass
