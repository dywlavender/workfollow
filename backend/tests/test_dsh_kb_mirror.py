from __future__ import annotations

from app.models.auth import User, UserStatus
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus
from app.models.team_note import TeamNote, TeamNoteSourceType, TeamNoteStatus
from tests.test_dsh_reports import HEADERS, dsh_settings  # noqa: F401


def _seed_team(db, team_id: str, name: str, owner_id: str):
    team = Team(id=team_id, name=name, owner_id=owner_id)
    db.add(team)
    db.add(TeamMember(team_id=team_id, user_id=owner_id, role=TeamMemberRole.OWNER, status=TeamMemberStatus.ACTIVE))
    db.commit()
    return team


def test_kb_mirror_sync_rewrites_links_is_idempotent_archives_deleted_and_locks_readonly(client, db, dsh_settings):
    owner = db.query(User).filter(User.status == UserStatus.ACTIVE).first()
    assert owner is not None
    _seed_team(db, "team-kb", "信贷研发组", owner.id)

    # 1. Requires bridge token
    assert client.post("/api/dsh/kb-mirror/sync", json={"team_ids": ["team-kb"], "docs": []}).status_code == 401

    # 2. Initial sync of 2 business docs (with relative link) + 1 generic skill
    docs = [
        {
            "mirror_key": "business:loan-knowledge/architecture.md",
            "relative_path": "loan-knowledge/architecture.md",
            "kind": "business",
            "category_name": "知识底座 · 业务文档",
            "title": "架构与公共机制",
            "markdown": "# 架构\n\n详见 [提前结清](business/提前结清.md)。\n",
            "tags": ["loan-knowledge"],
        },
        {
            "mirror_key": "business:loan-knowledge/business/提前结清.md",
            "relative_path": "loan-knowledge/business/提前结清.md",
            "kind": "business",
            "category_name": "知识底座 · 业务文档",
            "title": "提前结清",
            "markdown": "# 提前结清\n\n返回 [架构总览](../architecture.md)。\n",
            "tags": ["loan-knowledge"],
        },
        {
            "mirror_key": "skill:knowledge-code-review/SKILL.md",
            "relative_path": "knowledge-code-review/SKILL.md",
            "kind": "skill",
            "category_name": "知识底座 · 通用 Skill",
            "title": "knowledge-code-review",
            "markdown": "---\nname: knowledge-code-review\ndescription: 代码评审\n---\n\n# 增量代码评审\n\n核对 SQL 空值。\n",
            "tags": ["knowledge-code-review"],
        },
    ]
    res1 = client.post("/api/dsh/kb-mirror/sync", headers=HEADERS, json={
        "team_ids": ["team-kb"],
        "full_sync": True,
        "synced_categories": ["知识底座 · 业务文档", "知识底座 · 通用 Skill"],
        "synced_at": "2026-12-27 08:30",
        "docs": docs,
    })
    assert res1.status_code == 200, res1.text
    summary1 = res1.json()["teams"][0]
    assert (summary1["created"], summary1["updated"], summary1["unchanged"], summary1["archived"]) == (3, 0, 0, 0)

    # 3. Verify list permissions are strictly readonly even for ROOT/OWNER, while can_copy stays True
    listed = client.get("/api/team/knowledge", params={"teamId": "team-kb"}).json()
    assert len(listed) == 3
    by_title = {item["title"]: item for item in listed}
    arch_id = by_title["架构与公共机制"]["id"]
    repay_id = by_title["提前结清"]["id"]
    for item in listed:
        assert item["sourceType"] == "KNOWLEDGE_MIRROR"
        assert item["permissions"]["canEdit"] is False
        assert item["permissions"]["canArchive"] is False
        assert item["permissions"]["canDelete"] is False
        assert item["permissions"]["canCopy"] is True

    # 4. Verify relative .md link was rewritten into internal team knowledge link and frontmatter stripped
    arch_detail = client.get(f"/api/team/knowledge/{arch_id}", params={"teamId": "team-kb"}).json()
    assert f"/notes?view=knowledge&knowledge={repay_id}&teamId=team-kb" in str(arch_detail["contentJson"])
    assert "Git 知识底座只读镜像" in arch_detail["plainText"]

    skill_detail = client.get(f"/api/team/knowledge/{by_title['knowledge-code-review']['id']}", params={"teamId": "team-kb"}).json()
    assert "name: knowledge-code-review" not in skill_detail["plainText"]
    assert "核对 SQL 空值" in skill_detail["plainText"]

    # 5. Readonly guards block commit, archive, restore, delete, update-draft even for owner/ROOT
    assert client.put(f"/api/team/knowledge/{arch_id}/commit", params={"teamId": "team-kb"}, json={"title": "篡改"}).status_code == 403
    assert client.post(f"/api/team/knowledge/{arch_id}/archive", params={"teamId": "team-kb"}).status_code == 403
    assert client.post(f"/api/team/knowledge/{arch_id}/restore", params={"teamId": "team-kb"}).status_code == 403
    assert client.delete(f"/api/team/knowledge/{arch_id}", params={"teamId": "team-kb"}).status_code == 403
    assert client.post(f"/api/team/knowledge/{arch_id}/update-draft", params={"teamId": "team-kb"}).status_code == 403

    # 6. Anti-loop: dsh/notes/search, list (default) and team-updates all exclude KNOWLEDGE_MIRROR
    note_list = client.post("/api/dsh/notes/list", headers=HEADERS, json={
        "user_id": owner.id, "scope": "knowledge", "team_name": "信贷研发组",
    }).json()
    assert note_list["items"] == []

    updates = client.post("/api/dsh/notes/team-updates", headers=HEADERS, json={
        "team_ids": ["team-kb"], "days": 7, "include_conventions": False,
    }).json()
    assert updates["notes"] == []

    # 7. Second identical sync is completely idempotent (unchanged=3, same IDs)
    res2 = client.post("/api/dsh/kb-mirror/sync", headers=HEADERS, json={
        "team_ids": ["team-kb"],
        "full_sync": True,
        "synced_categories": ["知识底座 · 业务文档", "知识底座 · 通用 Skill"],
        "synced_at": "2026-12-27 08:30",
        "docs": docs,
    })
    assert res2.status_code == 200
    summary2 = res2.json()["teams"][0]
    assert (summary2["created"], summary2["updated"], summary2["unchanged"], summary2["archived"]) == (0, 0, 3, 0)

    # 8. Modify 1 doc & remove 1 doc -> in-place update keeps note_id, deleted doc becomes ARCHIVED
    docs_next = [
        {**docs[0], "markdown": "# 架构\n\n更新后的架构说明。\n"},
        docs[2],
    ]
    res3 = client.post("/api/dsh/kb-mirror/sync", headers=HEADERS, json={
        "team_ids": ["team-kb"],
        "full_sync": True,
        "synced_categories": ["知识底座 · 业务文档", "知识底座 · 通用 Skill"],
        "synced_at": "2026-12-27 09:00",
        "docs": docs_next,
    })
    assert res3.status_code == 200
    summary3 = res3.json()["teams"][0]
    assert (summary3["created"], summary3["updated"], summary3["unchanged"], summary3["archived"]) == (0, 1, 1, 1)

    db.expire_all()
    repay_row = db.get(TeamNote, repay_id)
    assert repay_row is not None and repay_row.status == TeamNoteStatus.ARCHIVED
    arch_row = db.get(TeamNote, arch_id)
    assert arch_row is not None and arch_row.status == TeamNoteStatus.PUBLISHED
    assert "更新后的架构说明" in arch_row.plain_text
