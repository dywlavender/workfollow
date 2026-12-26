from datetime import timedelta

import pytest

from app.core.config import Settings, get_settings
from app.main import app
from app.models.auth import SystemRole, User
from app.models.note import Folder
from app.models.note_share import NoteShare, NoteShareStatus
from app.models.review_ledger import ReviewIssue, ReviewRun, ReviewTopic
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus
from app.models.team_note import TeamNoteSourceType
from app.models.todo import local_now
from app.schemas.note import NoteCreate
from app.schemas.team import TeamNoteCreate
from app.services import note_service, team_note_service
from app.services.markdown_import_service import parse_markdown


TOKEN = "synthetic-notes-token"
HEADERS = {"X-WF-Internal-Token": TOKEN}


@pytest.fixture
def notes_settings(monkeypatch):
    settings = Settings(
        _env_file=None,
        dsh_web_url="http://localhost:3089",
        dsh_internal_token=TOKEN,
        server_url="https://workfollow.example.test",
    )
    monkeypatch.setitem(app.dependency_overrides, get_settings, lambda: settings)
    return settings


@pytest.fixture
def notes_fixture(db, user_id):
    root = User(id="root-n", username="notes-root", nickname="管理员", password_hash="unused", system_role=SystemRole.ROOT)
    bob = User(id="bob-n", username="notes-bob", nickname="Bob", password_hash="unused")
    db.add_all([root, bob])
    db.flush()

    team_a = Team(id="team-a", owner_id=root.id, name="贷款研发组")
    team_b = Team(id="team-b", owner_id=bob.id, name="支付研发组")
    db.add_all([team_a, team_b])
    db.flush()
    db.add_all([
        TeamMember(team_id=team_a.id, user_id=root.id, role=TeamMemberRole.OWNER, status=TeamMemberStatus.ACTIVE),
        TeamMember(team_id=team_a.id, user_id=user_id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE),
        TeamMember(team_id=team_a.id, user_id=bob.id, role=TeamMemberRole.MEMBER, status=TeamMemberStatus.ACTIVE),
        TeamMember(team_id=team_b.id, user_id=bob.id, role=TeamMemberRole.OWNER, status=TeamMemberStatus.ACTIVE),
    ])
    db.flush()

    # Personal note for user_id with tags and rich markdown (heading + table + code)
    folder = Folder(owner_id=user_id, name="工作备忘")
    db.add(folder)
    db.flush()
    personal_doc, _ = parse_markdown(
        "# 提前结清备忘\n\n- 违约金按剩余本金计算\n\n| 字段 | 说明 |\n| --- | --- |\n| fee | 违约金 |\n",
        "memo.md",
        allow_images=False,
    )
    personal_note = note_service.create_note(
        db,
        NoteCreate(
            folder_id=folder.id,
            title="提前结清个人备忘",
            content_json=personal_doc,
        ),
        user_id,
    )
    personal_note.tags = ["贴息口径", "个人备忘"]
    from app.services import search_index_service
    search_index_service.upsert_personal_note(db, personal_note)
    db.commit()

    # Bob's private note (user_id MUST NOT see!) and Bob's shared note (user_id CAN see!)
    bob_private_doc, _ = parse_markdown("Bob 机密草稿：提前结清内部测试密码", "priv.md", allow_images=False)
    bob_private = note_service.create_note(
        db,
        NoteCreate(title="Bob私密笔记", content_json=bob_private_doc),
        bob.id,
    )
    bob_shared_doc, _ = parse_markdown("共享排查手册：提前结清回调超时处理", "shared.md", allow_images=False)
    bob_shared = note_service.create_note(
        db,
        NoteCreate(title="共享给我的排障笔记", content_json=bob_shared_doc),
        bob.id,
    )
    db.add(NoteShare(
        note_id=bob_shared.id,
        team_id=team_a.id,
        shared_by_user_id=bob.id,
        shared_with_user_id=user_id,
        status=NoteShareStatus.ACTIVE,
    ))

    # Team A: 1 human business doc + 1 automated AI review report (excluded by default!)
    biz_cat = team_note_service.create_category(db, team_a.id, "业务规范", sort_order=10)
    rep_cat = team_note_service.create_category(db, team_a.id, "PR代码评审", sort_order=90)
    biz_doc, _ = parse_markdown("## 提前结清规则\n\n日切后按次日起息。", "biz.md", allow_images=False)
    team_biz_note = team_note_service.create_team_note(
        db,
        team_a.id,
        root.id,
        TeamNoteCreate(title="提前结清业务规范", content_json=biz_doc, category_id=biz_cat.id, tags=["还款"]),
        source_type=TeamNoteSourceType.ADMIN_CREATED,
    )
    rep_doc, _ = parse_markdown("## PR评审\n\n提前结清发现1个问题", "rep.md", allow_images=False)
    team_report_note = team_note_service.create_team_note(
        db,
        team_a.id,
        root.id,
        TeamNoteCreate(title="【PR代码评审】DEV-1", content_json=rep_doc, category_id=rep_cat.id, tags=["PR代码评审"]),
        source_type=TeamNoteSourceType.ADMIN_CREATED,
    )

    # Team B (user_id is NOT a member!)
    b_cat = team_note_service.create_category(db, team_b.id, "支付规范", sort_order=10)
    b_doc, _ = parse_markdown("支付组内部提前结清路由", "b.md", allow_images=False)
    team_b_note = team_note_service.create_team_note(
        db,
        team_b.id,
        bob.id,
        TeamNoteCreate(title="支付组机密规范", content_json=b_doc, category_id=b_cat.id),
        source_type=TeamNoteSourceType.ADMIN_CREATED,
    )

    # A rejected review convention for team_updates
    topic = ReviewTopic(
        team_id=team_a.id,
        review_type="CODE",
        topic_key="code:MASTER:story:DEV-900",
        title="DEV-900",
        story_id="DEV-900",
        env_code="MASTER",
        branch="DEV-900",
        run_count=1,
        latest_run_at=local_now(),
    )
    db.add(topic)
    db.flush()
    run = ReviewRun(
        team_id=team_a.id,
        topic_id=topic.id,
        review_type="CODE",
        source="PATROL",
        round_no=1,
        branch="DEV-900",
        idempotency_key="sync-conv-1",
        summary="summary",
    )
    db.add(run)
    db.flush()
    db.add(ReviewIssue(
        team_id=team_a.id,
        topic_id=topic.id,
        review_type="CODE",
        item_kind="FINDING",
        fingerprint="fp-1",
        title="Controller 未验签",
        category="渠道安全",
        severity="P1",
        location="loan-core/PayCtrl.java#pay:L10",
        trigger_text="外部请求",
        mechanism_text="无验签",
        impact_text="伪造",
        suggestion_text="加验签",
        status="REJECTED",
        decision_reason="FRAMEWORK_GUARD",
        decision_note="网关统一验签，下游不再重复校验",
        decided_at=local_now(),
        first_run_id=run.id,
        last_seen_run_id=run.id,
    ))
    db.commit()
    return {
        "user_id": user_id,
        "bob_id": bob.id,
        "personal_note": personal_note,
        "bob_private": bob_private,
        "bob_shared": bob_shared,
        "team_biz_note": team_biz_note,
        "team_report_note": team_report_note,
        "team_b_note": team_b_note,
    }


def test_dsh_notes_search_list_read_enforces_permissions_markdown_and_filters_reports(
    unauthed_client, notes_settings, notes_fixture,
):
    uid = notes_fixture["user_id"]

    # Auth required
    assert unauthed_client.post("/api/dsh/notes/search", json={"user_id": uid, "query": "提前结清"}).status_code == 401

    # Search across all scopes: returns personal + shared + team_a business doc,
    # excludes Bob's private note, Team B's doc, AND Team A's AI PR review report!
    res = unauthed_client.post(
        "/api/dsh/notes/search",
        headers=HEADERS,
        json={"user_id": uid, "query": "提前结清", "scope": "all"},
    )
    assert res.status_code == 200, res.text
    body = res.json()
    ids = {item["note_id"] for item in body["items"]}
    assert notes_fixture["personal_note"].id in ids
    assert notes_fixture["bob_shared"].id in ids
    assert notes_fixture["team_biz_note"].id in ids
    assert notes_fixture["bob_private"].id not in ids
    assert notes_fixture["team_b_note"].id not in ids
    assert notes_fixture["team_report_note"].id not in ids
    assert "目标分支源码 > Git 知识底座" in body["authority_hint"]

    # Searching by personal tag works after FTS tag indexing fix!
    tag_res = unauthed_client.post(
        "/api/dsh/notes/search",
        headers=HEADERS,
        json={"user_id": uid, "query": "贴息口径", "scope": "personal"},
    )
    assert tag_res.status_code == 200
    assert [i["note_id"] for i in tag_res.json()["items"]] == [notes_fixture["personal_note"].id]

    # Including reports explicitly surfaces the PR review report
    with_rep = unauthed_client.post(
        "/api/dsh/notes/search",
        headers=HEADERS,
        json={"user_id": uid, "query": "提前结清", "scope": "knowledge", "include_reports": True},
    )
    assert notes_fixture["team_report_note"].id in {i["note_id"] for i in with_rep.json()["items"]}

    # List notes by category/folder
    list_k = unauthed_client.post(
        "/api/dsh/notes/list",
        headers=HEADERS,
        json={"user_id": uid, "scope": "knowledge", "team_name": "贷款研发组"},
    )
    assert list_k.status_code == 200
    assert [i["note_id"] for i in list_k.json()["items"]] == [notes_fixture["team_biz_note"].id]

    # Read personal note renders Markdown (heading + bullet + table)
    read_p = unauthed_client.post(
        "/api/dsh/notes/read",
        headers=HEADERS,
        json={"user_id": uid, "source": "personal", "note_id": notes_fixture["personal_note"].id},
    )
    assert read_p.status_code == 200
    content = read_p.json()["content"]
    assert "# 提前结清备忘" in content
    assert "- 违约金按剩余本金计算" in content
    assert "| fee | 违约金 |" in content

    # Cross-user and cross-team reads are strictly forbidden (403)
    assert unauthed_client.post(
        "/api/dsh/notes/read",
        headers=HEADERS,
        json={"user_id": uid, "source": "personal", "note_id": notes_fixture["bob_private"].id},
    ).status_code == 403
    assert unauthed_client.post(
        "/api/dsh/notes/read",
        headers=HEADERS,
        json={"user_id": uid, "source": "shared", "note_id": notes_fixture["bob_private"].id},
    ).status_code == 403
    assert unauthed_client.post(
        "/api/dsh/notes/read",
        headers=HEADERS,
        json={"user_id": uid, "source": "knowledge", "note_id": notes_fixture["team_b_note"].id},
    ).status_code == 403


def test_dsh_notes_team_updates_exports_human_docs_and_conventions_excluding_reports(
    unauthed_client, notes_settings, notes_fixture,
):
    since = (local_now() - timedelta(days=1)).isoformat()
    res = unauthed_client.post(
        "/api/dsh/notes/team-updates",
        headers=HEADERS,
        json={"team_ids": ["team-a"], "since": since},
    )
    assert res.status_code == 200, res.text
    body = res.json()
    assert [n["note_id"] for n in body["notes"]] == [notes_fixture["team_biz_note"].id]
    assert body["notes"][0]["content_hash"]
    assert "日切后按次日起息" in body["notes"][0]["markdown"]
    assert len(body["review_conventions"]) == 1
    assert body["review_conventions"][0]["decision_reason"] == "FRAMEWORK_GUARD"
    assert "网关统一验签" in body["review_conventions"][0]["decision_note"]
