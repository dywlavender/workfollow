from __future__ import annotations

import asyncio
import json

import httpx

from app.api.routes import dsh_proxy
from app.api.routes.dsh_proxy import DshAccess, _build_bridge_headers, resolve_access
from app.core.config import Settings, get_settings
from app.main import app
from app.models.auth import SystemRole, User, UserStatus
from app.models.dsh_grant import DshTeamEnvironmentGrant
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus


def test_build_bridge_headers_strips_spoofed_and_cookie_headers() -> None:
    user = User(id="user-1", username="alice", nickname="Alice", password_hash="x", system_role=SystemRole.NORMAL, status=UserStatus.ACTIVE)
    settings = Settings(dsh_web_url="http://127.0.0.1:3089", dsh_internal_token="secret-token-12345678")
    incoming = [
        ("Host", "127.0.0.1:5173"),
        ("Origin", "http://127.0.0.1:5173"),
        ("Cookie", "workfollow_session=private-cookie"),
        ("Authorization", "Bearer wf_secret"),
        ("X-WF-User-Role", "ROOT"),
        ("X-WF-Allowed-Envs", "SITA,SITB,SITC,UAT"),
        ("X-WF-Internal-Token", "forged"),
        ("X-WF-Log-Envs", "UAT"), ("X-WF-Database-Envs", "UAT"),
        ("Content-Type", "application/json"),
    ]
    headers = _build_bridge_headers(incoming, user, DshAccess(("SITA",), ("SITA",), ("SITA",)), settings)
    assert "Cookie" not in headers and "cookie" not in headers
    assert "Authorization" not in headers
    assert "Host" not in headers and "Origin" not in headers
    assert headers["Content-Type"] == "application/json"
    assert headers["X-WF-Internal-Token"] == "secret-token-12345678"
    assert headers["X-WF-User-Id"] == "user-1"
    assert headers["X-WF-User-Role"] == "NORMAL"
    assert headers["X-WF-Log-Envs"] == "SITA"
    assert headers["X-WF-Database-Envs"] == "SITA"
    assert headers["X-WF-Allowed-Envs"] == "SITA"


def test_resolve_allowed_envs_respects_team_grants_and_revocation(db) -> None:
    settings = Settings(
        dsh_web_url="http://127.0.0.1:3089",
        dsh_internal_token="secret-token-12345678",
        dsh_environments=["SITA", "SITB", "SITC", "UAT"],
    )
    root = User(id="root-1", username="root_u", nickname="Root", password_hash="x", system_role=SystemRole.ROOT, status=UserStatus.ACTIVE)
    alice = User(id="alice-1", username="alice_u", nickname="Alice", password_hash="x", system_role=SystemRole.NORMAL, status=UserStatus.ACTIVE)
    bob = User(id="bob-1", username="bob_u", nickname="Bob", password_hash="x", system_role=SystemRole.NORMAL, status=UserStatus.ACTIVE)
    team_a = Team(id="team-a", name="Team A", owner_id=root.id, status=TeamStatus.ACTIVE)
    db.add_all([root, alice, bob, team_a])
    db.flush()
    membership = TeamMember(team_id=team_a.id, user_id=alice.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE)
    db.add(membership)
    db.commit()

    assert resolve_access(alice, db, settings) == resolve_access(bob, db, settings) == DshAccess(())
    grant = DshTeamEnvironmentGrant(team_id=team_a.id, env_code="SITA", created_by=root.id, allow_logs=False, allow_database=False)
    db.add(grant)
    db.commit()
    all_codes = tuple(settings.dsh_environments)
    assert resolve_access(root, db, settings) == DshAccess(all_codes, all_codes, all_codes)
    assert resolve_access(alice, db, settings) == DshAccess(("SITA",), ("SITA",), ("SITA",))
    assert resolve_access(bob, db, settings) == DshAccess(())
    membership.status = TeamMemberStatus.REMOVED
    db.commit()
    assert resolve_access(alice, db, settings) == DshAccess(())
    db.delete(grant)
    db.commit()
    assert resolve_access(alice, db, settings) == resolve_access(bob, db, settings) == DshAccess(())


def test_dsh_grants_include_diagnostics_and_clear_with_code(client, db, user_id, monkeypatch):
    mock_bridge(monkeypatch, lambda _: httpx.Response(200, json={}))
    user = db.get(User, user_id)
    team = Team(id="team", name="Demo", owner_id=user.id)
    db.add(team)
    db.commit()
    path = "/api/dsh/grants/team"
    payload = {"environments": ["SITA"], "log_envs": [], "database_envs": ["SITA"]}
    assert client.put(path, json=payload).status_code == 403
    user.system_role = SystemRole.ROOT
    db.commit()
    assert client.put(path, json={**payload, "environments": []}).status_code == 400
    assert client.put(path, json=payload).json()["database_envs"] == ["SITA"]
    assert client.get("/api/dsh/grants").json()["teams"][0]["log_envs"] == ["SITA"]
    assert client.put(path, json={"environments": ["SITA"]}).json()["database_envs"] == ["SITA"]
    saved = db.query(DshTeamEnvironmentGrant).one()
    assert saved.allow_logs and saved.allow_database
    assert client.put(path, json={"environments": []}).json()["database_envs"] == []
    assert not client.get("/api/dsh/grants").json()["has_any_grants"]


def test_dsh_disabled_returns_disabled_status_and_404_proxy(client) -> None:
    resp = client.get("/api/dsh/status")
    assert resp.status_code == 200
    assert resp.json()["enabled"] is False
    assert client.get("/api/dsh/grants").status_code == 404
    assert client.get("/dsh/").status_code == 404


def mock_bridge(monkeypatch, handle):
    settings = get_settings().model_copy(update={
        "dsh_web_url": "http://127.0.0.1:3089",
        "dsh_internal_token": "test-internal-only-token",
        "dsh_environments": ["SITA", "UAT"],
    })
    monkeypatch.setitem(app.dependency_overrides, get_settings, lambda: settings)
    async_client = httpx.AsyncClient
    monkeypatch.setattr(dsh_proxy.httpx, "AsyncClient", lambda **options: async_client(
        transport=httpx.MockTransport(handle), **options,
    ))


def test_dsh_status_and_limits_show_active_and_fifo_names_without_private_fields(client, db, user_id, monkeypatch):
    me = db.get(User, user_id)
    me.system_role = SystemRole.ROOT
    db.add(User(id="other", username="worker", nickname=" ", password_hash="fixture"))
    db.commit()
    mock_bridge(monkeypatch, lambda _: httpx.Response(200, json={
        "limits": {"max_concurrent": 3, "admin_reserved_concurrent": 1},
        "load": {
            "running": 2, "queued": 1,
            "standard_running": 2, "standard_queued": 1, "admin_running": 1, "admin_queued": 0,
            "active_users": [
                {"user_id": user_id, "env_code": "SITA", "kind": "user", "count": 1, "title": "private", "pool": "admin"},
                {"user_id": "other", "env_code": "UAT", "kind": "user", "count": 1},
                {"user_id": "__schedule__", "env_code": "SITA", "kind": "schedule", "count": 1},
            ],
            "queued_users": [{"user_id": "unknown", "kind": "user", "count": 1}],
        },
    }))
    for path in ("/api/dsh/status", "/api/dsh/limits"):
        response = client.get(path)
        assert response.status_code == 200
        assert response.json()["limits"]["admin_reserved_concurrent"] == 1
        load = response.json()["load"]
        assert (load["running"], load["queued"]) == (load["standard_running"], load["standard_queued"]) == (2, 1)
        assert (load["admin_running"], load["admin_queued"]) == (1, 0)
        assert load["active_users"] == [
            {"user_id": user_id, "display_name": "测试用户", "env_code": "SITA", "kind": "user", "pool": "admin", "count": 1, "is_me": True},
            {"user_id": "other", "display_name": "worker", "env_code": "UAT", "kind": "user", "pool": "standard", "count": 1, "is_me": False},
            {"user_id": "__schedule__", "display_name": "系统定时巡检", "env_code": "SITA", "kind": "schedule", "pool": "standard", "count": 1, "is_me": False},
        ]
        assert [item["display_name"] for item in load["queued_users"]] == ["其他用户"]


def test_dsh_limits_put_preserves_omitted_reserved_capacity_and_accepts_zero(client, db, user_id, monkeypatch):
    user = db.get(User, user_id)
    user.system_role = SystemRole.ROOT
    db.commit()
    base = {"max_concurrent": 2, "max_per_user": 1, "max_queue_size": 4, "queue_wait_timeout_seconds": 12}
    state = {**base, "admin_reserved_concurrent": 2}
    calls = []

    def upstream(request):
        sent = json.loads(request.content)
        calls.append(sent)
        state.update(sent)
        return httpx.Response(200, json={"limits": state, "load": {"running": 1, "queued": 2}})

    mock_bridge(monkeypatch, upstream)
    path = "/api/dsh/limits"
    legacy = client.put(path, json=base)
    assert legacy.json()["limits"]["admin_reserved_concurrent"] == 2
    assert "admin_reserved_concurrent" not in calls[0]
    assert legacy.json()["load"]["standard_running"] == 1
    assert legacy.json()["load"]["admin_running"] == 0
    disabled = client.put(path, json={**base, "admin_reserved_concurrent": 0})
    assert disabled.json()["limits"]["admin_reserved_concurrent"] == 0
    for invalid in (-1, 11, 1.5):
        assert client.put(path, json={**base, "admin_reserved_concurrent": invalid}).status_code == 422
    assert len(calls) == 2


def test_dsh_user_file_uses_authenticated_identity_and_forces_download(client, user_id, monkeypatch):
    def upstream(request):
        assert request.headers["x-wf-user-id"] == user_id
        assert request.headers["x-wf-user-role"] == "NORMAL"
        assert request.url.path.endswith("/session-1/报告.html")
        return httpx.Response(200, headers={"Content-Type": "text/html"}, content=b"<p>report</p>")

    mock_bridge(monkeypatch, upstream)
    response = client.get("/api/dsh/user-files/session-1/报告.html", headers={"X-WF-User-Id": "other"})
    assert response.status_code == 200
    assert response.content == b"<p>report</p>"
    assert response.headers["Content-Type"] == "application/octet-stream"
    assert response.headers["Content-Disposition"].startswith("attachment; filename*=UTF-8''")
    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert client.get("/api/dsh/user-files/session-1/bad%5Cname.html").status_code == 400

def test_personal_files_bound_to_authenticated_account(client, user_id, monkeypatch):
    def upstream(request):
        assert request.headers["x-wf-user-id"] == user_id
        assert request.url.path == "/internal/workfollow/files"
        assert json.loads(request.content)["action"] == "download"
        return httpx.Response(200, content=b"# personal")

    mock_bridge(monkeypatch, upstream)
    action = {"action": "download", "path": "notes/report.md"}
    assert client.post("/api/dsh/files", json={**action, "user_id": "other"}).status_code == 422
    result = client.post("/api/dsh/files", json=action)
    assert result.content == b"# personal"
    assert result.headers["content-disposition"].endswith("report.md")
    assert "no-store" in result.headers["cache-control"]


def test_websocket_rechecks_role_before_forwarding(client, db, user_id, monkeypatch):
    settings = get_settings().model_copy(update={"dsh_web_url": "http://127.0.0.1:3089"})
    monkeypatch.setattr(dsh_proxy, "get_settings", lambda: settings)
    monkeypatch.setattr(dsh_proxy, "SessionLocal", lambda: type(db)(bind=db.get_bind()))
    forwarded = []

    class Upstream:
        subprotocol = None

        async def send(self, value):
            forwarded.append(value)

        async def close(self):
            pass

        def __aiter__(self):
            return self

        async def __anext__(self):
            await asyncio.Future()

    async def connect(*args, **kwargs):
        return Upstream()

    monkeypatch.setattr(dsh_proxy.websockets, "connect", connect)
    admin = db.get(User, user_id)
    admin.system_role = SystemRole.ROOT
    db.commit()
    with client.websocket_connect("/dsh/socket") as ws:
        admin.system_role = SystemRole.NORMAL
        db.commit()
        ws.send_text("new request")
        assert ws.receive()["type"] == "websocket.close"
    assert not forwarded

def test_access_check_requires_root_and_reports_live_workspace(client, db, user_id, monkeypatch):
    def inspect(request):
        assert request.url.path == "/internal/workfollow/access-inspect"
        assert request.headers["x-wf-user-id"] == user_id
        assert request.headers["x-wf-user-role"] == "ROOT"
        assert request.url.params["allowed_envs"] == "SITA"
        assert request.url.params["user_id"] == "worker"
        return httpx.Response(200, json={
            "workspaces": [{"env_code": "SITA", "workspace_id": "ws", "path_exists": True, "path": "private"}],
            "tool_count": 21, "can_create_session": True, "reasons": [],
        })

    mock_bridge(monkeypatch, inspect)
    url = "/api/dsh/access-check?q=小明"
    assert client.get(url).status_code == 403
    assert client.get("/dsh/").status_code == 403
    assert client.post("/api/dsh/files", json={"action": "share", "path": "test.md"}).status_code == 403
    admin = db.get(User, user_id)
    admin.system_role = SystemRole.ROOT
    db.add_all([User(id="worker", username="diagnostic-user", nickname="小明", password_hash="fixture"),
                Team(id="active", name="开发", owner_id=user_id)])
    db.flush()
    db.add_all([TeamMember(user_id="worker", team_id="active", role=TeamMemberRole.MEMBER),
                DshTeamEnvironmentGrant(team_id="active", env_code="SITA", created_by=user_id)])
    db.commit()
    assert client.get("/dsh/internal/workfollow/access-inspect").status_code == 403
    row, = client.get(url).json()["users"]
    assert row["username"] == "diagnostic-user" and row["teams"][0]["team_name"] == "开发"
    assert row["allowed_envs"] == row["teams"][0]["environments"] == ["SITA"]
    assert row["bridge"]["can_create_session"] and row["bridge"]["tool_count"] == 21
    assert "path" not in row["bridge"]["workspaces"][0]
    assert client.get("/api/dsh/access-check?q=%25").json()["users"] == []


def test_access_check_offline_does_not_claim_access(client, db, user_id, monkeypatch):
    mock_bridge(monkeypatch, lambda request: httpx.Response(404))
    user = db.get(User, user_id)
    user.system_role = SystemRole.ROOT
    db.commit()
    row, = client.get("/api/dsh/access-check", params={"q": user.username}).json()["users"]
    assert row["bridge"] is None and row["role"] == "ROOT"


def test_dsh_task_control_root_only(client, db, user_id, monkeypatch):
    calls = []

    def handle(request):
        calls.append(request)
        assert request.url.path == "/internal/workfollow/task-control"
        assert request.headers["x-wf-user-role"] == "ROOT"
        return httpx.Response(200, json={"members": True, "tasks": []})

    mock_bridge(monkeypatch, handle)
    path = "/api/dsh/task-control"
    user = db.get(User, user_id)
    user.system_role = SystemRole.NORMAL
    db.commit()
    for action in ("list", "teams", "save", "run"):
        assert client.post(path, json={"action": action}).status_code == 403
    assert not calls
    user.system_role = SystemRole.ROOT
    db.commit()
    assert client.post(path, json={"action": "teams", "enabled": True}).json()["members"]
    assert len(calls) == 1
    assert client.post(path, json={"action": "teams", "enabled": "false"}).status_code == 422
