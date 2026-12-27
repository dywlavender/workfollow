from __future__ import annotations

import hashlib
import posixpath
import re
from typing import Literal
from urllib.parse import unquote, urlencode

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.api.routes.dsh_reports import InternalToken, _check_bridge, _report_category
from app.core.dependencies import CurrentSettings, DbSession
from app.models.auth import SystemRole, User, UserStatus
from app.models.team import Team, TeamMember, TeamMemberRole, TeamMemberStatus, TeamStatus
from app.models.team_note import TeamNote, TeamNoteSourceType, TeamNoteStatus
from app.models.todo import local_now, new_uuid
from app.services import search_index_service, team_note_service
from app.services.content_projection import content_json_semantically_equal
from app.services.markdown_import_service import MarkdownImportError, parse_markdown
from app.services.note_service import content_to_plain_text

router = APIRouter(prefix="/dsh/kb-mirror", tags=["dsh"], include_in_schema=False)

_FRONT_MATTER_RE = re.compile(r"\A---\s*\n(?P<body>.*?)(?:\n|\r\n)(?:---|\.\.\.)\s*(?:\n|\Z)", re.DOTALL)
_FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
_MD_LINK_RE = re.compile(r"(?<!!)\[([^\]]+)\]\(([^)\s]+)(\s+\"[^\"]*\")?\)")


def _mirror_source_note_id(mirror_key: str) -> str:
    digest = hashlib.sha256(mirror_key.encode("utf-8")).hexdigest()[:32]
    return f"km:{digest}"


def _norm_rel_path(raw: str) -> str:
    cleaned = raw.strip().replace("\\", "/")
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    normalized = posixpath.normpath(cleaned)
    return "" if normalized in (".", "") or normalized.startswith("..") else normalized


def _strip_front_matter(markdown: str) -> str:
    text = markdown.lstrip("\ufeff")
    match = _FRONT_MATTER_RE.match(text)
    return text[match.end():].lstrip("\r\n") if match else text


def _rewrite_relative_md_links(
    markdown: str,
    current_rel_path: str,
    path_to_note_id: dict[str, str],
    team_id: str,
) -> str:
    base_dir = posixpath.dirname(current_rel_path)

    def _replace_in_line(line: str) -> str:
        def _sub(match: re.Match[str]) -> str:
            label, raw_href, title_part = match.group(1), match.group(2), match.group(3) or ""
            lower = raw_href.lower()
            if lower.startswith(("http://", "https://", "mailto:", "tel:", "#", "/")):
                return match.group(0)
            path_part = raw_href.split("#", 1)[0].split("?", 1)[0]
            if not path_part.lower().endswith(".md"):
                return match.group(0)
            decoded = unquote(path_part)
            joined = posixpath.normpath(posixpath.join(base_dir, decoded)) if base_dir else posixpath.normpath(decoded)
            target_id = path_to_note_id.get(joined) or path_to_note_id.get(joined.lower())
            if not target_id:
                return match.group(0)
            qs = urlencode({"view": "knowledge", "knowledge": target_id, "teamId": team_id})
            return f"[{label}](/notes?{qs}{title_part})"

        return _MD_LINK_RE.sub(_sub, line)

    out_lines: list[str] = []
    fence_char: str | None = None
    fence_len = 0
    for line in markdown.splitlines():
        fence = _FENCE_RE.match(line)
        if fence:
            token = fence.group(1)
            if fence_char is None:
                fence_char, fence_len = token[0], len(token)
            elif token[0] == fence_char and len(token) >= fence_len and line.strip() == token:
                fence_char, fence_len = None, 0
            out_lines.append(line)
            continue
        out_lines.append(line if fence_char is not None else _replace_in_line(line))
    return "\n".join(out_lines)


def _render_mirror_markdown(
    doc: "KbMirrorDoc",
    path_to_note_id: dict[str, str],
    team_id: str,
) -> str:
    body = _strip_front_matter(doc.markdown)
    rewritten = _rewrite_relative_md_links(body, _norm_rel_path(doc.relative_path), path_to_note_id, team_id)
    kind_label = "业务知识文档" if doc.kind == "business" else "通用方法论 Skill"
    banner = (
        f"> **Git 知识底座只读镜像**（{kind_label}） · 路径：`{doc.relative_path}`\n"
        "> 本页由 Git 仓库单向自动同步，不支持在线直接修改；如需修订请更新 Git 仓库，或在普通分类记录团队笔记由周度「知识吸收」合入。\n\n"
    )
    return banner + rewritten.strip() + "\n"


class KbMirrorDoc(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    mirror_key: str = Field(min_length=1, max_length=500)
    relative_path: str = Field(min_length=1, max_length=500)
    kind: Literal["business", "skill"]
    category_name: str = Field(min_length=1, max_length=120)
    title: str = Field(min_length=1, max_length=400)
    markdown: str = Field(min_length=1, max_length=500_000)
    tags: list[str] = Field(default_factory=list, max_length=20)


class KbMirrorSyncRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    team_ids: list[str] = Field(default_factory=list, max_length=100)
    all_active_teams: bool = False
    full_sync: bool = True
    synced_categories: list[str] = Field(default_factory=list, max_length=20)
    synced_at: str | None = Field(default=None, max_length=64)
    docs: list[KbMirrorDoc] = Field(default_factory=list, max_length=500)


def _mirror_actor_id(db: Session, team: Team) -> str | None:
    if team.owner_id:
        owner = db.get(User, team.owner_id)
        if owner is not None and owner.status == UserStatus.ACTIVE:
            return owner.id
    member_id = db.scalar(
        select(TeamMember.user_id)
        .join(User, User.id == TeamMember.user_id)
        .where(
            TeamMember.team_id == team.id,
            TeamMember.status == TeamMemberStatus.ACTIVE,
            User.status == UserStatus.ACTIVE,
        )
        .order_by(TeamMember.role.asc(), TeamMember.joined_at.asc())
        .limit(1)
    )
    if member_id:
        return member_id
    return db.scalar(
        select(User.id)
        .where(User.system_role == SystemRole.ROOT, User.status == UserStatus.ACTIVE)
        .limit(1)
    )


def _sync_team(
    db: Session,
    team: Team,
    payload: KbMirrorSyncRequest,
) -> dict[str, object]:
    actor_id = _mirror_actor_id(db, team)
    existing_mirrors = list(
        db.scalars(
            select(TeamNote).where(
                TeamNote.team_id == team.id,
                TeamNote.source_type == TeamNoteSourceType.KNOWLEDGE_MIRROR,
            )
        )
    )
    by_source_key: dict[str, TeamNote] = {
        note.source_note_id: note for note in existing_mirrors if note.source_note_id
    }

    # Pass 1: allocate stable IDs for all incoming docs so intra-KB links resolve in one sync.
    doc_entries: list[tuple[KbMirrorDoc, str, str]] = []
    path_to_note_id: dict[str, str] = {}
    for doc in payload.docs:
        source_key = _mirror_source_note_id(doc.mirror_key)
        existing = by_source_key.get(source_key)
        note_id = existing.id if existing is not None else new_uuid()
        doc_entries.append((doc, source_key, note_id))
        norm = _norm_rel_path(doc.relative_path)
        if norm:
            path_to_note_id[norm] = note_id
            path_to_note_id[norm.lower()] = note_id

    # Pass 2: upsert notes and update search index.
    category_cache: dict[str, str] = {}
    active_keys_by_cat_id: dict[str, set[str]] = {}
    for cat_name in set(payload.synced_categories) | {d.category_name for d in payload.docs}:
        cat = _report_category(db, team.id, cat_name)
        category_cache[cat_name] = cat.id
        active_keys_by_cat_id.setdefault(cat.id, set())

    created = 0
    updated = 0
    unchanged = 0
    archived = 0
    errors: list[dict[str, str]] = []

    for doc, source_key, note_id in doc_entries:
        cat_id = category_cache[doc.category_name]
        active_keys_by_cat_id[cat_id].add(source_key)
        rendered_md = _render_mirror_markdown(doc, path_to_note_id, team.id)
        try:
            content_json, _ = parse_markdown(rendered_md, posixpath.basename(doc.relative_path) or "doc.md", allow_images=False)
        except MarkdownImportError as exc:
            errors.append({"relative_path": doc.relative_path, "detail": str(exc)})
            continue

        plain_text = content_to_plain_text(content_json)
        default_tag = "知识底座-业务" if doc.kind == "business" else "知识底座-Skill"
        final_tags = list(dict.fromkeys([t.strip() for t in ["知识底座", default_tag, *doc.tags] if t and t.strip()]))[:20]

        existing = by_source_key.get(source_key)
        if existing is None:
            note = TeamNote(
                id=note_id,
                team_id=team.id,
                title=doc.title,
                content_json=content_json,
                plain_text=plain_text,
                attachment_ids=[],
                category_id=cat_id,
                tags=final_tags,
                source_type=TeamNoteSourceType.KNOWLEDGE_MIRROR,
                source_note_id=source_key,
                source_author_id=None,
                status=TeamNoteStatus.PUBLISHED,
                published_at=local_now(),
                created_by_id=actor_id,
                updated_by_id=actor_id,
            )
            db.add(note)
            db.flush()
            team_note_service._record_version(db, note, actor_id, "KB_MIRROR_SYNC")
            search_index_service.upsert_team_note(db, note)
            by_source_key[source_key] = note
            created += 1
        else:
            same = (
                existing.status == TeamNoteStatus.PUBLISHED
                and existing.title == doc.title
                and existing.category_id == cat_id
                and list(existing.tags or []) == final_tags
                and content_json_semantically_equal(existing.content_json, content_json)
            )
            if same:
                unchanged += 1
                continue
            existing.title = doc.title
            existing.content_json = content_json
            existing.plain_text = plain_text
            existing.category_id = cat_id
            existing.tags = final_tags
            existing.status = TeamNoteStatus.PUBLISHED
            existing.archived_at = None
            existing.updated_by_id = actor_id
            existing.updated_at = local_now()
            db.flush()
            team_note_service._record_version(db, existing, actor_id, "KB_MIRROR_SYNC")
            search_index_service.upsert_team_note(db, existing)
            updated += 1

    if payload.full_sync and active_keys_by_cat_id:
        for note in existing_mirrors:
            if note.status != TeamNoteStatus.PUBLISHED:
                continue
            if note.category_id not in active_keys_by_cat_id:
                continue
            if note.source_note_id not in active_keys_by_cat_id[note.category_id]:
                note.status = TeamNoteStatus.ARCHIVED
                note.archived_at = local_now()
                note.updated_by_id = actor_id
                db.flush()
                search_index_service.upsert_team_note(db, note)
                archived += 1

    return {
        "team_id": team.id,
        "team_name": team.name,
        "created": created,
        "updated": updated,
        "unchanged": unchanged,
        "archived": archived,
        "errors": errors,
    }


@router.post("/sync")
def sync_kb_mirror(
    payload: KbMirrorSyncRequest,
    db: DbSession,
    settings: CurrentSettings,
    internal_token: InternalToken = None,
) -> dict[str, object]:
    _check_bridge(settings, internal_token)
    if not payload.team_ids and not payload.all_active_teams:
        raise HTTPException(status_code=422, detail="请指定 team_ids 或设置 all_active_teams=true")

    query = select(Team).where(Team.status == TeamStatus.ACTIVE)
    if payload.team_ids and not payload.all_active_teams:
        query = query.where(Team.id.in_(payload.team_ids))
    teams = list(db.scalars(query.order_by(Team.name)))
    if not teams:
        return {"ok": True, "teams": []}

    results = [_sync_team(db, team, payload) for team in teams]
    db.commit()
    return {"ok": True, "teams": results}
