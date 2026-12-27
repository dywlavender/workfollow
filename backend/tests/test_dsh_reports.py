from datetime import timedelta
from urllib.parse import parse_qs, urlsplit

import pytest
from sqlalchemy import select

from app.core.config import Settings, get_settings
from app.main import app
from app.models.audit import AuditLog
from app.models.auth import SystemRole, User, UserStatus
from app.models.dsh_grant import DshTeamEnvironmentGrant
from app.models.notification import ExternalNotificationDelivery, Notification, NotificationType
from app.models.review_ledger import ReviewRun
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNote, TeamNoteCategory, TeamNoteVersion
from app.models.todo import local_now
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


def test_review_ledger_story_splitting_lifecycle_and_search(client, db, review_teams, dsh_settings, user_id):
    dsh_settings.dsh_environments = ["MASTER"]
    # 1. Pre-merge chat review on dev branch DEV-1024 creates topic DEV-1024 (round #1 on DEV-1024).
    pay_bug = dict(
        title="支付未幂等", location="src/Pay.java#pay:L12", severity="P0", category="可靠性",
        trigger="超时重试", mechanism="缺少幂等键校验", impact="重复扣款",
        author_name="Alice", author_email="alice@example.test", source_branch="DEV-1024",
    )
    rate_bug = dict(
        title="费率精度截断", location="src/Rate.java#calc:L8", severity="P1", category="正确性",
        trigger="小数位数超过4位", mechanism="直接截断未四舍五入", impact="金额误差",
        author_name="Bob", author_email="bob@example.test", source_branch="DEV-1030",
    )
    chat_res = client.post("/api/dsh/reviews/ingest", headers=HEADERS, json=dict(
        sender_id=user_id, team_name="团队 A", review_type="CODE",
        env_code="MASTER", branch="DEV-1024", authors=["Alice"],
        title="DEV-1024 提测前预审", summary="发现 1 个 P0",
        changed_files=["src/Pay.java"], findings=[pay_bug], idempotency_key="chat-dev-1024-1",
    ))
    assert chat_res.status_code == 200, chat_res.text

    # 2. Single SITA patrol report splits into DEV-1024 (fixed -> AUTO_FIXED!) and DEV-1030 (new topic) while creating 1 TeamNote.
    sita_payload = dict(
        PAYLOAD, env_code="MASTER", branch="SITA", team_ids=["a"], notify_members=False,
        idempotency_key="patrol-sita-1", title="SITA 合并巡检", summary="巡检 2 个故事",
        findings=[rate_bug], changed_files=["src/Pay.java", "src/Rate.java"],
        story_reviews=[
            dict(story_id="DEV-1024", source_branch="DEV-1024", authors=["Alice"],
                 summary="DEV-1024（Alice）：本轮巡检未发现问题",
                 changed_files=["src/Pay.java"], findings=[], open_questions=[]),
            dict(story_id="DEV-1030", source_branch="DEV-1030", authors=["Bob"],
                 summary="DEV-1030（Bob）：发现 1 个问题",
                 changed_files=["src/Rate.java"], findings=[rate_bug], open_questions=[]),
        ],
    )
    for _ in range(2):
        res = client.post(REPORT, headers=HEADERS, json=sita_payload)
        assert res.status_code == 200, res.text
    assert len(db.scalars(select(TeamNote)).all()) == 1

    # 3. UAT patrol continues DEV-1030 on branch UAT under the exact same DEV-1030 topic (round #2).
    uat_payload = dict(
        PAYLOAD, env_code="MASTER", branch="UAT", team_ids=["a"], notify_members=False,
        idempotency_key="patrol-uat-1", title="UAT 合并巡检", summary="巡检 DEV-1030",
        findings=[rate_bug], changed_files=["src/Rate.java"],
        story_reviews=[
            dict(story_id="DEV-1030", source_branch="DEV-1030", authors=["Bob"],
                 summary="DEV-1030（Bob）：发现 1 个问题",
                 changed_files=["src/Rate.java"], findings=[rate_bug], open_questions=[]),
        ],
    )
    assert client.post(REPORT, headers=HEADERS, json=uat_payload).status_code == 200

    # Verify cross-stage topic stitching & round histories.
    runs = client.get("/api/reviews/runs?team_id=a").json()
    assert runs["total"] == 4
    by_story_round = {(r["story_id"], r["round_no"]): r for r in runs["items"]}
    assert by_story_round[("DEV-1024", 1)]["branch"] == "DEV-1024"
    assert by_story_round[("DEV-1024", 2)]["branch"] == "SITA"
    assert by_story_round[("DEV-1024", 2)]["resolved_issue_count"] == 1
    assert by_story_round[("DEV-1030", 1)]["branch"] == "SITA"
    assert by_story_round[("DEV-1030", 2)]["branch"] == "UAT"
    assert by_story_round[("DEV-1030", 2)]["persisted_issue_count"] == 1
    assert by_story_round[("DEV-1024", 2)]["team_note_id"] == by_story_round[("DEV-1030", 1)]["team_note_id"]

    detail_1030 = client.get("/api/reviews/runs/" + by_story_round[("DEV-1030", 2)]["id"]).json()
    assert [(h["round_no"], h["branch"]) for h in detail_1030["history"]] == [(1, "SITA"), (2, "UAT")]
    assert detail_1030["authors"] == ["Bob"]
    assert detail_1030["items"][0]["author_name"] == "Bob"
    assert detail_1030["items"][0]["source_branch"] == "DEV-1030"

    # Verify search by story ID and developer name.
    bob_issues = client.get("/api/reviews/issues?team_id=a&q=Bob").json()
    assert bob_issues["total"] == 1 and bob_issues["items"][0]["story_id"] == "DEV-1030"
    alice_issues = client.get("/api/reviews/issues?team_id=a&q=Alice").json()
    assert alice_issues["total"] == 1 and alice_issues["items"][0]["status"] == "AUTO_FIXED"
    story_runs = client.get("/api/reviews/runs?team_id=a&q=DEV-1024").json()
    assert story_runs["total"] == 2 and all(r["story_id"] == "DEV-1024" for r in story_runs["items"])
    story_stats = client.get("/api/reviews/stats?team_id=a&q=DEV-1024").json()
    assert story_stats["topics"] == 1 and story_stats["adopted_total"] == 1 and story_stats["effective_rate"] == 1.0


def test_review_notification_includes_sorted_issue_details_and_bounds_external_length(client, db, review_teams, dsh_settings):
    dsh_settings.dsh_environments = ["MASTER"]
    p2_item = dict(
        title="配置未校验下限", location="service-loan/src/main/java/com/demo/cfg.java#init:L10", severity="P2", category="可靠性",
        trigger="配置为0", mechanism="未校验", impact="立即超时", author_name="李四",
    )
    p0_item = dict(
        title="提前结清缺少幂等键", location="service-loan/src/main/java/com/demo/Repay.java#settle:L88", severity="P0", category="可靠性",
        trigger="超时重试", mechanism="直接新流水扣款", impact="重复扣款", author_name="张三",
    )
    body = dict(
        PAYLOAD, env_code="MASTER", branch="PR#11→SITA", team_ids=["a"], notify_members=True,
        idempotency_key="notify-details-1", title="PR 评审", summary="发现 2 个问题",
        story_reviews=[dict(
            story_id="DEV-2026018", source_branch="DEV-2026018", authors=["张三", "李四"],
            changed_files=["Repay.java", "cfg.java"], findings=[p2_item, p0_item], open_questions=[],
        )],
    )
    res = client.post(REPORT, headers=HEADERS, json=body)
    assert res.status_code == 200, res.text

    in_app = db.scalars(select(Notification).where(Notification.type == NotificationType.CODE_REVIEW_REPORT)).all()
    assert in_app
    # P0 appears before P2, keeps app prefix + shortened file:line location, includes story_id, developer, and impact.
    text = in_app[0].body
    assert "1. [P0][DEV-2026018·张三] 提前结清缺少幂等键（service-loan/Repay.java:88）：重复扣款" in text
    assert "2. [P2][DEV-2026018·李四] 配置未校验下限（service-loan/cfg.java:10）：立即超时" in text
    assert "src/main/java" not in text
    assert text.index("提前结清缺少幂等键") < text.index("配置未校验下限")

    # Notification link jumps directly to Review Ledger -> 待处理问题 filtered to this team & topic.
    published = res.json()["published"][0]
    review_url = published["review_url"]
    parsed = urlsplit(review_url)
    assert parsed.path.endswith("/reviews")
    qs = parse_qs(parsed.query)
    assert qs["tab"] == ["issues"]
    assert qs["status"] == ["PENDING"]
    assert qs["team_id"] == ["a"]
    assert len(qs["topic_id"]) == 1
    topic_id = qs["topic_id"][0]

    assert in_app[0].data_json["url"] == review_url
    assert in_app[0].data_json["reviewUrl"] == review_url
    assert in_app[0].data_json["reviewPath"].startswith("/reviews?")
    assert in_app[0].data_json["knowledgeUrl"] == published["knowledge_url"]

    # Idempotent retry returns the exact same review_url.
    retry = client.post(REPORT, headers=HEADERS, json=body).json()["published"][0]
    assert retry["deduplicated"] is True and retry["review_url"] == review_url

    # Querying /api/reviews/issues with topic_id returns topic_title and both pending issues.
    listed = client.get(f"/api/reviews/issues?team_id=a&topic_id={topic_id}&status=PENDING").json()
    assert listed["total"] == 2 and listed["topic_title"] == "DEV-2026018"

    ext = db.scalars(select(ExternalNotificationDelivery)).all()
    assert ext
    msg = ext[0].message
    assert "1. [P0][DEV-2026018·张三] 提前结清缺少幂等键（service-loan/Repay.java:88）" in msg
    assert "src/main/java" not in msg
    assert f"查看详情：{review_url}" in msg
    assert len(msg) <= 650


def test_multi_story_patrol_notification_links_to_branch_pending_issues(client, db, review_teams, dsh_settings):
    dsh_settings.dsh_environments = ["MASTER"]
    bug_a = dict(
        title="事务未回滚", location="A.java#run:L20", severity="P1", category="可靠性",
        trigger="下游超时", mechanism="捕获异常后吞掉", impact="状态不一致", author_name="王五",
    )
    bug_b = dict(
        title="空指针风险", location="B.java#calc:L9", severity="P1", category="正确性",
        trigger="参数为空", mechanism="未判空直接解引用", impact="接口报错", author_name="赵六",
    )
    body = dict(
        PAYLOAD, env_code="MASTER", branch="SITA", team_ids=["a"], notify_members=True,
        idempotency_key="notify-multi-branch-1", title="SITA 巡检", summary="发现 2 个故事问题",
        story_reviews=[
            dict(story_id="DEV-3001", source_branch="DEV-3001", authors=["王五"],
                 changed_files=["A.java"], findings=[bug_a], open_questions=[]),
            dict(story_id="DEV-3002", source_branch="DEV-3002", authors=["赵六"],
                 changed_files=["B.java"], findings=[bug_b], open_questions=[]),
        ],
    )
    res = client.post(REPORT, headers=HEADERS, json=body)
    assert res.status_code == 200, res.text
    review_url = res.json()["published"][0]["review_url"]
    qs = parse_qs(urlsplit(review_url).query)
    assert qs == {"tab": ["issues"], "status": ["PENDING"], "team_id": ["a"], "branch": ["SITA"]}

    ext = db.scalars(select(ExternalNotificationDelivery)).all()
    assert ext and review_url in ext[0].message

    listed = client.get("/api/reviews/issues?team_id=a&branch=SITA&status=PENDING").json()
    assert listed["total"] == 2
    assert {item["story_id"] for item in listed["items"]} == {"DEV-3001", "DEV-3002"}
    other = client.get("/api/reviews/issues?team_id=a&branch=UAT&status=PENDING").json()
    assert other["total"] == 0


def test_review_topics_carried_pending_conventions_and_code_snippet(
    client, db, review_teams, dsh_settings, monkeypatch,
):
    import httpx

    dsh_settings.dsh_environments = ["MASTER"]
    dsh_settings.dsh_web_url = "http://bridge.test:9000"

    bug_a = dict(
        title="未重复验签", location="loan-core/PayCtrl.java#pay:L12", severity="P1", category="渠道安全",
        trigger="调用支付接口", mechanism="Controller未验签", impact="可能被伪造请求", author_name="张三",
    )
    bug_b = dict(
        title="金额未判空", location="loan-core/RateSvc.java#calc:L30", severity="P1", category="正确性",
        trigger="金额为null", mechanism="直接调用BigDecimal方法", impact="空指针异常", author_name="张三",
    )
    # Round 1 on DEV-5001 finds bug_a on PayCtrl.java
    r1 = client.post(REPORT, headers=HEADERS, json=dict(
        PAYLOAD, env_code="MASTER", branch="PR#51→SITA", team_ids=["a"], notify_members=False,
        idempotency_key="conv-r1", title="DEV-5001 R1", summary="发现1个问题",
        head_commit="MASTER-loan-core:11111111",
        story_reviews=[dict(
            story_id="DEV-5001", source_branch="DEV-5001", authors=["张三"],
            changed_files=["loan-core/PayCtrl.java"], findings=[bug_a], open_questions=[],
        )],
    ))
    assert r1.status_code == 200, r1.text

    # Round 2 on DEV-5001 only touches RateSvc.java (does NOT touch PayCtrl.java), finds bug_b
    r2 = client.post(REPORT, headers=HEADERS, json=dict(
        PAYLOAD, env_code="MASTER", branch="PR#51→SITA", team_ids=["a"], notify_members=False,
        idempotency_key="conv-r2", title="DEV-5001 R2", summary="发现1个新问题",
        head_commit="MASTER-loan-core:22222222",
        story_reviews=[dict(
            story_id="DEV-5001", source_branch="DEV-5001", authors=["张三"],
            changed_files=["loan-core/RateSvc.java"], findings=[bug_b], open_questions=[],
        )],
    ))
    assert r2.status_code == 200, r2.text

    # 1. /api/reviews/topics groups both rounds into 1 row with 2 rounds in timeline & 2 pending issues total
    topics = client.get("/api/reviews/topics?team_id=a").json()
    assert topics["total"] == 1
    topic = topics["items"][0]
    assert topic["title"] == "DEV-5001"
    assert topic["round_count"] == 2
    assert topic["pending"] == 2
    assert [r["round_no"] for r in topic["rounds"]] == [2, 1]

    # 2. Opening latest round (#2) shows bug_b in items AND bug_a in carried_pending!
    detail = client.get(f"/api/reviews/runs/{topic['latest_run_id']}").json()
    assert len(detail["items"]) == 1 and detail["items"][0]["title"] == "金额未判空"
    assert len(detail["carried_pending"]) == 1 and detail["carried_pending"][0]["title"] == "未重复验签"
    first_round = client.get(f"/api/reviews/runs/{topic['rounds'][1]['id']}").json()
    assert first_round["carried_pending"] == []

    issue_a_id = detail["carried_pending"][0]["id"]
    issue_b_id = detail["items"][0]["id"]

    # 3. Code snippet proxy forwards env_code, location, head_commits, and refs cleanly
    captured = {}
    class FakeAsyncClient:
        def __init__(self, *args, **kwargs):
            pass
        async def __aenter__(self):
            return self
        async def __aexit__(self, *args):
            return False
        async def post(self, url, headers=None, json=None):
            captured["url"] = url
            captured["headers"] = headers
            captured["json"] = json
            return httpx.Response(200, json={
                "repo": "loan-core", "path": "RateSvc.java", "ref": "22222222", "commit": "22222222",
                "start_line": 28, "end_line": 32, "highlight_start": 30, "highlight_end": 30,
                "total_lines": 50, "lines": [{"num": 30, "text": "return amount.add(fee);"}],
            })

    monkeypatch.setattr(httpx, "AsyncClient", FakeAsyncClient)
    snippet = client.get(f"/api/reviews/issues/{issue_b_id}/code?run_id={topic['latest_run_id']}&context=10")
    assert snippet.status_code == 200, snippet.text
    assert snippet.json()["highlight_start"] == 30
    assert captured["url"].endswith("/internal/workfollow/code-snippet")
    assert captured["json"]["env_code"] == "MASTER"
    assert captured["json"]["location"] == "loan-core/RateSvc.java#calc:L30"
    assert captured["json"]["head_commits"] == ["MASTER-loan-core:22222222"]
    assert "DEV-5001" in captured["json"]["refs"]

    # 4. Reject bug_a with FRAMEWORK_GUARD reason, false-positive bug_b with AI_MISREAD
    dec_a = client.patch(f"/api/reviews/issues/{issue_a_id}/decision", json={
        "status": "REJECTED",
        "decision_reason": "FRAMEWORK_GUARD",
        "decision_note": "loan-gateway 已统一验签与防重放，下游 Controller 不再重复验签",
    })
    assert dec_a.status_code == 200 and dec_a.json()["decision_reason"] == "FRAMEWORK_GUARD"

    dec_b = client.patch(f"/api/reviews/issues/{issue_b_id}/decision", json={
        "status": "FALSE_POSITIVE",
        "decision_reason": "AI_MISREAD",
        "decision_note": "上游注解已校验 @NotNull",
    })
    assert dec_b.status_code == 200 and dec_b.json()["decision_reason"] == "AI_MISREAD"

    # 5. /api/reviews/conventions counts both, puts FRAMEWORK_GUARD in candidates (excludes AI_MISREAD), generates Markdown draft
    conv = client.get("/api/reviews/conventions?team_id=a").json()
    assert conv["total_rejected"] == 2
    assert conv["reason_counts"] == {"FRAMEWORK_GUARD": 1, "AI_MISREAD": 1}
    assert len(conv["candidates"]) == 1
    assert conv["candidates"][0]["id"] == issue_a_id
    assert "上游/网关/框架已统一兜底" in conv["markdown_draft"]
    assert "loan-gateway 已统一验签与防重放" in conv["markdown_draft"]

    # 6. Publish conventions draft into Team Knowledge under 评审背景约定 category
    pub = client.post("/api/reviews/conventions/publish", json={
        "team_id": "a",
        "title": "贷款系统评审背景约定",
        "markdown": conv["markdown_draft"],
    })
    assert pub.status_code == 200, pub.text
    assert pub.json()["ok"] is True and pub.json()["path"].startswith("/notes?view=knowledge")


def test_pending_review_topic_count_updates_when_all_findings_are_decided(client, review_teams, dsh_settings):
    dsh_settings.dsh_environments = ["MASTER"]
    assert client.get("/api/reviews/pending-runs/count").json() == {"count": 0}

    bug1 = dict(
        title="未幂等", location="A.java#run:L10", severity="P0", category="可靠性",
        trigger="重试", mechanism="无幂等键", impact="重复扣款", author_name="张三",
    )
    bug2 = dict(
        title="未判空", location="A.java#run:L20", severity="P1", category="正确性",
        trigger="入参为空", mechanism="直接解引用", impact="空指针", author_name="张三",
    )
    res = client.post(REPORT, headers=HEADERS, json=dict(
        PAYLOAD, env_code="MASTER", branch="SITA", team_ids=["a"], notify_members=False,
        idempotency_key="pending-runs-count-1", title="单轮双问题", summary="发现 2 个问题",
        story_reviews=[dict(
            story_id="DEV-4001", source_branch="DEV-4001", authors=["张三"],
            changed_files=["A.java"], findings=[bug1, bug2], open_questions=[],
        )],
    ))
    assert res.status_code == 200, res.text
    assert client.get("/api/reviews/pending-runs/count").json() == {"count": 1}

    issues = client.get("/api/reviews/issues?team_id=a&status=PENDING").json()["items"]
    assert len(issues) == 2
    assert client.patch(f"/api/reviews/issues/{issues[0]['id']}/decision", json={"status": "ADOPTED", "decision_note": ""}).status_code == 200
    assert client.get("/api/reviews/pending-runs/count").json() == {"count": 1}
    assert client.patch(f"/api/reviews/issues/{issues[1]['id']}/decision", json={"status": "REJECTED", "decision_note": ""}).status_code == 200
    assert client.get("/api/reviews/pending-runs/count").json() == {"count": 0}


def test_review_pending_filter_preserves_rounds_and_paginates(client, db, review_teams):
    finding = dict(
        title="金额未判空", location="RateSvc.java#calc:L30", severity="P1", category="正确性",
        trigger="金额为空", mechanism="直接使用金额", impact="计算失败",
    )

    def submit(branch, suffix, findings=(), open_questions=(), team="a"):
        response = client.post("/api/reviews/runs", params={"team_id": team}, json=dict(
            title=branch, summary="评审验收", review_type="CODE", env_code="SITA", branch=branch,
            idempotency_key=f"{team}-{branch}-{suffix}", findings=list(findings), open_questions=list(open_questions),
        ))
        assert response.status_code == 200, response.text
        return response.json()["run_id"]

    older = submit("feature-weekly", "first", [finding])
    repeated = submit("feature-weekly", "second", [finding])
    latest = submit("feature-weekly", "third")
    another = submit("feature-daily", "first", [finding])
    submit("feature-question", "first", open_questions=[dict(title="核对金额规则", location="RateSvc.java:L30")])
    submit("feature-other-team", "first", [finding], team="b")
    historical = submit("feature-historical", "first", [finding])
    db.get(ReviewRun, historical).created_at = local_now() - timedelta(days=60)
    db.commit()

    stats = client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()
    assert (stats["runs"], stats["pending_topics"], stats["pending"]) == (5, 2, 2)
    assert client.get("/api/reviews/pending-runs/count").json() == {"count": 3}
    assert client.get("/api/reviews/stats?days=30").json()["pending_topics"] == 3
    assert client.get("/api/reviews/topics?days=30&pending_only=true").json()["total"] == 3
    assert client.get("/api/reviews/stats").json()["pending_topics"] == 4

    params = {"team_id": "a", "days": 30, "pending_only": "true", "size": 1}
    for endpoint, id_field, expected in [
        ("runs", "id", {older, repeated, another}),
        ("topics", "latest_run_id", {latest, another}),
    ]:
        pages = [client.get(f"/api/reviews/{endpoint}", params={**params, "page": page}).json()
                 for page in range(1, len(expected) + 2)]
        assert all(p["total"] == len(expected) for p in pages)
        items = [item for p in pages for item in p["items"]]
        assert {i[id_field] for i in items} == expected
        assert pages[-1]["items"] == []
        if endpoint == "topics":
            grouped = next(i for i in items if i[id_field] == latest)
            assert [r["id"] for r in grouped["rounds"]] == [latest, repeated, older]

    issue = client.get(f"/api/reviews/runs/{older}").json()["items"][0]
    decision_url = f"/api/reviews/issues/{issue['id']}/decision"
    assert client.patch(decision_url, json={"status": "ADOPTED", "expected_status": "PENDING"}).status_code == 200
    assert client.patch(decision_url, json={"status": "FALSE_POSITIVE", "expected_status": "PENDING"}).status_code == 409
    assert client.get(f"/api/reviews/runs/{older}").json()["items"][0]["status"] == "ADOPTED"
    assert client.get("/api/reviews/topics", params=params).json()["total"] == 1
    assert client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()["pending_topics"] == 1

    # Resetting a decided item back to PENDING restores pending counts and clears decision attribution.
    assert client.patch(decision_url, json={"status": "PENDING", "expected_status": "REJECTED"}).status_code == 409
    reset_res = client.patch(decision_url, json={"status": "PENDING", "expected_status": "ADOPTED", "decision_note": ""})
    assert reset_res.status_code == 200, reset_res.text
    reset_issue = reset_res.json()
    assert reset_issue["status"] == "PENDING"
    assert reset_issue["decision_reason"] is None
    assert reset_issue["decided_by"] is None
    assert reset_issue["decided_at"] is None
    assert client.get("/api/reviews/topics", params=params).json()["total"] == 2
    assert client.get("/api/reviews/topics", params={**params, "category": "正确性"}).json()["total"] == 2
    assert client.get("/api/reviews/topics", params={**params, "category": "不存在的类别"}).json()["total"] == 0
    assert client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()["pending_topics"] == 2


def test_noise_redline_stats_internal_endpoint_and_eval_dataset_export(client, review_teams, dsh_settings):
    # Create 5 decided issues in 隐性规格 (2 FALSE_POSITIVE = 40% >= 25%, 3 ADOPTED) + 1 HUMAN_MISSED + 3 P2 规范
    findings = [
        dict(
            title=f"隐性规格问题-{i}",
            location=f"Svc{i}.java#m{i}:L{10 + i}",
            severity="P1",
            category="隐性规格",
            trigger="边界输入",
            mechanism="未显式排序",
            impact="结果抖动",
        )
        for i in range(5)
    ] + [
        dict(
            title=f"日志脱敏规范-{i}",
            location=f"Log{i}.java#log{i}:L{20 + i}",
            severity="P2",
            category="规范",
            trigger="打印请求参数",
            mechanism="未脱敏手机号",
            impact="日志规范违规",
        )
        for i in range(3)
    ]
    run_res = client.post("/api/reviews/runs", params={"team_id": "a"}, json=dict(
        title="DEV-9001",
        summary="发现 8 个问题",
        review_type="CODE",
        env_code="MASTER",
        branch="DEV-9001",
        base_commit="loan-core:11111111",
        head_commit="loan-core:22222222",
        idempotency_key="noise-redline-test-1",
        findings=findings,
        open_questions=[],
    ))
    assert run_res.status_code == 200, run_res.text
    run_id = run_res.json()["run_id"]
    detail = client.get(f"/api/reviews/runs/{run_id}").json()
    spec_issues = [i for i in detail["items"] if i["category"] == "隐性规格"]
    assert len(spec_issues) == 5

    for idx, issue in enumerate(spec_issues):
        status = "FALSE_POSITIVE" if idx < 2 else "ADOPTED"
        reason = "FRAMEWORK_GUARD" if idx == 0 else ("AI_MISREAD" if idx == 1 else None)
        body = {"status": status, "decision_note": "框架已统一排序" if idx == 0 else ""}
        if reason:
            body["decision_reason"] = reason
        res = client.patch(f"/api/reviews/issues/{issue['id']}/decision", json=body)
        assert res.status_code == 200, res.text

    # Add 1 human missed issue
    missed_res = client.post(f"/api/reviews/runs/{run_id}/missed", json=dict(
        title="漏检并发扣款",
        location="PaySvc.java#deduct:L88",
        severity="P0",
        category="可靠性",
        mechanism="缺少分布式锁",
        impact="并发重复扣款",
    ))
    assert missed_res.status_code == 200, missed_res.text

    # 1. Stats marks 隐性规格 with noise_alert=True and exposes noise_policy
    stats = client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()
    assert stats["noise_policy"] == {"min_decided": 5, "fp_threshold": 0.25}
    by_label = {c["label"]: c for c in stats["categories"]}
    assert by_label["隐性规格"]["noise_alert"] is True
    assert by_label["规范"]["noise_alert"] is False

    # 2. Internal DSH endpoint requires bridge token and returns noisy_categories + recurring_mechanical
    assert client.get("/api/dsh/reviews/noisy-categories").status_code == 401
    noisy = client.get(
        "/api/dsh/reviews/noisy-categories",
        headers=HEADERS,
        params={"team_ids": "a", "days": 30},
    )
    assert noisy.status_code == 200, noisy.text
    noisy_body = noisy.json()
    assert [n["category"] for n in noisy_body["noisy_categories"]] == ["隐性规格"]
    assert noisy_body["noisy_categories"][0]["fp_rate"] == 0.4
    mech_cats = {m["category"] for m in noisy_body["recurring_mechanical"]}
    assert "规范" in mech_cats

    # 3. Eval dataset export includes 3 ADOPTED + 1 HUMAN_MISSED positives and 2 FALSE_POSITIVE negatives
    exported = client.get("/api/reviews/eval-dataset", params={"team_id": "a", "days": 30})
    assert exported.status_code == 200, exported.text
    ds = exported.json()
    assert ds["positive_count"] == 4
    assert ds["negative_count"] == 2
    assert any(p["item_kind"] == "HUMAN_MISSED" for p in ds["positives"])
    assert all(p["head_commit"] == "loan-core:22222222" for p in ds["positives"])
    assert {n["decision_reason"] for n in ds["negatives"]} == {"FRAMEWORK_GUARD", "AI_MISREAD"}


def test_targeted_review_notifications_git_identities_mine_filter_nudge_and_digest(
    client, db, review_teams, dsh_settings, user_id,
):
    from datetime import datetime
    from app.models.auth import SystemRole, User, UserStatus
    from app.models.team import TeamMember, TeamMemberRole, TeamMemberStatus
    from app.services.auth_service import create_session, password_hash
    from app.services.external_notification_service import enqueue_daily_task_digests

    dsh_settings.dsh_environments = ["MASTER"]
    dsh_settings.notification_daily_digest_time = "09:00"

    # Create developer Alice (matched via git_identities) and unrelated member Bob.
    alice = User(
        username="dev_alice",
        password_hash=password_hash.hash("Password123!"),
        nickname="林晓",
        git_identities="alice.lin@corp.test, alice_git",
        system_role=SystemRole.NORMAL,
        status=UserStatus.ACTIVE,
    )
    bob = User(
        username="dev_bob",
        password_hash=password_hash.hash("Password123!"),
        nickname="王磊",
        system_role=SystemRole.NORMAL,
        status=UserStatus.ACTIVE,
    )
    db.add_all([alice, bob])
    db.flush()
    db.add_all([
        TeamMember(team_id="a", user_id=alice.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE),
        TeamMember(team_id="a", user_id=bob.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE),
    ])
    db.commit()

    # 1. Verify PATCH /api/auth/me updates git_identities with deduplication.
    me_res = client.patch("/api/auth/me", json={"nickname": "管理员", "gitIdentities": "admin@corp.test，ADMIN@corp.test, admin_git"})
    assert me_res.status_code == 200, me_res.text
    assert me_res.json()["gitIdentities"] == "admin@corp.test, admin_git"

    # 2. Verify ROOT admin can update member git_identities.
    root_user = db.get(User, user_id)
    root_user.system_role = SystemRole.ROOT
    db.commit()
    admin_res = client.patch(
        f"/api/admin/users/{bob.id}/git-identities",
        json={"gitIdentities": "bob@corp.test, bob_git"},
    )
    assert admin_res.status_code == 200, admin_res.text
    assert admin_res.json()["gitIdentities"] == "bob@corp.test, bob_git"

    # 3. Publish code review report with 2 findings authored by Alice (by email & alias).
    finding_a1 = dict(
        title="缺少幂等校验", location="pay/Order.java#create:L42", severity="P0", category="可靠性",
        trigger="重试请求", mechanism="未校验幂等键", impact="重复扣款",
        author_name="Alice Lin", author_email="alice.lin@corp.test",
    )
    finding_a2 = dict(
        title="空指针风险", location="pay/Rate.java#calc:L18", severity="P1", category="正确性",
        trigger="入参为空", mechanism="直接解引用", impact="接口异常",
        author_name="alice_git",
    )
    res = client.post(REPORT, headers=HEADERS, json=dict(
        PAYLOAD, env_code="MASTER", branch="SITA", team_ids=["a"], notify_members=True,
        idempotency_key="targeted-notify-1", title="SITA 巡检", summary="发现 2 个问题",
        story_reviews=[dict(
            story_id="DEV-7788", source_branch="DEV-7788", authors=["Alice Lin"],
            changed_files=["Order.java", "Rate.java"], findings=[finding_a1, finding_a2], open_questions=[],
        )],
    ))
    assert res.status_code == 200, res.text

    # Alice receives personal 【需你处理】 alert with mine=1 deep link; team owner ("root") gets summary; unrelated members get NOTHING!
    notifs = db.scalars(select(Notification).where(Notification.type == NotificationType.CODE_REVIEW_REPORT)).all()
    by_user = {n.user_id: n for n in notifs}
    assert alice.id in by_user
    assert "root" in by_user
    assert bob.id not in by_user
    assert user_id not in by_user
    assert by_user[alice.id].title.startswith("【需你处理】")
    assert "你有 2 个待处理代码评审问题" in by_user[alice.id].body
    assert "mine=1" in by_user[alice.id].data_json["reviewPath"]
    assert "已定向提醒责任开发：林晓(2)" in by_user["root"].body

    ext_deliveries = db.scalars(select(ExternalNotificationDelivery)).all()
    ext_usernames = {d.username for d in ext_deliveries}
    assert alice.username in ext_usernames
    assert bob.username not in ext_usernames

    # 4. Verify mine_only & is_mine & my_pending for Alice vs Bob.
    alice_token = create_session(db, alice, dsh_settings, commit=True)
    bob_token = create_session(db, bob, dsh_settings, commit=True)

    client.cookies.set("workfollow_session", alice_token)
    alice_stats = client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()
    assert alice_stats["my_pending"] == 2
    assert alice_stats["my_pending_topics"] == 1
    assert alice_stats["nudgeable_team_ids"] == []
    alice_topics = client.get("/api/reviews/topics", params={"team_id": "a", "days": 30, "mine_only": "true"}).json()
    assert alice_topics["total"] == 1 and alice_topics["items"][0]["is_mine"] is True
    topic_id = alice_topics["items"][0]["topic_id"]
    alice_issues = client.get("/api/reviews/issues", params={"team_id": "a", "days": 30, "mine_only": "true"}).json()
    assert alice_issues["total"] == 2 and all(i["is_mine"] for i in alice_issues["items"])

    # Non-admin Alice cannot nudge (403).
    assert client.post(f"/api/reviews/topics/{topic_id}/nudge").status_code == 403

    client.cookies.set("workfollow_session", bob_token)
    bob_stats = client.get("/api/reviews/stats", params={"team_id": "a", "days": 30}).json()
    assert bob_stats["my_pending"] == 0
    assert client.get("/api/reviews/topics", params={"team_id": "a", "days": 30, "mine_only": "true"}).json()["total"] == 0

    # 5. Admin nudges topic -> sends personal reminder to Alice, then enforces 30-min cooldown (429).
    admin_token = create_session(db, root_user, dsh_settings, commit=True)
    client.cookies.set("workfollow_session", admin_token)
    nudge = client.post(f"/api/reviews/topics/{topic_id}/nudge")
    assert nudge.status_code == 200, nudge.text
    assert nudge.json() == {"ok": True, "notified_users": ["林晓"], "pending_count": 2}
    assert client.post(f"/api/reviews/topics/{topic_id}/nudge").status_code == 429

    # 6. Daily digest sends personal pending review reminder to Alice, not to Bob.
    sent = enqueue_daily_task_digests(db, settings=dsh_settings, now=datetime(2026, 12, 27, 9, 30, 0))
    assert sent >= 1
    digests = db.scalars(
        select(ExternalNotificationDelivery).where(
            ExternalNotificationDelivery.notification_type == NotificationType.DAILY_TASK_DIGEST
        )
    ).all()
    digest_by_user = {d.username: d for d in digests}
    assert alice.username in digest_by_user
    assert "【待处理评审】你还有 2 个未处理的评审问题" in digest_by_user[alice.username].message
    assert "mine=1" in digest_by_user[alice.username].data_json["url"]
    assert bob.username not in digest_by_user


def test_employee_no_routes_external_user_ids_and_direct_pushes_unbound_git_emp_no(
    client, db, review_teams, dsh_settings, user_id,
):
    from app.models.auth import SystemRole, User, UserStatus
    from app.models.team import TeamMember, TeamMemberRole, TeamMemberStatus

    dsh_settings.dsh_environments = ["MASTER"]

    # Chinese-username member who binds employee_no "012345"
    cn_member = User(
        username="张三",
        password_hash="x",
        nickname="张三",
        employee_no=None,
        system_role=SystemRole.NORMAL,
        status=UserStatus.ACTIVE,
    )
    db.add(cn_member)
    db.flush()
    db.add(TeamMember(team_id="a", user_id=cn_member.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE))
    root_user = db.get(User, user_id)
    root_user.system_role = SystemRole.ROOT
    db.commit()

    # Admin binds employee_no for the Chinese-username user
    bind_res = client.patch(
        f"/api/admin/users/{cn_member.id}/git-identities",
        json={"employeeNo": "012345"},
    )
    assert bind_res.status_code == 200, bind_res.text
    assert bind_res.json()["employeeNo"] == "012345"

    # Report contains 1 finding by bound employee "012345" and 1 finding by unbound Git employee "E99887"
    f_bound = dict(
        title="事务未回滚", location="svc/Order.java#save:L20", severity="P0", category="可靠性",
        trigger="下游超时", mechanism="吞掉异常", impact="数据不一致",
        author_name="012345", author_email="012345@corp.test",
    )
    f_direct = dict(
        title="未校验分页上限", location="svc/Query.java#list:L15", severity="P1", category="批量风险",
        trigger="size=100000", mechanism="未限制页大小", impact="内存溢出",
        author_name="E99887",
    )
    res = client.post(REPORT, headers=HEADERS, json=dict(
        PAYLOAD, env_code="MASTER", branch="SITA", team_ids=["a"], notify_members=True,
        idempotency_key="emp-no-routing-1", title="SITA 工号路由巡检", summary="发现 2 个问题",
        story_reviews=[
            dict(story_id="DEV-8001", source_branch="DEV-8001", authors=["012345"],
                 changed_files=["Order.java"], findings=[f_bound], open_questions=[]),
            dict(story_id="DEV-8002", source_branch="DEV-8002", authors=["E99887"],
                 changed_files=["Query.java"], findings=[f_direct], open_questions=[]),
        ],
    ))
    assert res.status_code == 200, res.text

    deliveries = db.scalars(select(ExternalNotificationDelivery)).all()
    by_recipient = {d.username: d for d in deliveries}
    # 1. Chinese-username member gets external notification sent to userIds="012345" (NOT "张三"!)
    assert "012345" in by_recipient
    assert "张三" not in by_recipient
    assert by_recipient["012345"].user_id == cn_member.id
    assert "事务未回滚" in by_recipient["012345"].message
    assert "未校验分页上限" not in by_recipient["012345"].message

    # 2. Unbound Git employee "E99887" gets direct external notification with user_id=None
    assert "E99887" in by_recipient
    assert by_recipient["E99887"].user_id is None
    assert "未校验分页上限" in by_recipient["E99887"].message

    # 3. Admin nudge also works directly for the unbound Git employee topic (DEV-8002)!
    topics_res = client.get("/api/reviews/topics", params={"team_id": "a", "days": 30}).json()["items"]
    t_direct = next(t for t in topics_res if t["story_id"] == "DEV-8002")
    nudge = client.post(f"/api/reviews/topics/{t_direct['topic_id']}/nudge")
    assert nudge.status_code == 200, nudge.text
    assert nudge.json() == {"ok": True, "notified_users": ["工号 E99887"], "pending_count": 1}
