from urllib.parse import parse_qs, urlsplit

import pytest
from sqlalchemy import select

from app.core.config import Settings, get_settings
from app.main import app
from app.models.audit import AuditLog
from app.models.auth import SystemRole, User, UserStatus
from app.models.dsh_grant import DshTeamEnvironmentGrant
from app.models.notification import ExternalNotificationDelivery, Notification, NotificationType
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNote, TeamNoteCategory, TeamNoteVersion
from app.services import external_notification_service, notification_dispatcher


REPORT = "/api/dsh/reports/publish"
TOKEN = "synthetic-review-token"
HEADERS = {"X-WF-Internal-Token": TOKEN}
PAYLOAD = {
    "env_code": "SITA", "branch": "SITA", "base_commit": "initial", "head_commit": "updated",
    "title": "SITA 夜间评审", "summary": "新增 1 个提交，未发现问题。",
    "markdown": "## 变更概览\n\n- 已检查示例变更。\n\n![忽略外部图片](https://example.test/fixture.png)",
    "tags": ["代码评审", "SITA"], "idempotency_key": "synthetic-review-1",
}


@pytest.fixture
def dsh_settings(monkeypatch):
    settings = Settings(
        _env_file=None, dsh_web_url="http://localhost:3089", dsh_internal_token=TOKEN,
        server_url="https://workfollow.example.test", notification_http_url="https://receiver.example.test/notify",
    )
    monkeypatch.setitem(app.dependency_overrides, get_settings, lambda: settings)
    return settings


@pytest.fixture
def review_teams(db, user_id):
    root = User(id="root", username="review-admin", nickname="发布管理员", password_hash="unused", system_role=SystemRole.ROOT)
    bob = User(id="bob", username="review-bob", nickname="Bob", password_hash="unused")
    disabled = User(id="disabled", username="review-disabled", nickname="停用成员", password_hash="unused", status=UserStatus.DISABLED)
    removed = User(id="removed", username="review-removed", nickname="退出成员", password_hash="unused")
    db.add_all([root, bob, disabled, removed])
    db.flush()
    db.add_all([
        Team(id="a", owner_id=root.id, name="团队 A"),
        Team(id="b", owner_id=bob.id, name="团队 B"),
        Team(id="c", owner_id=bob.id, name="团队 C"),
        Team(id="deleted", owner_id=root.id, name="已删除", status=TeamStatus.DELETED),
    ])
    db.flush()
    db.add_all([
        TeamMember(team_id="a", user_id=root.id, role=TeamMemberRole.OWNER),
        TeamMember(team_id="a", user_id=user_id, role=TeamMemberRole.MEMBER),
        TeamMember(team_id="a", user_id=disabled.id, role=TeamMemberRole.MEMBER),
        TeamMember(team_id="a", user_id=removed.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.REMOVED),
        TeamMember(team_id="b", user_id=bob.id, role=TeamMemberRole.OWNER),
        TeamMember(team_id="b", user_id=user_id, role=TeamMemberRole.MEMBER),
        TeamMember(team_id="c", user_id=bob.id, role=TeamMemberRole.OWNER),
        DshTeamEnvironmentGrant(team_id="a", env_code="SITA"),
        DshTeamEnvironmentGrant(team_id="b", env_code="SITA"),
        DshTeamEnvironmentGrant(team_id="b", env_code="SITB"),
        DshTeamEnvironmentGrant(team_id="deleted", env_code="SITA"),
    ])
    db.commit()


def test_report_requires_enabled_dsh_and_internal_token(unauthed_client, dsh_settings):
    dsh_settings.dsh_web_url = ""
    assert unauthed_client.post(REPORT, json=PAYLOAD, headers=HEADERS).status_code == 404
    dsh_settings.dsh_web_url = "http://localhost:3089"
    assert unauthed_client.post(REPORT, json=PAYLOAD).status_code == 401
    assert unauthed_client.post(REPORT, json=PAYLOAD, headers={"X-WF-Internal-Token": "wrong"}).status_code == 401
    assert unauthed_client.post(REPORT, json={**PAYLOAD, "extra": 1}, headers=HEADERS).status_code == 422


def test_report_publishes_once_per_granted_team_and_notifies_active_members(client, db, dsh_settings, review_teams):
    created = client.post(REPORT, json=PAYLOAD, headers=HEADERS)
    assert created.status_code == 200, created.text
    published = created.json()["published"]
    assert [(item["team_id"], item["in_app_count"], item["external_count"]) for item in published] == [
        ("a", 2, 2), ("b", 2, 2),
    ]
    assert all(item["notified"] for item in published)
    retried = client.post(REPORT, json=PAYLOAD, headers=HEADERS)
    assert [(r["note_id"], r["deduplicated"], r["external_count"]) for r in retried.json()["published"]] == [
        (item["note_id"], True, 0) for item in published
    ]
    for item in published:
        link = urlsplit(item["knowledge_url"])
        assert (link.netloc, link.path) == ("workfollow.example.test", "/notes")
        query = parse_qs(link.query)
        assert query == {"view": ["knowledge"], "knowledge": [item["note_id"]], "teamId": [item["team_id"]]}
        assert client.get(f"/api/team/knowledge/{item['note_id']}", params={"teamId": item["team_id"]}).status_code == 200
    assert client.get(f"/api/team/knowledge/{published[0]['note_id']}", params={"teamId": "b"}).status_code == 404
    assert client.get(f"/api/team/knowledge/{published[0]['note_id']}", params={"teamId": "c"}).status_code == 404
    notes = db.scalars(select(TeamNote).order_by(TeamNote.team_id)).all()
    assert [(note.team_id, note.created_by_id, note.title) for note in notes] == [
        ("a", "root", PAYLOAD["title"]), ("b", "root", PAYLOAD["title"]),
    ]
    assert [node["type"] for node in notes[0].content_json["content"]] == ["heading", "bulletList", "paragraph"]
    assert len(db.scalars(select(TeamNoteVersion)).all()) == 2
    assert db.scalars(select(TeamNoteCategory.name)).all() == ["每日代码评审"] * 2
    rows = db.scalars(select(ExternalNotificationDelivery)).all()
    assert {(row.data_json["teamId"], row.username) for row in rows} == {
        ("a", "tester"), ("a", "review-admin"), ("b", "tester"), ("b", "review-bob"),
    }
    for row in rows:
        assert row.notification_type == NotificationType.CODE_REVIEW_REPORT
        assert row.message.startswith(f"【代码评审｜{row.data_json['teamName']}｜SITA】")
        url = row.data_json["url"]
        query = parse_qs(urlsplit(external_notification_service._external_url(
            dsh_settings.notification_http_url, row.username, row.message, url,
        )).query)
        assert query == {"userIds": [row.username], "msg": [row.message], "url": [url]}
        assert PAYLOAD["summary"].rstrip("。") in row.message and url in row.message
    assert len(db.scalars(select(Notification).where(Notification.type == NotificationType.CODE_REVIEW_REPORT)).all()) == 4


def test_branch_reports_share_a_workspace_and_have_separate_notifications(unauthed_client, db, dsh_settings, review_teams):
    dsh_settings.dsh_environments = ["MASTER"]
    for branch in ("SITA", "UAT"):
        report = {**PAYLOAD, "env_code": "MASTER", "branch": branch, "team_ids": ["a"],
                  "idempotency_key": f"fixture-master-{branch}"}
        created = unauthed_client.post(REPORT, json=report, headers=HEADERS)
        assert created.status_code == 200, created.text
        repeated = unauthed_client.post(REPORT, json=report, headers=HEADERS)
        assert repeated.json()["published"][0]["deduplicated"] is True
    assert len(db.scalars(select(TeamNote)).all()) == 2
    messages = [row.message for row in db.scalars(select(ExternalNotificationDelivery))]
    for branch in ("SITA", "UAT"):
        assert sum(message.startswith(f"【代码评审｜团队 A｜MASTER/{branch}】") for message in messages) == 2


def test_normal_patrol_is_archived_without_any_notifications(unauthed_client, db, dsh_settings, review_teams):
    report = {**PAYLOAD, "notify_members": False, "category_name": "每日质量巡检"}
    response = unauthed_client.post(REPORT, json=report, headers=HEADERS)
    assert response.status_code == 200, response.text
    published = response.json()["published"]
    assert [(row["team_id"], row["in_app_count"], row["external_count"], row["notified"]) for row in published] == [
        ("a", 0, 0, False), ("b", 0, 0, False),
    ]
    assert db.scalars(select(TeamNoteCategory.name)).all() == ["每日质量巡检"] * 2
    assert len(db.scalars(select(TeamNote)).all()) == 2
    logs = db.scalars(select(AuditLog).where(AuditLog.action == "DSH_CODE_REVIEW_PUBLISHED")).all()
    assert len(logs) == 2 and all(row.metadata_json["notify_members"] is False for row in logs)

    retried = unauthed_client.post(REPORT, json={**report, "notify_members": True}, headers=HEADERS)
    assert [(row["note_id"], row["deduplicated"], row["notified"]) for row in retried.json()["published"]] == [
        (row["note_id"], True, False) for row in published
    ]
    assert db.scalars(select(Notification).where(Notification.type == NotificationType.CODE_REVIEW_REPORT)).all() == []
    assert db.scalars(select(ExternalNotificationDelivery)).all() == []


def test_explicit_teams_use_active_owner_and_survive_retry_without_external_channel(
    unauthed_client, db, dsh_settings, review_teams
):
    dsh_settings.notification_http_url = ""
    db.get(User, "root").status = UserStatus.DISABLED
    db.commit()
    explicit = {**PAYLOAD, "team_ids": ["c", "deleted", "unknown", "c"]}
    created = unauthed_client.post(REPORT, json=explicit, headers=HEADERS)
    assert created.status_code == 200, created.text
    [report] = created.json()["published"]
    assert (report["team_id"], report["in_app_count"], report["external_count"]) == ("c", 1, 0)
    [note] = db.scalars(select(TeamNote)).all()
    assert note.created_by_id == "bob"
    [retried] = unauthed_client.post(REPORT, json=explicit, headers=HEADERS).json()["published"]
    assert retried["deduplicated"] and retried["note_id"] == report["note_id"]
    assert unauthed_client.post(REPORT, json={**PAYLOAD, "team_ids": ["deleted"]}, headers=HEADERS).status_code == 422
    skipped = unauthed_client.post(REPORT, json={**PAYLOAD, "env_code": "UAT"}, headers=HEADERS).json()
    assert skipped["published"] == [] and skipped["skipped_reason"] == "no_target_teams"


def test_report_rolls_back_note_and_queues_together(unauthed_client, db, dsh_settings, review_teams, monkeypatch):
    original = notification_dispatcher.dispatch_event

    def fail_second_team(session, **kwargs):
        if kwargs["data_json"]["teamId"] == "b":
            from fastapi import HTTPException

            raise HTTPException(status_code=503, detail="synthetic queue failure")
        return original(session, **kwargs)

    monkeypatch.setattr(notification_dispatcher, "dispatch_event", fail_second_team)
    assert unauthed_client.post(REPORT, json=PAYLOAD, headers=HEADERS).status_code == 503
    assert db.scalars(select(TeamNote)).all() == []
    assert db.scalars(select(TeamNoteCategory)).all() == []
    assert db.scalars(select(ExternalNotificationDelivery)).all() == []
    monkeypatch.setattr(notification_dispatcher, "dispatch_event", original)
    assert len(unauthed_client.post(REPORT, json=PAYLOAD, headers=HEADERS).json()["published"]) == 2


CHAT_REPORT = "/api/dsh/reports/send"


def chat_report(sender_id, *names):
    return {
        "sender_id": sender_id, "team_names": list(names), "title": "周报",
        "summary": "本周交付两项功能", "markdown": "## 本周进展\n\n仅正文可见",
        "idempotency_key": f"chat:{sender_id}:example-session:example-message",
    }


def test_member_sends_to_named_teams_with_real_authorship_and_per_team_delivery(
    unauthed_client, db, dsh_settings, review_teams, user_id, monkeypatch,
):
    from contextlib import nullcontext
    from types import SimpleNamespace

    request = chat_report(user_id, " 团队 B ", "团队 A", "团队 A")
    assert unauthed_client.post(CHAT_REPORT, json=request).status_code == 401
    created = unauthed_client.post(CHAT_REPORT, json=request, headers=HEADERS)
    assert created.status_code == 200, created.text
    assert [(row["team_name"], row["external_count"], row["in_app_count"])
            for row in created.json()["published"]] == [("团队 A", 2, 2), ("团队 B", 2, 2)]
    duplicate = unauthed_client.post(CHAT_REPORT, json=request, headers=HEADERS)
    assert all(row["deduplicated"] and row["external_count"] == 0 for row in duplicate.json()["published"])
    notes = db.scalars(select(TeamNote)).all()
    assert len(notes) == 2
    assert all(note.created_by_id == user_id and note.source_type.value == "ASSISTANT_REPORT" for note in notes)
    assert db.scalars(select(Notification).where(Notification.type == NotificationType.TEAM_REPORT)).all()
    received = []

    def receiver(req, timeout):
        query = parse_qs(urlsplit(req.full_url).query)
        assert req.get_method() == "GET" and set(query) == {"userIds", "msg", "url"}
        link = query["url"][0]
        assert request["summary"] in query["msg"][0] and link in query["msg"][0]
        assert "仅正文可见" not in query["msg"][0]
        received.append((parse_qs(urlsplit(link).query)["teamId"][0], query["userIds"][0]))
        return nullcontext(SimpleNamespace(status=204))

    monkeypatch.setattr(external_notification_service, "urlopen", receiver)
    assert external_notification_service.dispatch_pending(db, settings=dsh_settings) == 4
    assert sorted(received) == [("a", "review-admin"), ("a", "tester"), ("b", "review-bob"), ("b", "tester")]


def test_chat_targets_are_checked_before_writing_anything(unauthed_client, db, dsh_settings, review_teams, user_id):
    for sender, names, status in [
        (user_id, ["团队 A", "团队 C"], 422),
        (user_id, ["团队"], 422),
        ("disabled", ["团队 A"], 403),
        ("root", ["已删除"], 422),
        ("root", [], 422),
    ]:
        response = unauthed_client.post(CHAT_REPORT, json=chat_report(sender, *names), headers=HEADERS)
        assert response.status_code == status
    db.get(Team, "b").name = "团队 A"
    db.commit()
    response = unauthed_client.post(CHAT_REPORT, json=chat_report(user_id, "团队 A"), headers=HEADERS)
    assert response.status_code == 409
    assert not db.scalars(select(TeamNote)).all()
    assert not db.scalars(select(ExternalNotificationDelivery)).all()
    assert not db.scalars(select(Notification)).all()


def test_root_can_send_outside_own_teams_without_environment_grant(unauthed_client, db, dsh_settings, review_teams):
    response = unauthed_client.post(CHAT_REPORT, json=chat_report("root", "团队 C"), headers=HEADERS)
    assert response.status_code == 200
    [published] = response.json()["published"]
    assert published["team_name"] == "团队 C" and published["external_count"] == 1
    assert db.scalar(select(ExternalNotificationDelivery.username)) == "review-bob"


def test_private_usage_report(unauthed_client, db, review_teams, dsh_settings):
    from app.models.note import Note, Folder

    directory = "/api/dsh/reports/user-directory"
    publish = "/api/dsh/reports/admin-audit"
    data = {"user_ids": ["bob"]}
    report = dict(title="审计日报", summary="内部摘要", markdown="## 仅管理员可读", has_findings=True,
                  idempotency_key="daily:2026-12-15")
    for url, payload in [(directory, data), (publish, report)]:
        assert unauthed_client.post(url, json=payload).status_code == 401
    assert unauthed_client.post(directory, json=data, headers=HEADERS).json()["users"]["bob"]["teams"] == ["团队 B", "团队 C"]
    assert unauthed_client.post(publish, json=dict(report, target_usernames=["review-bob"]), headers=HEADERS).status_code == 422
    for repeat in [False, True]:
        result = unauthed_client.post(publish, json=dict(report, target_usernames=["review-admin", "review-bob"]), headers=HEADERS)
        assert result.json()["published"][0]["deduplicated"] is repeat
    note = db.scalars(select(Note)).one()
    assert note.owner_id == "root" and note.folder.name == "代码助手使用审计"
    assert db.scalar(select(TeamNote)) is None
    silent = dict(report, has_findings=False, idempotency_key="daily:2026-12-16", target_usernames=["review-admin"])
    assert unauthed_client.post(publish, json=silent, headers=HEADERS).status_code == 200
    assert len(db.scalars(select(Note)).all()) == 2
    assert len(db.scalars(select(Folder)).all()) == 1
    notification = db.scalars(select(Notification)).one()
    assert notification.user_id == "root" and notification.data_json["url"].endswith("view=all&note=" + note.id)
    assert db.scalars(select(ExternalNotificationDelivery)).one().username == "review-admin"


def test_kb_health_is_private_and_not_a_warning(unauthed_client, db, review_teams, dsh_settings):
    from app.models.note import Note

    payload = dict(title="知识底座效果体检", folder_name="知识底座效果评估", summary="周报", markdown="## 知识体检",
                   idempotency_key="kb-eval:2026-12-14:7", has_findings=False, notify_admins=True,
                   target_usernames=["review-admin", "review-bob"])
    for _ in range(2):
        assert unauthed_client.post("/api/dsh/reports/admin-audit", json=payload, headers=HEADERS).status_code == 200
    note = db.scalars(select(Note)).one()
    assert note.owner_id == "root" and note.folder.name == "知识底座效果评估"
    assert db.scalar(select(TeamNote)) is None
    notification = db.scalars(select(Notification)).one()
    assert notification.user_id == "root" and "重点关注" not in notification.body
    assert db.scalars(select(ExternalNotificationDelivery)).one().username == "review-admin"


@pytest.mark.parametrize("route", [CHAT_REPORT, REPORT])
def test_public_report_origin_in_response_retry_and_delivery(
    route, unauthed_client, db, user_id, dsh_settings, review_teams,
):
    dsh_settings.server_url = "http://backend.internal:8123"
    headers = {**HEADERS, "X-WF-Report-Origin": "https://browser.test:8443"}
    body = chat_report(user_id, "团队 A") if route == CHAT_REPORT else PAYLOAD
    created = unauthed_client.post(route, json=body, headers=headers)
    assert created.status_code == 200, created.text
    links = {item["team_id"]: item["knowledge_url"] for item in created.json()["published"]}
    assert links and all(url.startswith("https://browser.test:8443/notes?") for url in links.values())
    for item in created.json()["published"]:
        assert parse_qs(urlsplit(item["knowledge_url"]).query) == {
            "view": ["knowledge"], "knowledge": [item["note_id"]], "teamId": [item["team_id"]],
        }
    retried = unauthed_client.post(route, json=body, headers=headers).json()["published"]
    assert all(item["deduplicated"] and item["knowledge_url"] == links[item["team_id"]] for item in retried)
    rows = db.scalars(select(ExternalNotificationDelivery)).all()
    assert len(rows) == 2 * len(links)
    for row in rows:
        url = links[row.data_json["teamId"]]
        assert row.data_json["url"] == row.data_json["knowledgeUrl"] == url
        assert url in row.message and "backend.internal" not in row.message


def test_report_public_base_override_and_invalid_origin(unauthed_client, db, dsh_settings, review_teams):
    bad = {**HEADERS, "X-WF-Report-Origin": "https://bad.test/dsh/"}
    assert unauthed_client.post(REPORT, json=PAYLOAD, headers=bad).status_code == 422
    assert db.scalar(select(TeamNote)) is None
    dsh_settings.dsh_report_public_url = "https://portal.test/workfollow/"
    headers = {**HEADERS, "X-WF-Report-Origin": "http://bridge.test"}
    results = unauthed_client.post(REPORT, json=PAYLOAD, headers=headers).json()["published"]
    assert all(item["knowledge_url"].startswith("https://portal.test/workfollow/notes?") for item in results)


def test_review_ledger(client, db, review_teams, dsh_settings, user_id):
    finding = dict(title="重试重复扣款", trigger="超时后重试", mechanism="未校验订单号", impact="重复扣款",
                   location="src/A.java#pay:L10", severity="P0")
    def publish(n, findings, **kw):
        body = dict(PAYLOAD, idempotency_key=f"ledger-{n}", findings=findings, notify_members=False, **kw)
        res = client.post(REPORT, headers=HEADERS, json=body)
        assert res.status_code == 200, res.text
    for n in [1, 2, 3, 3]:
        publish(n, [dict(finding, location=f"src/A.java#pay:L{n}")], open_questions=[dict(title="范围", location="R1")])
    path = "/api/reviews"
    runs = client.get(path+"/runs?team_id=a").json()
    assert runs["total"] == 3 and runs["items"][0]["persisted_issue_count"] == 1
    key = runs["items"][0]["id"]
    detail = client.get(path+"/runs/"+key).json()
    assert detail["team_note_id"] and len(detail["history"]) == 3
    assert client.post(path+"/runs/"+key+"/missed", json=finding).is_success
    def defects(team):
        return client.get(path+"/issues?item_kind=FINDING&team_id="+team).json()["items"]
    a, b = defects("a")[0], defects("b")[0]
    assert a["seen_rounds"] == 3
    decision = path+"/issues/"+b["id"]+"/decision"
    for state in ("REJECTED", "FALSE_POSITIVE"):
        assert client.patch(decision, json=dict(status=state)).is_success
        publish(state, [], changed_files=["src/A.java"])
        assert defects("b")[0]["status"] == state
    assert defects("a")[0]["status"] == "AUTO_FIXED"
    stats = client.get(path+"/stats?days=30").json()
    assert stats["all_total"] == 2 and stats["missed"] == 1 and stats["questions"] == 6
    assert stats["effective_rate"] == stats["false_rate"] == .5
    assert client.patch(path+"/issues/"+a["id"]+"/decision", json={"status":"ADOPTED"}).is_success
    db.scalar(select(TeamMember).filter_by(team_id="b", user_id=user_id)).status = TeamMemberStatus.REMOVED
    db.commit()
    assert client.patch(decision, json=dict(status="ADOPTED")).status_code == 403
    assert client.get(path+"/runs/"+b["first_run_id"]).status_code == 403
    assert client.get(path+"/stats").json()["all_total"] == 1
    db.get(User,user_id).system_role = SystemRole.ROOT
    db.commit()
    assert client.get(path+"/runs/"+b["first_run_id"]).is_success


def test_design_review_chat(client, review_teams, dsh_settings, user_id):
    data = dict(sender_id=user_id, team_name="团队 A", review_type="DESIGN", doc_slug="loan",
                title="试算设计", summary="补充约束", findings=[], idempotency_key="review-1")
    path = "/api/dsh/reviews/ingest"
    assert client.post(path,json=data).status_code == 401
    res = client.post(path,json=data,headers=HEADERS)
    assert res.is_success and "/reviews?run=" in res.json()["url"]
    assert client.post(path,json=data,headers=HEADERS).json() == res.json()
    assert client.post(path,json=dict(data, team_name="团队 C"),headers=HEADERS).status_code == 403


def test_ledger_legacy_and_polarity(client, review_teams, dsh_settings):
    data = dict(PAYLOAD, team_ids=["a"], notify_members=False, changed_files=["A.py"])
    def publish(**kwargs):
        resp = client.post(REPORT, headers=HEADERS, json={**data, **kwargs})
        assert resp.is_success, resp.text
    publish()
    assert client.get("/api/reviews/stats").json()["runs"] == 0
    first = dict(title="支付错误", location="A.py#save:L1", trigger="status == 1",
                 mechanism="订单未检查重复", impact="重复扣款")
    publish(idempotency_key="round1", findings=[first, first, dict(first, trigger="status == 2"),
            dict(first, impact="丢失扣款"), dict(first, mechanism="订单检查重复")])
    publish(idempotency_key="round2", open_questions=[dict(title="确认范围", location="R1")])
    stats = client.get("/api/reviews/stats").json()
    assert stats["pending"] == 4 and stats["effective_rate"] is None
    publish(idempotency_key="round3", findings=[])
    publish(idempotency_key="round4", findings=[first])
    stats = client.get("/api/reviews/stats").json()
    assert stats["all_total"] == 4 and stats["pending"] == 1
