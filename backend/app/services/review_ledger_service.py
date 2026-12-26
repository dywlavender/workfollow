"""Shared ingestion for bridge reports and authenticated manual reviews."""
import hashlib
import json
import re
from types import SimpleNamespace
import unicodedata
from typing import Annotated, Literal

from fastapi import HTTPException
from pydantic import AliasChoices, BaseModel, ConfigDict, Field, StringConstraints
from sqlalchemy import select

from app.models.review_ledger import ReviewIssue as Issue, ReviewIssueOccurrence as Occurrence, ReviewRun as Run, ReviewTopic as Topic
from app.models.todo import local_now

PathText = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=255)]
Short = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=200)]
STORY_ID_RE = re.compile(r"(?:^|[^A-Za-z0-9_])(DEV-[A-Za-z0-9][A-Za-z0-9._-]{0,59})(?=$|[^A-Za-z0-9._-])", re.I)


def extract_story_id(text: str | None) -> str | None:
    if not text:
        return None
    match = STORY_ID_RE.search(text.strip())
    return ("DEV-" + match.group(1)[4:]) if match else None


def parse_authors(raw: str | None) -> list[str]:
    if not raw:
        return []
    try:
        loaded = json.loads(raw)
        if isinstance(loaded, list):
            return [str(x).strip() for x in loaded if str(x).strip()]
    except (ValueError, TypeError):
        pass
    return []


def merge_authors(*groups) -> list[str]:
    seen = set()
    result = []
    for group in groups:
        for item in group or []:
            clean = str(item or "").strip()
            if not clean:
                continue
            key = clean.lower()
            if key not in seen:
                seen.add(key)
                result.append(clean[:120])
                if len(result) >= 50:
                    return result
    return result


class Question(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True, str_max_length=4000)
    title: Short
    location: PathText
    severity: Literal["P0", "P1", "P2"] = "P2"
    category: str = Field(default="其他", min_length=1, max_length=32)
    trigger_text: str = Field("", validation_alias=AliasChoices("trigger_text", "trigger"))
    mechanism_text: str = Field("", validation_alias=AliasChoices("mechanism_text", "mechanism"))
    impact_text: str = Field("", validation_alias=AliasChoices("impact_text", "impact"))
    suggestion_text: str = Field("", validation_alias=AliasChoices("suggestion_text", "suggestion", "fix"))
    author_name: str | None = Field(None, max_length=120)
    author_email: str | None = Field(None, max_length=200)
    source_branch: str | None = Field(None, max_length=120)


class Finding(Question):
    trigger_text: str = Field(min_length=1, validation_alias=AliasChoices("trigger_text", "trigger"))
    mechanism_text: str = Field(min_length=1, validation_alias=AliasChoices("mechanism_text", "mechanism"))
    impact_text: str = Field(min_length=1, validation_alias=AliasChoices("impact_text", "impact"))


class StoryReviewBatch(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    story_id: str | None = Field(None, max_length=64)
    source_branch: str | None = Field(None, max_length=120)
    authors: list[Short] = Field(default_factory=list, max_length=50)
    summary: str | None = Field(None, max_length=300)
    changed_files: list[PathText] = Field(default_factory=list, max_length=10000)
    findings: list[Finding] | None = Field(None, max_length=500)
    open_questions: list[Question] | None = Field(None, max_length=500)


class StructuredReview(BaseModel):
    findings: list[Finding] | None = Field(None, max_length=500)
    open_questions: list[Question] | None = Field(None, max_length=500)
    changed_files: list[PathText] = Field(default_factory=list, max_length=10000)
    repo: str = Field(default="all", min_length=1, max_length=120, pattern=r"^[^:]+$")
    story_id: str | None = Field(None, max_length=64)
    authors: list[Short] = Field(default_factory=list, max_length=50)
    story_reviews: list[StoryReviewBatch] | None = Field(None, max_length=100)


class Submission(StructuredReview):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    title: Short
    summary: str = Field(min_length=1, max_length=300)
    review_type: Literal["CODE", "DESIGN"]
    doc_slug: Short | None = Field(None, validation_alias=AliasChoices("doc_slug", "req_id"))
    env_code: str | None = Field(None, max_length=32, pattern=r"^[\w-]+$")
    branch: str | None = Field(None, min_length=1, max_length=120, pattern=r"^[^:]+$")
    idempotency_key: str = Field(min_length=1, max_length=160)
    base_commit: str | None = Field(None, max_length=128)
    head_commit: str | None = Field(None, max_length=128)


def normalize(path):
    return path.strip().replace("\\", "/").removeprefix("./")


def anchor(location):
    return re.sub(r":L?\d+(?:-L?\d+)?$", "", normalize(location), flags=re.I)


# Port of evals/consensus-review.mjs agreement. Chinese word bigrams avoid a Node dependency.
NEG = re.compile(r"\b(no|not|never|without|cannot|missing|absent|disabled?|denied|fails?|unless|skips?)\b|n't\b|!=|不|未|没有|无法|无效|无须|缺少|缺失|拒绝|禁用|停用|关闭|失败|跳过|绕过")
COND = re.compile(r"\b([a-z_][a-z0-9_]*)\s*(===?|!==?|>=|<=|>|<)\s*([a-z0-9_.+-]+)", re.ASCII)


def terms(text):
    result = set()
    for token in re.findall(r"[a-z_][a-z0-9_]*|\d+(?:\.\d+)?|[\u3400-\u9fff]+", text):
        if token[0] >= "\u3400" and len(token) > 1:
            result.update(token[i:i+2] for i in range(len(token)-1))
        elif token not in {"a", "an", "the", "is", "to", "of", "and", "in", "on", "时", "的"}:
            result.add(token)
    return result


def dice(a, b):
    x, y = terms(a), terms(b)
    return 2 * len(x & y) / max(1, len(x) + len(y))


def similarity(a, b):
    a, b = (unicodedata.normalize("NFKC", s).lower() for s in (a, b))
    if a == b:
        return 1 if a else 0
    def conditions(s):
        out = {}
        for var, op, val in COND.findall(s):
            out.setdefault(var, set()).add(({"==": "=", "===": "=", "!==": "!="}.get(op, op), val))
        return out
    x, y = conditions(a), conditions(b)
    if any(x[k] != y[k] for k in x.keys() & y.keys()):
        return -1
    if bool(NEG.search(a)) != bool(NEG.search(b)) and dice(NEG.sub("", a), NEG.sub("", b)) >= .72:
        return -1
    def polarity(s):
        return int(bool(re.search(r"twice|duplicat|repeat|double|重复|两次|多记|多算|双倍", s))) - int(bool(
            re.search(r"lose|lost|drop|omit|skip|丢失|漏掉|遗漏|少记|少算|清空", s)))
    return -1 if polarity(a) * polarity(b) < 0 else dice(a, b)


def agreement(a, b):
    def evidence(i):
        return [i.trigger_text, i.mechanism_text, i.impact_text]
    sims = [similarity(x, y) for x, y in zip(evidence(a), evidence(b))]
    combined = similarity(*(" ".join([i.title, *evidence(i)]) for i in (a, b)))
    lines = [re.search(r":L?(\d+)$", i.location) for i in (a, b)]
    near = all(lines) and abs(int(lines[0][1]) - int(lines[1][1])) <= 5
    if (sims[0] >= .25 and min(sims) >= .22 and combined >= .30) or (near and min(sims) >= .20 and combined >= .25):
        return combined + sum(sims)/3
    return 0


def add_issue(db, run, item, kind):
    key = anchor(item.location)
    issue = Issue(**item.model_dump(), item_kind=kind, team_id=run.team_id, topic_id=run.topic_id,
                  review_type=run.review_type, file_path=key.split("#")[0] if run.review_type == "CODE" else None,
                  fingerprint=(key[-32:] + "|" + item.mechanism_text[:31]), first_run_id=run.id, last_seen_run_id=run.id)
    db.add(issue)
    db.flush()
    db.add(Occurrence(run_id=run.id, issue_id=issue.id, status_in_run="NEW"))
    return issue


def ingest(db, team_id, data, source, actor=None, note_id=None):
    # Caller holds the team write lock. Idempotency is per team, including fan-out.
    kind = getattr(data, "review_type", "CODE")
    story_id = None
    if kind == "CODE":
        if not data.env_code or not data.branch or len(data.branch) > 120 or ":" in data.branch:
            raise HTTPException(422, "请填写有效环境与分支")
        raw_story = getattr(data, "story_id", None)
        story_id = extract_story_id(raw_story) if raw_story else extract_story_id(data.branch)
        if story_id:
            key = f"code:{data.env_code}:story:{story_id}" + ("" if data.repo == "all" else f":{data.repo}")
        else:
            key = f"code:{data.env_code}:{data.branch}:{data.repo}"
    else:
        if not data.doc_slug:
            raise HTTPException(422, "请填写固定文档标识或需求号")
        key = "design:" + data.doc_slug
    if len(key) > 200 or (data.findings is None and data.open_questions is None):
        raise HTTPException(422, "主题标识过长或缺少结构化评审结果")
    previous = db.scalar(select(Run).filter_by(team_id=team_id, source=source, idempotency_key=data.idempotency_key))
    if previous:
        if previous.created_by != actor or db.get(Topic, previous.topic_id).topic_key != key:
            raise HTTPException(409, "本次提交标识已使用")
        return previous
    topic = db.scalar(select(Topic).filter_by(team_id=team_id, topic_key=key))
    if not topic:
        topic = Topic(team_id=team_id, review_type=kind, topic_key=key, run_count=0)
        db.add(topic)
    run_authors = merge_authors(
        getattr(data, "authors", None),
        [i.author_name for i in (data.findings or []) if i.author_name],
        [i.author_name for i in (data.open_questions or []) if i.author_name],
    )
    topic.story_id = story_id
    topic.env_code = data.env_code if kind == "CODE" else None
    topic.branch = data.branch if kind == "CODE" else None
    if kind == "DESIGN":
        topic.title = data.title
    elif story_id:
        topic.title = f"{story_id}" + (f" · {data.repo}" if data.repo != "all" else "")
    else:
        topic.title = f"{data.env_code}@{data.branch}" + (f" · {data.repo}" if data.repo != "all" else "")
    merged_topic_authors = merge_authors(parse_authors(topic.authors_json), run_authors)
    if merged_topic_authors:
        topic.authors_json = json.dumps(merged_topic_authors, ensure_ascii=False)
    topic.run_count += 1
    topic.latest_run_at = local_now()
    db.flush()
    files = {normalize(p) for p in data.changed_files}
    run = Run(team_id=team_id, topic_id=topic.id, review_type=kind, source=source, round_no=topic.run_count,
              branch=data.branch if kind == "CODE" else None,
              authors_json=json.dumps(run_authors, ensure_ascii=False) if run_authors else None,
              summary=data.summary, team_note_id=note_id, created_by=actor, idempotency_key=data.idempotency_key,
              base_commit=data.base_commit, head_commit=data.head_commit, changed_files_json=json.dumps(sorted(files)))
    db.add(run)
    db.flush()
    candidates = {}
    for issue in db.scalars(select(Issue).filter_by(topic_id=topic.id, item_kind="FINDING").with_for_update()):
        candidates.setdefault(anchor(issue.location), []).append(issue)
    for item in data.findings or []:
        group = candidates.setdefault(anchor(item.location), [])
        score, match = max(((agreement(i, item), i) for i in group), key=lambda pair: pair[0], default=(0, None))
        if not score:
            group.append(add_issue(db, run, item, "FINDING"))
            run.new_issue_count += 1
        elif match.last_seen_run_id != run.id:
            match.seen_rounds += 1
            match.last_seen_run_id = run.id
            if not match.author_name and item.author_name:
                match.author_name = item.author_name
                match.author_email = item.author_email or match.author_email
            if not match.source_branch and item.source_branch:
                match.source_branch = item.source_branch
            if match.status == "AUTO_FIXED":
                match.status, match.resolved_run_id, match.decided_at = "PENDING", None, None
            run.persisted_issue_count += 1
            db.add(Occurrence(issue_id=match.id, run_id=run.id, status_in_run="PERSISTED"))
    if kind == "CODE" and data.findings is not None:
        for group in candidates.values():
            for issue in group:
                if issue.last_seen_run_id != run.id and issue.status == "PENDING" and issue.file_path in files:
                    issue.status, issue.resolved_run_id, issue.decided_at = "AUTO_FIXED", run.id, local_now()
                    db.add(Occurrence(issue_id=issue.id, run_id=run.id, status_in_run="AUTO_RESOLVED"))
                    run.resolved_issue_count += 1
    for item in data.open_questions or []:
        add_issue(db, run, item, "OPEN_QUESTION")
        run.open_question_count += 1
    db.flush()
    return run


def _sub_idempotency_key(base_key: str, suffix: str) -> str:
    candidate = f"{base_key}:s:{suffix}"
    if len(candidate) <= 160:
        return candidate
    digest = hashlib.sha256(candidate.encode("utf-8")).hexdigest()[:16]
    return f"{base_key[:140]}:s:{digest}"


def ingest_report(db, team_id, payload, source, actor=None, note_id=None):
    if payload.story_reviews:
        runs = []
        seen_keys = set()
        for idx, batch in enumerate(payload.story_reviews):
            if batch.findings is None and batch.open_questions is None:
                continue
            story_id = extract_story_id(batch.story_id) if batch.story_id else None
            suffix = story_id or "unattributed"
            if suffix in seen_keys:
                suffix = f"{suffix}:{idx}"
            seen_keys.add(suffix)
            sub = SimpleNamespace(
                review_type="CODE",
                env_code=payload.env_code,
                branch=payload.branch,
                repo=payload.repo,
                story_id=story_id,
                authors=batch.authors,
                title=payload.title,
                summary=(batch.summary or payload.summary)[:300],
                base_commit=payload.base_commit,
                head_commit=payload.head_commit,
                changed_files=batch.changed_files,
                findings=batch.findings,
                open_questions=batch.open_questions,
                idempotency_key=_sub_idempotency_key(payload.idempotency_key, suffix),
            )
            runs.append(ingest(db, team_id, sub, source, actor=actor, note_id=note_id))
        return runs
    if payload.findings is not None or payload.open_questions is not None:
        return [ingest(db, team_id, payload, source, actor=actor, note_id=note_id)]
    return []


def metrics(rows):
    defects = [i for i in rows if i.item_kind == "FINDING"]
    questions = [i for i in rows if i.item_kind == "OPEN_QUESTION"]
    adopted = sum(i.status in ("ADOPTED", "AUTO_FIXED") for i in defects)
    decided = sum(i.status != "PENDING" for i in defects)
    false = sum(i.status == "FALSE_POSITIVE" for i in defects)
    total = len(defects)
    closed = sum(i.status != "PENDING" for i in questions)
    return dict(all_total=total, decided_total=decided, adopted_total=adopted, pending=total-decided,
                false_positive_total=false, effective_rate=adopted/decided if decided else None,
                all_rate=adopted/total if total else None, false_rate=false/decided if decided else None,
                coverage=decided/total if total else None, questions=len(questions), closed=closed,
                question_rate=closed/len(questions) if questions else None,
                missed=len(rows)-total-len(questions))


def breakdown(rows, key):
    groups = {}
    for item in rows:
        groups.setdefault(key(item), []).append(item)
    return [dict(label=k, **metrics(v)) for k, v in sorted(groups.items())]
