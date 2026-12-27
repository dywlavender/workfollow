from fastapi.testclient import TestClient

from app.api.routes.notes import _extract_html_meta
from app.services import note_service
from tests.collaboration_helpers import project_note


def test_rich_blocks_plain_text_markdown_and_file_card_attachments() -> None:
    doc = {
        "type": "doc",
        "content": [
            {
                "type": "callout",
                "attrs": {"kind": "important", "title": "发布检查"},
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": "确认数据库备份"}]}],
            },
            {
                "type": "toggle",
                "attrs": {"label": "回滚步骤", "collapsed": True},
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": "恢复快照"}]}],
            },
            {
                "type": "columns",
                "attrs": {"ratios": [50, 50]},
                "content": [
                    {"type": "column", "content": [{"type": "paragraph", "content": [{"type": "text", "text": "左列内容"}]}]},
                    {"type": "column", "content": [{"type": "paragraph", "content": [{"type": "text", "text": "右列内容"}]}]},
                ],
            },
            {"type": "mathBlock", "attrs": {"latex": "x = \\frac{-b}{2a}"}},
            {
                "type": "paragraph",
                "content": [
                    {"type": "dateChip", "attrs": {"date": "2026-06-15"}},
                    {"type": "text", "text": " "},
                    {"type": "wikiLink", "attrs": {"targetId": "n-1", "kind": "note", "title": "关联笔记"}},
                    {"type": "text", "text": " "},
                    {"type": "inlineTag", "attrs": {"name": "上线"}},
                    {"type": "text", "text": " "},
                    {"type": "mathInline", "attrs": {"latex": "n^2"}},
                ],
            },
            {
                "type": "fileCard",
                "attrs": {"attachmentId": "att-card-1", "url": "/api/attachments/att-card-1", "name": "清单.pdf", "size": 4096},
            },
            {
                "type": "bookmark",
                "attrs": {"href": "https://example.org", "title": "参考资料", "description": "文档简介"},
            },
        ],
    }

    plain = note_service.content_to_plain_text(doc)
    assert "发布检查" in plain
    assert "确认数据库备份" in plain
    assert "回滚步骤" in plain
    assert "左列内容" in plain and "右列内容" in plain
    assert "2026-06-15" in plain
    assert "关联笔记" in plain
    assert "#上线" in plain
    assert "清单.pdf" in plain
    assert "参考资料" in plain

    md = note_service.content_to_markdown(doc)
    assert "> [!IMPORTANT] 发布检查" in md
    assert "<summary>回滚步骤</summary>" in md
    assert "$$" in md
    assert "[[关联笔记]]" in md
    assert "[清单.pdf](/api/attachments/att-card-1)" in md
    assert "[参考资料](https://example.org)" in md

    assert "att-card-1" in note_service.attachment_ids_in_document(doc)
    assert "att-card-1" in note_service.embedded_rendered_attachment_ids(doc)


def test_wiki_link_backlinks_and_note_preview_endpoints(client: TestClient) -> None:
    target = client.post(
        "/api/notes",
        json={
            "title": "设计规范",
            "contentJson": {
                "type": "doc",
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": "这是用于预览的正文摘要内容。"}]}],
            },
            "plainText": "这是用于预览的正文摘要内容。",
        },
    ).json()

    source = client.post(
        "/api/notes",
        json={
            "title": "评审记录",
            "contentJson": {"type": "doc", "content": [{"type": "paragraph"}]},
            "plainText": "",
        },
    ).json()

    doc_with_wiki = {
        "type": "doc",
        "content": [
            {
                "type": "paragraph",
                "attrs": {"blockId": "blk-ref-1"},
                "content": [
                    {"type": "text", "text": "详见 "},
                    {"type": "wikiLink", "attrs": {"targetId": target["id"], "kind": "note", "title": "设计规范"}},
                ],
            }
        ],
    }
    resp = project_note(client, source["id"], content_json=doc_with_wiki)
    assert resp.status_code == 204

    backlinks_resp = client.get(f"/api/notes/{target['id']}/backlinks")
    assert backlinks_resp.status_code == 200
    backlinks = backlinks_resp.json()
    assert len(backlinks) == 1
    assert backlinks[0]["id"] == source["id"]
    assert backlinks[0]["title"] == "评审记录"
    assert backlinks[0]["blockId"] == "blk-ref-1"

    preview_resp = client.get(f"/api/notes/{target['id']}/preview")
    assert preview_resp.status_code == 200
    preview = preview_resp.json()
    assert preview["kind"] == "note"
    assert preview["id"] == target["id"]
    assert preview["title"] == "设计规范"
    assert "预览的正文摘要" in preview["excerpt"]

    # Team knowledge notes should also resolve through /api/notes/{id}/preview for hover cards.
    team_id = client.post("/api/teams", json={"name": "编辑器预览团队"}).json()["id"]
    knowledge = client.post(
        "/api/team/knowledge",
        params={"teamId": team_id},
        json={
            "title": "团队部署手册",
            "contentJson": {
                "type": "doc",
                "content": [{"type": "paragraph", "content": [{"type": "text", "text": "蓝绿发布与回滚验证步骤。"}]}],
            },
        },
    ).json()
    team_preview_resp = client.get(f"/api/notes/{knowledge['id']}/preview")
    assert team_preview_resp.status_code == 200
    team_preview = team_preview_resp.json()
    assert team_preview["kind"] == "knowledge"
    assert team_preview["id"] == knowledge["id"]
    assert team_preview["title"] == "团队部署手册"
    assert "蓝绿发布" in team_preview["excerpt"]


def test_bookmark_preview_blocks_ssrf_and_extracts_meta(client: TestClient) -> None:
    for unsafe_url in [
        "http://127.0.0.1/admin",
        "http://localhost:8000/api/notes",
        "http://169.254.169.254/latest/meta-data/",
        "file:///etc/passwd",
        "ftp://example.com/file",
    ]:
        res = client.post("/api/notes/bookmark-preview", json={"url": unsafe_url})
        assert res.status_code == 400, f"Expected 400 for {unsafe_url}, got {res.status_code}: {res.text}"

    meta = _extract_html_meta(
        '<html><head><meta property="og:title" content="WorkFollow Docs &amp; Guide">'
        '<meta name="description" content="Collaborative editor docs">'
        '<link rel="icon" href="/favicon.png"></head><body></body></html>',
        "https://docs.example.com/guide/intro",
    )
    assert meta["title"] == "WorkFollow Docs & Guide"
    assert meta["description"] == "Collaborative editor docs"
    assert meta["favicon"] == "https://docs.example.com/favicon.png"
