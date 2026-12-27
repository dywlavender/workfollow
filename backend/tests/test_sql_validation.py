from datetime import UTC, datetime, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.core.config import Settings, get_settings
from app.main import app
from app.models.auth import SystemRole, User
from app.models.notification import ExternalNotificationDelivery, Notification
from app.models.sql_validation import SqlValidationRun, SqlValidationSchedule, sql_now
from app.models.team import TeamMember, TeamMemberRole
from app.models.team_note import TeamNote, TeamNoteCategory
from app.services.sql_validation_service import Scanner, ScannerError, SqlValidationWorker
from conftest import TestingSession


@pytest.fixture
def scanner(monkeypatch):
    settings = Settings(
        _env_file=None, sql_validator_url="http://validator.example.test",
        server_url="https://workfollow.example.test",
        notification_http_url="https://notifications.example.test/send",
    )
    monkeypatch.setitem(app.dependency_overrides, get_settings, lambda: settings)
    tasks: dict[int, dict] = {}
    summaries: dict[int, dict] = {}
    launches: list[dict] = []
    cancellations: list[int] = []
    result_queries: list[dict] = []
    lose_next_response: list[bool] = []
    missing_task_ids: set[int] = set()

    def request(self, method, path, *, expect_json=True, **kwargs):
        if path == "/api/git-configs":
            return [{"id": 7, "name": "Mapper 试验库", "branch": "main", "password": "synthetic-placeholder"}]
        if path == "/api/tasks" and method == "POST":
            payload = kwargs["json"]
            launches.append(payload)
            task_id = len(tasks) + 1
            tasks[task_id] = {
                "id": task_id, "name": payload["name"], "status": "DONE",
                "totalCount": 2, "passCount": 1, "failCount": 1, "skipCount": 0, "errorCount": 0,
            }
            if lose_next_response:
                lose_next_response.pop()
                raise ScannerError()
            return {**tasks[task_id], "status": "PENDING"}
        if path == "/api/tasks":
            return list(tasks.values())
        task_id = int(path.split("/")[3])
        if task_id in missing_task_ids:
            raise ScannerError(400, detail=f"任务不存在：{task_id}")
        if path.endswith("/cancel") and method == "POST":
            assert expect_json is False
            cancellations.append(task_id)
            tasks[task_id]["status"] = "CANCELLED"
            return None
        if path.endswith("/summary"):
            return summaries.get(task_id, {"total": 0, "pass": 0, "fail": 0, "skip": 0, "error": 0})
        if path.endswith("/results"):
            params = dict(kwargs.get("params") or {})
            result_queries.append(params)
            return {"totalElements": 1, "content": [{
                "id": 1, "taskId": task_id,
                "mapperFile": "CustomerMapper.xml",
                "mapperPath": "example/CustomerMapper.xml",
                "datasourceName": "ORACLE_SIT",
                "schemaName": "APP_CORE",
                "namespace": "com.example.CustomerMapper",
                "statementId": "findCustomer",
                "sqlType": "SELECT",
                "status": "FAIL",
                "errorMsg": "测试字段无法解析",
                "renderedSql": "select customer_name from demo_customers where id = ?",
                "filledSql": "select customer_name from demo_customers where id = 1",
                "rawXml": "<select id=\"findCustomer\">select customer_name from demo_customers</select>",
                "aiDiagnosis": "建议检查 demo_customers 表字段名",
                "executeMs": 18,
            }]}
        return tasks[task_id]

    monkeypatch.setattr(Scanner, "_request", request)
    return {
        "worker": SqlValidationWorker(settings, TestingSession),
        "tasks": tasks,
        "summaries": summaries,
        "launches": launches,
        "cancellations": cancellations,
        "result_queries": result_queries,
        "lose_next_response": lose_next_response,
        "missing_task_ids": missing_task_ids,
    }


def register(client, username):
    response = client.post("/api/auth/register", json={
        "username": username, "nickname": username, "password": "synthetic-sql-validation-password",
    })
    assert response.status_code == 201, response.text
    return response.json()["user"]["id"]


def bind_project(client, db, user_id):
    team = client.post("/api/teams", json={"name": "SQL 测试团队"})
    assert team.status_code == 201, team.text
    team_id = team.json()["id"]
    assert client.get("/api/sql-validation/repositories").status_code == 403
    db.get(User, user_id).system_role = SystemRole.ROOT
    db.commit()
    sources = client.get("/api/sql-validation/repositories").json()
    assert sources == [{"id": 7, "name": "Mapper 试验库", "branch": "main"}]
    response = client.post(f"/api/sql-validation/teams/{team_id}/projects", json={"gitConfigId": 7})
    assert response.status_code == 201, response.text
    return team_id, response.json()["id"]


def test_manual_scan_recovers_accepted_task_filters_results_and_protects_access(client, db, user_id, scanner):
    worker = scanner["worker"]
    launches = scanner["launches"]
    lose_next_response = scanner["lose_next_response"]
    result_queries = scanner["result_queries"]

    team_id, project_id = bind_project(client, db, user_id)
    prefix = f"/api/sql-validation/teams/{team_id}"
    assert client.post(f"{prefix}/runs", json={"projectId": project_id, "branch": "../private"}).status_code == 422
    run = client.post(f"{prefix}/runs", json={"projectId": project_id, "branch": "release/SITA"})
    assert run.status_code == 201, run.text
    run_id = run.json()["id"]
    url = f"/api/sql-validation/runs/{run_id}"
    lose_next_response.append(True)
    now = sql_now() + timedelta(seconds=1)
    worker.tick(now)
    assert client.get(url).json()["status"] == "STARTING"
    worker.tick(now + timedelta(seconds=6))
    recorded = client.get(url).json()
    assert recorded["status"] == "DONE" and recorded["counts"]["fail"] == 1
    assert len(launches) == 1
    assert launches[0]["gitConfigId"] == 7 and launches[0]["gitBranch"] == "release/SITA"
    assert recorded["reportPath"] is None

    result = client.get(f"{url}/results?status=FAIL&keyword=Customer&sqlType=SELECT").json()
    assert result["total"] == 1
    item = result["items"][0]
    assert item["statementId"] == "findCustomer"
    assert item["datasourceName"] == "ORACLE_SIT"
    assert item["schemaName"] == "APP_CORE"
    assert item["aiDiagnosis"] == "建议检查 demo_customers 表字段名"
    assert result_queries[-1] == {"page": 0, "size": 30, "status": "FAIL", "keyword": "Customer", "sqlType": "SELECT"}

    with TestClient(app) as outsider:
        register(outsider, "sql-outsider")
        assert outsider.get(f"{url}/results?status=FAIL").status_code == 404


def test_live_progress_cancel_and_http_400_missing_task(client, db, user_id, scanner):
    worker = scanner["worker"]
    tasks = scanner["tasks"]
    summaries = scanner["summaries"]
    cancellations = scanner["cancellations"]
    missing_task_ids = scanner["missing_task_ids"]

    team_id, project_id = bind_project(client, db, user_id)
    prefix = f"/api/sql-validation/teams/{team_id}"

    # 1) Active RUNNING task reflects live progress counts from /summary, then can be cancelled.
    run1 = client.post(f"{prefix}/runs", json={"projectId": project_id, "branch": "main"}).json()
    now = sql_now() + timedelta(seconds=1)
    worker.tick(now)
    task_id = db.get(SqlValidationRun, run1["id"]).scanner_task_id
    tasks[task_id].update(status="RUNNING", totalCount=0, passCount=0, failCount=0, skipCount=0, errorCount=0)
    summaries[task_id] = {"total": 12, "pass": 10, "fail": 2, "skip": 0, "error": 0}
    worker.tick(now + timedelta(seconds=5))
    mid = client.get(f"/api/sql-validation/runs/{run1['id']}").json()
    assert mid["status"] == "RUNNING"
    assert mid["counts"] == {"total": 12, "pass": 10, "fail": 2, "skip": 0, "error": 0}

    cancelled = client.post(f"/api/sql-validation/runs/{run1['id']}/cancel")
    assert cancelled.status_code == 200, cancelled.text
    assert cancelled.json()["status"] == "CANCELLED"
    assert cancellations == [task_id]
    assert client.post(f"/api/sql-validation/runs/{run1['id']}/cancel").status_code == 409

    # 2) Missing task in Java returns HTTP 400 ("任务不存在：...") and fails fast instead of retrying for 3 hours.
    run2 = client.post(f"{prefix}/runs", json={"projectId": project_id, "branch": "main"}).json()
    worker.tick(now + timedelta(seconds=10))
    task_id_2 = db.get(SqlValidationRun, run2["id"]).scanner_task_id
    missing_task_ids.add(task_id_2)
    worker.tick(now + timedelta(seconds=15))
    failed = client.get(f"/api/sql-validation/runs/{run2['id']}").json()
    assert failed["status"] == "FAILED"
    assert "找不到对应扫描任务" in (failed["errorMessage"] or "")


def test_daily_plan_archives_with_failure_preview_notifies_and_supports_cleanup(client, db, user_id, scanner):
    worker = scanner["worker"]
    launches = scanner["launches"]
    team_id, project_id = bind_project(client, db, user_id)

    with TestClient(app) as member_client:
        member_id = register(member_client, "sql-recipient")
        db.add(TeamMember(team_id=team_id, user_id=member_id, role=TeamMemberRole.MEMBER))
        db.commit()
        with TestClient(app) as outsider:
            outsider_id = register(outsider, "sql-external")

        url = f"/api/sql-validation/teams/{team_id}/schedules"
        request = {"projectId": project_id, "branch": "main", "dailyTime": "08:30", "recipientIds": [member_id]}
        assert member_client.post(url, json=request).status_code == 403
        assert client.post(url, json={**request, "recipientIds": [outsider_id]}).status_code == 422
        response = client.post(url, json=request)
        assert response.status_code == 201, response.text
        schedule_id = response.json()["id"]
        assert response.json()["recipientNames"] == ["sql-recipient"]

        # Regular team members can view schedule recipient names too.
        member_schedules = member_client.get(url).json()
        assert member_schedules[0]["recipientNames"] == ["sql-recipient"]

        now = sql_now() + timedelta(seconds=1)
        db.get(SqlValidationSchedule, schedule_id).next_run_at = now - timedelta(minutes=1)
        db.commit()

        worker.tick(now)
        worker.tick(now)
        worker.tick(now + timedelta(seconds=4))
        worker.tick(now + timedelta(seconds=8))
        assert len(launches) == 1
        rows = client.get(f"/api/sql-validation/teams/{team_id}/runs").json()
        assert rows["total"] == 1
        run = rows["items"][0]
        assert run["scheduled"] and run["status"] == "DONE" and run["externalQueued"] == 1

        category = db.scalars(select(TeamNoteCategory).where(TeamNoteCategory.name == "SQL 校验日报")).one()
        note = db.scalars(select(TeamNote).where(TeamNote.category_id == category.id)).one()
        assert note.team_id == team_id
        assert "失败 1" in note.plain_text
        assert "example/CustomerMapper.xml" in note.plain_text
        assert "findCustomer" in note.plain_text
        assert note.id in run["reportPath"]
        link_para = note.content_json["content"][-1]
        assert link_para["content"][0]["marks"][0]["attrs"]["href"] == f"/sql-validation?teamId={team_id}&run={run['id']}"

        delivery = db.scalars(select(ExternalNotificationDelivery)).one()
        assert delivery.user_id == member_id and delivery.username == "sql-recipient"
        assert delivery.data_json["url"] == f"https://workfollow.example.test/sql-validation?teamId={team_id}&run={run['id']}"
        assert db.scalars(select(Notification).where(Notification.data_json["runId"].as_string() == run["id"])).one().user_id == member_id
        assert datetime.fromisoformat(client.get(url).json()[0]["nextRunAt"]) > now.replace(tzinfo=UTC)

        # Schedule deletion & project unbind permissions.
        assert member_client.delete(f"/api/sql-validation/schedules/{schedule_id}").status_code == 403
        assert client.delete(f"/api/sql-validation/schedules/{schedule_id}").status_code == 204
        assert client.get(url).json() == []
        # The in-memory test database does not apply the production FK action.
        db.get(SqlValidationRun, run["id"]).schedule_id = None
        db.commit()
        archived = client.get(f"/api/sql-validation/runs/{run['id']}").json()
        assert archived["scheduled"] and archived["reportPath"] == run["reportPath"]

        assert member_client.delete(f"/api/sql-validation/teams/{team_id}/projects/{project_id}").status_code == 403
        assert client.delete(f"/api/sql-validation/teams/{team_id}/projects/{project_id}").status_code == 204
        assert client.get(f"/api/sql-validation/teams/{team_id}/workspace").json()["projects"] == []
