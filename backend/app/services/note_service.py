from collections.abc import Mapping, Sequence
from copy import deepcopy
from datetime import date
from pathlib import Path
import shutil
from typing import Any
from uuid import uuid4

from sqlalchemy import Text as SqlText
from sqlalchemy import and_, cast, func, or_, select, update
from sqlalchemy.exc import DatabaseError
from sqlalchemy.orm import Session, load_only

from fastapi import HTTPException

from app.core.config import Settings
from app.models.note import Attachment, Folder, Note
from app.models.resource_relation import ResourceRelation, ResourceType
from app.models.team_note import SubmissionFileAccess, TeamFileAccess
from app.models.todo import local_now
from app.schemas.note import FolderCreate, FolderUpdate, NoteCapture, NoteCreate, NoteUpdate
from app.services import search_index_service


def content_to_plain_text(content_json: Mapping[str, object] | None) -> str:
    """Extract searchable text from a TipTap JSON document."""

    if not content_json:
        return ""
    chunks: list[str] = []

    def visit(node: object) -> None:
        if not isinstance(node, Mapping):
            return
        node_type = node.get("type")
        attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
        if node_type == "text":
            value = node.get("text")
            if isinstance(value, str):
                chunks.append(value)
        elif node_type == "hardBreak":
            chunks.append("\n")
        elif node_type in {"mathInline", "mathBlock"}:
            latex = attrs.get("latex")
            if isinstance(latex, str) and latex:
                chunks.append(latex)
        elif node_type == "dateChip":
            date_val = attrs.get("date")
            if isinstance(date_val, str) and date_val:
                chunks.append(date_val)
        elif node_type == "inlineTag":
            name = attrs.get("name")
            if isinstance(name, str) and name:
                chunks.append(f"#{name}")
        elif node_type == "wikiLink":
            title = attrs.get("title")
            if isinstance(title, str) and title:
                chunks.append(title)
        elif node_type == "fileCard":
            name = attrs.get("name")
            if isinstance(name, str) and name:
                chunks.append(name)
        elif node_type == "bookmark":
            for key in ("title", "description", "href"):
                val = attrs.get(key)
                if isinstance(val, str) and val:
                    chunks.append(val)
                    chunks.append(" ")
        elif node_type == "callout":
            title = attrs.get("title")
            if isinstance(title, str) and title:
                chunks.append(title)
                chunks.append("\n")
        elif node_type == "toggle":
            label = attrs.get("label")
            if isinstance(label, str) and label:
                chunks.append(label)
                chunks.append("\n")
        children = node.get("content")
        if isinstance(children, list):
            for child in children:
                visit(child)
        if isinstance(node_type, str) and node_type in {
            "paragraph",
            "heading",
            "blockquote",
            "callout",
            "toggle",
            "codeBlock",
            "mathBlock",
            "fileCard",
            "bookmark",
            "listItem",
            "taskItem",
        }:
            chunks.append("\n")

    visit(content_json)
    lines = [line.strip() for line in "".join(chunks).splitlines()]
    return "\n".join(line for line in lines if line).strip()


def content_to_markdown(content_json: Mapping[str, object] | None) -> str:
    """Render a TipTap ProseMirror JSON document into clean, LLM-friendly Markdown."""

    if not content_json:
        return ""

    def render_inline(nodes: object) -> str:
        if not isinstance(nodes, list):
            return ""
        parts: list[str] = []
        for node in nodes:
            if not isinstance(node, Mapping):
                continue
            ntype = node.get("type")
            if ntype == "text":
                text_val = str(node.get("text") or "")
                marks = node.get("marks")
                if isinstance(marks, list):
                    for mark in marks:
                        if not isinstance(mark, Mapping):
                            continue
                        mtype = mark.get("type")
                        if mtype == "code":
                            text_val = f"`{text_val}`"
                        elif mtype == "bold":
                            text_val = f"**{text_val}**"
                        elif mtype == "italic":
                            text_val = f"*{text_val}*"
                        elif mtype == "link":
                            href = (mark.get("attrs") or {}).get("href") if isinstance(mark.get("attrs"), Mapping) else ""
                            if href:
                                text_val = f"[{text_val}]({href})"
                parts.append(text_val)
            elif ntype == "hardBreak":
                parts.append("\n")
            elif ntype == "mathInline":
                attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
                latex = str(attrs.get("latex") or "").strip()
                if latex:
                    parts.append(f"${latex}$")
            elif ntype == "dateChip":
                attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
                date_val = str(attrs.get("date") or "").strip()
                if date_val:
                    parts.append(date_val)
            elif ntype == "inlineTag":
                attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
                tag_name = str(attrs.get("name") or "").strip()
                if tag_name:
                    parts.append(f"#{tag_name}")
            elif ntype == "wikiLink":
                attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
                title = str(attrs.get("title") or "").strip()
                if title:
                    parts.append(f"[[{title}]]")
            elif ntype in {"image", "attachment", "fileAttachment"}:
                attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
                label = attrs.get("alt") or attrs.get("title") or attrs.get("fileName") or attrs.get("name") or ntype
                parts.append(f"[附件: {label}]")
            else:
                parts.append(render_inline(node.get("content")))
        return "".join(parts)

    def render_cell(cell: Mapping[str, object]) -> str:
        children = cell.get("content")
        if not isinstance(children, list):
            return ""
        pieces = [render_inline(child.get("content")).strip() for child in children if isinstance(child, Mapping)]
        return " ".join(p for p in pieces if p).replace("|", "\\|").replace("\n", " ")

    def render_blocks(nodes: object, indent: str = "") -> list[str]:
        if not isinstance(nodes, list):
            return []
        blocks: list[str] = []
        for node in nodes:
            if not isinstance(node, Mapping):
                continue
            ntype = node.get("type")
            attrs = node.get("attrs") if isinstance(node.get("attrs"), Mapping) else {}
            children = node.get("content")
            if ntype == "heading":
                level = max(1, min(6, int(attrs.get("level") or 2)))
                text_val = render_inline(children).strip()
                if text_val:
                    blocks.append(f"{indent}{'#' * level} {text_val}")
            elif ntype == "paragraph":
                text_val = render_inline(children).strip()
                if text_val:
                    blocks.append(f"{indent}{text_val}")
            elif ntype == "codeBlock":
                lang = str(attrs.get("language") or "").strip()
                raw_code = render_inline(children)
                blocks.append(f"{indent}```{lang}\n{raw_code}\n{indent}```")
            elif ntype == "blockquote":
                inner = render_blocks(children, "")
                if inner:
                    quoted = "\n".join(f"{indent}> {line}" for block in inner for line in block.splitlines())
                    blocks.append(quoted)
            elif ntype == "callout":
                kind = str(attrs.get("kind") or "note").upper()
                title = str(attrs.get("title") or "").strip()
                header = f"[!{kind}] {title}".strip()
                inner = render_blocks(children, "")
                lines_out = [f"{indent}> {header}"]
                for block in inner:
                    for line in block.splitlines():
                        lines_out.append(f"{indent}> {line}")
                blocks.append("\n".join(lines_out))
            elif ntype == "toggle":
                label = str(attrs.get("label") or "折叠内容").strip()
                inner = "\n\n".join(render_blocks(children, ""))
                blocks.append(f"{indent}<details>\n{indent}<summary>{label}</summary>\n\n{inner}\n\n{indent}</details>")
            elif ntype == "mathBlock":
                latex = str(attrs.get("latex") or "").strip()
                if latex:
                    blocks.append(f"{indent}$$\n{latex}\n{indent}$$")
            elif ntype == "columns":
                if isinstance(children, list):
                    for col in children:
                        if isinstance(col, Mapping):
                            blocks.extend(render_blocks(col.get("content"), indent))
            elif ntype == "fileCard":
                name = str(attrs.get("name") or "文件").strip()
                url = str(attrs.get("url") or "").strip()
                blocks.append(f"{indent}[{name}]({url})" if url else f"{indent}[附件: {name}]")
            elif ntype == "bookmark":
                title = str(attrs.get("title") or attrs.get("href") or "书签").strip()
                href = str(attrs.get("href") or "").strip()
                blocks.append(f"{indent}[{title}]({href})" if href else f"{indent}{title}")
            elif ntype == "horizontalRule":
                blocks.append(f"{indent}---")
            elif ntype in {"bulletList", "orderedList", "taskList"}:
                lines: list[str] = []
                if isinstance(children, list):
                    for idx, item in enumerate(children, start=1):
                        if not isinstance(item, Mapping):
                            continue
                        item_attrs = item.get("attrs") if isinstance(item.get("attrs"), Mapping) else {}
                        if ntype == "orderedList":
                            prefix = f"{idx}. "
                        elif ntype == "taskList":
                            prefix = "- [x] " if item_attrs.get("checked") else "- [ ] "
                        else:
                            prefix = "- "
                        item_blocks = render_blocks(item.get("content"), "")
                        if item_blocks:
                            first_lines = item_blocks[0].splitlines()
                            lines.append(f"{indent}{prefix}{first_lines[0]}")
                            for extra in first_lines[1:]:
                                lines.append(f"{indent}  {extra}")
                            for sub in item_blocks[1:]:
                                for sub_line in sub.splitlines():
                                    lines.append(f"{indent}  {sub_line}")
                if lines:
                    blocks.append("\n".join(lines))
            elif ntype == "table":
                rows_md: list[str] = []
                if isinstance(children, list):
                    for r_idx, row in enumerate(children):
                        if not isinstance(row, Mapping):
                            continue
                        cells = row.get("content")
                        if not isinstance(cells, list) or not cells:
                            continue
                        rendered = [render_cell(c) for c in cells if isinstance(c, Mapping)]
                        rows_md.append("| " + " | ".join(rendered) + " |")
                        if r_idx == 0:
                            rows_md.append("| " + " | ".join("---" for _ in rendered) + " |")
                if rows_md:
                    blocks.append("\n".join(f"{indent}{line}" for line in rows_md))
            elif ntype in {"image", "attachment", "fileAttachment"}:
                label = attrs.get("alt") or attrs.get("title") or attrs.get("fileName") or attrs.get("name") or ntype
                blocks.append(f"{indent}[附件: {label}]")
            elif isinstance(children, list):
                blocks.extend(render_blocks(children, indent))
        return blocks

    return "\n\n".join(render_blocks(content_json.get("content"))).strip()


def get_folder_or_404(db: Session, folder_id: str, owner_id: str | None = None) -> Folder:
    statement = select(Folder).where(Folder.id == folder_id)
    if owner_id is not None:
        statement = statement.where(Folder.owner_id == owner_id)
    folder = db.scalar(statement)
    if folder is None:
        raise HTTPException(status_code=404, detail="Folder not found")
    return folder


def _ensure_parent_is_valid(db: Session, folder_id: str | None, parent_id: str | None, owner_id: str) -> None:
    if parent_id is None:
        return
    get_folder_or_404(db, parent_id, owner_id)
    current = parent_id
    while current:
        if current == folder_id:
            raise HTTPException(status_code=422, detail="文件夹不能移动到自身或子文件夹中")
        parent = db.get(Folder, current)
        current = parent.parent_id if parent else None


def list_folders(db: Session, owner_id: str) -> list[Folder]:
    return list(
        db.scalars(
            select(Folder)
            .where(Folder.owner_id == owner_id)
            .order_by(Folder.parent_id, Folder.sort_order, Folder.created_at)
        )
    )


def create_folder(db: Session, payload: FolderCreate, owner_id: str) -> Folder:
    _ensure_parent_is_valid(db, None, payload.parent_id, owner_id)
    data = payload.model_dump()
    data["name"] = payload.name.strip()
    folder = Folder(**data, owner_id=owner_id)
    db.add(folder)
    db.commit()
    db.refresh(folder)
    return folder


def update_folder(db: Session, folder: Folder, payload: FolderUpdate) -> Folder:
    changes = payload.model_dump(exclude_unset=True)
    if "parent_id" in changes:
        _ensure_parent_is_valid(db, folder.id, changes["parent_id"], folder.owner_id)
    if "name" in changes:
        changes["name"] = (changes["name"] or "").strip()
        if not changes["name"]:
            raise HTTPException(status_code=422, detail="文件夹名称不能为空")
    for field, value in changes.items():
        setattr(folder, field, value)
    db.commit()
    db.refresh(folder)
    return folder


def delete_folder(db: Session, folder: Folder) -> None:
    has_notes = db.scalar(select(Note.id).where(Note.folder_id == folder.id, Note.deleted_at.is_(None)).limit(1))
    has_children = db.scalar(select(Folder.id).where(Folder.parent_id == folder.id).limit(1))
    if has_notes:
        raise HTTPException(status_code=409, detail="该文件夹存在笔记，请先移动笔记。")
    if has_children:
        raise HTTPException(status_code=409, detail="该文件夹存在子文件夹，请先移动子文件夹。")
    db.delete(folder)
    db.commit()


def get_note_or_404(db: Session, note_id: str, owner_id: str | None = None) -> Note:
    statement = select(Note).where(Note.id == note_id)
    if owner_id is not None:
        statement = statement.where(Note.owner_id == owner_id)
    note = db.scalar(statement)
    if note is None or note.deleted_at is not None:
        raise HTTPException(status_code=404, detail="Note not found")
    return note


def list_notes(
    db: Session,
    owner_id: str,
    folder_id: str | None = None,
    q: str | None = None,
    favorite: bool | None = None,
    unfiled: bool = False,
    limit: int = 100,
    offset: int = 0,
    summary: bool = False,
) -> list[Note]:
    statement = select(Note).where(Note.owner_id == owner_id, Note.deleted_at.is_(None))
    if summary:
        statement = statement.options(load_only(
            Note.id,
            Note.folder_id,
            Note.title,
            Note.is_favorite,
            Note.copied_from_note_id,
            Note.copied_from_team_note_id,
            Note.is_knowledge_update_draft,
            Note.copied_from_team_note_version_no,
            Note.copied_from_team_note_snapshot_hash,
            Note.created_at,
            Note.updated_at,
            Note.deleted_at,
        ))
    if folder_id:
        statement = statement.where(Note.folder_id == folder_id)
    if favorite is not None:
        statement = statement.where(Note.is_favorite.is_(favorite))
    if unfiled:
        statement = statement.where(Note.folder_id.is_(None))
    if q and q.strip():
        pattern = f"%{q.strip()}%"
        # The JSON fallback keeps notes created by older versions searchable
        # while their derived plain_text is repaired on the next save.
        statement = statement.where(
            or_(
                Note.title.like(pattern),
                Note.plain_text.like(pattern),
                cast(Note.content_json, SqlText).like(pattern),
            )
        )
    return list(db.scalars(statement.order_by(Note.updated_at.desc()).limit(limit).offset(offset)))


def count_unfiled_notes(db: Session, owner_id: str) -> int:
    return int(db.scalar(
        select(func.count(Note.id)).where(
            Note.owner_id == owner_id,
            Note.deleted_at.is_(None),
            Note.folder_id.is_(None),
        )
    ) or 0)


def navigation_counts(db: Session, owner_id: str) -> dict[str, object]:
    """Return the personal counts needed by the notes navigation."""

    active_notes = [Note.owner_id == owner_id, Note.deleted_at.is_(None)]
    total = int(db.scalar(select(func.count(Note.id)).where(*active_notes)) or 0)
    unfiled = int(db.scalar(select(func.count(Note.id)).where(*active_notes, Note.folder_id.is_(None))) or 0)
    favorites = int(db.scalar(select(func.count(Note.id)).where(*active_notes, Note.is_favorite.is_(True))) or 0)
    folder_rows = db.execute(
        select(Note.folder_id, func.count(Note.id))
        .where(*active_notes, Note.folder_id.is_not(None))
        .group_by(Note.folder_id)
    ).all()
    folders = {folder_id: int(count) for folder_id, count in folder_rows if folder_id is not None}
    return {"all": total, "unfiled": unfiled, "favorites": favorites, "folders": folders}


def create_note(db: Session, payload: NoteCreate, owner_id: str, *, commit: bool = True) -> Note:
    if payload.folder_id:
        get_folder_or_404(db, payload.folder_id, owner_id)
    data = payload.model_dump()
    data["title"] = payload.title.strip()
    if not (data.get("plain_text") or "").strip():
        data["plain_text"] = content_to_plain_text(data.get("content_json"))
    note = Note(**data, owner_id=owner_id)
    db.add(note)
    db.flush()
    # A note can be created from a template/import payload that already
    # contains task or note references. Register those edges immediately so
    # the relation graph does not depend on a later edit to trigger the first
    # Yjs projection.
    from app.services import resource_relation_service

    resource_relation_service.sync_personal_note_relations(
        db,
        note.id,
        owner_id,
        retained_task_ids=(),
        references=resource_relation_service.resource_references_in_document(note.content_json),
    )
    search_index_service.upsert_personal_note(db, note)
    if commit:
        db.commit()
        db.refresh(note)
    return note


def _plain_text_to_document(value: str) -> dict[str, Any]:
    paragraphs = []
    for line in value.splitlines() or [""]:
        paragraph: dict[str, Any] = {"type": "paragraph"}
        if line:
            paragraph["content"] = [{"type": "text", "text": line}]
        paragraphs.append(paragraph)
    return {"type": "doc", "content": paragraphs}


def capture_note(db: Session, payload: NoteCapture, owner_id: str) -> Note:
    first_line = next((line.strip() for line in payload.text.splitlines() if line.strip()), "")
    title = (payload.title or first_line or "未命名笔记").strip()[:500]
    return create_note(
        db,
        NoteCreate(
            folder_id=None,
            title=title,
            content_json=_plain_text_to_document(payload.text),
            plain_text=payload.text,
        ),
        owner_id,
    )


def _attachment_id_from_url(value: object) -> str | None:
    if not isinstance(value, str) or "/api/attachments/" not in value:
        return None
    candidate = value.rsplit("/api/attachments/", 1)[-1]
    return candidate.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0] or None


ATTACHMENT_ATTR_KEYS = ("attachmentId", "fileId", "attachment_id", "file_id", "sourceAttachmentId", "previewAttachmentId")
DIAGRAM_SOURCE_SUFFIXES = (".drawio",)


def attachment_ids_in_document(content_json: Mapping[str, object] | None) -> set[str]:
    """Return all attachment ids referenced by a note document."""

    found: set[str] = set()

    def visit(value: object) -> None:
        if isinstance(value, Mapping):
            attrs = value.get("attrs")
            if isinstance(attrs, Mapping):
                for key in ATTACHMENT_ATTR_KEYS:
                    candidate = attrs.get(key)
                    if isinstance(candidate, str) and candidate:
                        found.add(candidate)
                candidate = _attachment_id_from_url(attrs.get("src")) or _attachment_id_from_url(attrs.get("url"))
                if candidate:
                    found.add(candidate)
            children = value.get("content")
            if isinstance(children, list):
                for child in children:
                    visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)

    visit(content_json)
    return found


def embedded_rendered_attachment_ids(content_json: Mapping[str, object] | None) -> set[str]:
    """正文里会渲染内容的节点（图片、流程图）引用的附件 id。

    删除保护只覆盖这类节点：file 节点等历史形态按产品语义允许在引用中删除。
    """

    found: set[str] = set()

    def visit(value: object) -> None:
        if isinstance(value, Mapping):
            if value.get("type") in {"image", "diagramBlock", "fileCard"}:
                attrs = value.get("attrs")
                if isinstance(attrs, Mapping):
                    for key in ATTACHMENT_ATTR_KEYS:
                        candidate = attrs.get(key)
                        if isinstance(candidate, str) and candidate:
                            found.add(candidate)
                    candidate = _attachment_id_from_url(attrs.get("src")) or _attachment_id_from_url(attrs.get("url"))
                    if candidate:
                        found.add(candidate)
            children = value.get("content")
            if isinstance(children, list):
                for child in children:
                    visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)

    visit(content_json)
    return found


def _has_external_attachment_access(db: Session, attachment_id: str) -> bool:
    return bool(
        db.scalar(select(TeamFileAccess.id).where(
            TeamFileAccess.attachment_id == attachment_id
        ).limit(1))
        or db.scalar(select(SubmissionFileAccess.id).where(
            SubmissionFileAccess.attachment_id == attachment_id
        ).limit(1))
    )


def _cleanup_removed_embedded_images(
    db: Session,
    note: Note,
    next_content: Mapping[str, object] | None,
    settings: Settings,
) -> list[Path]:
    def is_cleanable(attachment: Attachment) -> bool:
        # 流程图附件成对存在：预览是图片，图源是 .drawio；两者都跟随正文引用。
        return attachment.mime_type.lower().startswith("image/") or (
            attachment.original_name.lower().endswith(DIAGRAM_SOURCE_SUFFIXES)
        )

    referenced_ids = attachment_ids_in_document(next_content)
    attachments = list(db.scalars(select(Attachment).where(Attachment.note_id == note.id)))
    paths_to_remove: list[Path] = []
    for attachment in attachments:
        if not is_cleanable(attachment) or attachment.id in referenced_ids:
            continue
        if _has_external_attachment_access(db, attachment.id):
            # The personal note no longer owns the binary, but an already
            # submitted or published collaboration snapshot still does.
            attachment.note_id = None
            continue
        paths_to_remove.append(settings.files_dir.parent.parent / attachment.file_path)
        db.delete(attachment)
    return paths_to_remove


def _rewrite_attachment_references(value: Any, id_map: Mapping[str, str]) -> Any:
    """Return a detached TipTap document whose attachment references use cloned IDs."""

    if isinstance(value, dict):
        rewritten: dict[str, Any] = {}
        for key, child in value.items():
            if key in ATTACHMENT_ATTR_KEYS and isinstance(child, str):
                rewritten[key] = id_map.get(child, child)
            elif key == "src" and isinstance(child, str) and "/api/attachments/" in child:
                updated = child
                for old_id, new_id in id_map.items():
                    updated = updated.replace(f"/api/attachments/{old_id}", f"/api/attachments/{new_id}")
                rewritten[key] = updated
            else:
                rewritten[key] = _rewrite_attachment_references(child, id_map)
        return rewritten
    if isinstance(value, list):
        return [_rewrite_attachment_references(child, id_map) for child in value]
    return deepcopy(value)


def copy_note_with_attachments(
    db: Session,
    *,
    title: str,
    content_json: dict[str, Any],
    plain_text: str,
    source_attachments: Sequence[Attachment],
    owner_id: str,
    settings: Settings,
    folder_id: str | None = None,
    copied_from_note_id: str | None = None,
    copied_from_team_note_id: str | None = None,
    is_knowledge_update_draft: bool = False,
    copied_from_team_note_version_no: int | None = None,
    copied_from_team_note_snapshot_hash: str | None = None,
) -> Note:
    """Clone a note and its files so the new personal copy has an independent lifecycle."""

    created_files: list[Path] = []
    try:
        note = Note(
            owner_id=owner_id,
            folder_id=folder_id,
            title=title.strip(),
            content_json=deepcopy(content_json),
            plain_text=plain_text,
            copied_from_note_id=copied_from_note_id,
            copied_from_team_note_id=copied_from_team_note_id,
            is_knowledge_update_draft=is_knowledge_update_draft,
            copied_from_team_note_version_no=copied_from_team_note_version_no,
            copied_from_team_note_snapshot_hash=copied_from_team_note_snapshot_hash,
        )
        db.add(note)
        db.flush()

        today = date.today()
        id_map: dict[str, str] = {}
        for source in source_attachments:
            source_path = settings.files_dir.parent.parent / source.file_path
            if not source_path.is_file():
                raise HTTPException(status_code=409, detail=f"附件“{source.original_name}”文件已丢失，无法复制")
            suffix = Path(source.storage_name).suffix or Path(source.original_name).suffix
            storage_name = f"{uuid4()}{suffix.lower()}"
            relative_path = Path("data") / "files" / f"{today.year:04d}" / f"{today.month:02d}" / storage_name
            target = settings.files_dir / f"{today.year:04d}" / f"{today.month:02d}" / storage_name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source_path, target)
            created_files.append(target)

            cloned = Attachment(
                owner_id=owner_id,
                note_id=note.id,
                original_name=source.original_name,
                storage_name=storage_name,
                mime_type=source.mime_type,
                size=source.size,
                file_path=relative_path.as_posix(),
            )
            db.add(cloned)
            db.flush()
            id_map[source.id] = cloned.id

        note.content_json = _rewrite_attachment_references(content_json, id_map)
        from app.services import resource_relation_service

        resource_relation_service.sync_personal_note_relations(
            db,
            note.id,
            owner_id,
            retained_task_ids=(),
            references=resource_relation_service.resource_references_in_document(note.content_json),
        )
        search_index_service.upsert_personal_note(db, note)
        db.commit()
        db.refresh(note)
        return note
    except Exception:
        db.rollback()
        for target in created_files:
            target.unlink(missing_ok=True)
        raise


def update_note(
    db: Session,
    note: Note,
    payload: NoteUpdate,
    settings: Settings,
    *,
    _fts_recovery_attempted: bool = False,
) -> Note:
    changes = payload.model_dump(exclude_unset=True)
    if "folder_id" in changes and changes["folder_id"]:
        get_folder_or_404(db, changes["folder_id"], note.owner_id)
    if "title" in changes:
        changes["title"] = (changes["title"] or "").strip()
        if not changes["title"]:
            raise HTTPException(status_code=422, detail="笔记标题不能为空")
    if "content_json" in changes and not (changes.get("plain_text") or "").strip():
        changes["plain_text"] = content_to_plain_text(changes["content_json"])
    for field, value in changes.items():
        setattr(note, field, value)
    paths_to_remove: list[Path] = []
    if "content_json" in changes:
        from app.services import resource_relation_service
        from app.models.resource_relation import ResourceType

        referenced_attachment_ids = attachment_ids_in_document(changes["content_json"])
        has_cleanable_attachments = db.scalar(select(Attachment.id).where(
            Attachment.note_id == note.id,
            Attachment.mime_type.ilike("image/%")
            | Attachment.original_name.ilike("%" + DIAGRAM_SOURCE_SUFFIXES[0]),
        ).limit(1)) is not None
        if referenced_attachment_ids or has_cleanable_attachments:
            paths_to_remove = _cleanup_removed_embedded_images(
                db,
                note,
                changes["content_json"],
                settings,
            )

        document_references = resource_relation_service.resource_references_in_document(
            changes["content_json"]
        )
        retained_task_ids = {
            target_id
            for target_type, target_id, _block_id in document_references
            if target_type == ResourceType.TASK
        }
        # Always reconcile when the document changes. A note can contain only
        # note-to-note references; gating this call on task relations would
        # leave those outgoing edges alive after the user removes the link.
        resource_relation_service.sync_personal_note_relations(
            db,
            note.id,
            note.owner_id,
            retained_task_ids,
            document_references,
        )
    search_index_service.upsert_personal_note(db, note)
    try:
        db.commit()
    except DatabaseError as error:
        if _fts_recovery_attempted or not search_index_service.recover_fts_after_error(db, error):
            raise
        refreshed = db.get(Note, note.id)
        if refreshed is None:
            raise
        # The failed transaction was rolled back in the recovery helper. Run
        # the complete projection again so attachment/relation bookkeeping is
        # not accidentally skipped while only the FTS trigger is repaired.
        return update_note(
            db,
            refreshed,
            payload,
            settings,
            _fts_recovery_attempted=True,
        )
    for path in paths_to_remove:
        path.unlink(missing_ok=True)
    db.refresh(note)
    return note


def soft_delete_note(db: Session, note: Note) -> None:
    deleted_at = local_now()
    note.deleted_at = deleted_at
    # A deleted note is no longer a valid source or target in the resource
    # graph.  Keep the relation rows for audit/history, but retire them in the
    # same transaction so task source lists and backlinks cannot retain a
    # dangling edge after the note disappears from the user's view.
    db.execute(update(ResourceRelation).where(
        ResourceRelation.deleted_at.is_(None),
        or_(
            and_(
                ResourceRelation.source_type == ResourceType.PERSONAL_NOTE,
                ResourceRelation.source_id == note.id,
            ),
            and_(
                ResourceRelation.target_type == ResourceType.PERSONAL_NOTE,
                ResourceRelation.target_id == note.id,
            ),
        ),
    ).values(deleted_at=deleted_at))
    search_index_service.remove_source(db, search_index_service.PERSONAL_SOURCE, note.id)
    db.commit()
