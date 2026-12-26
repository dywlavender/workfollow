from sqlalchemy import Column, DateTime, ForeignKey, Index, Integer, String, Text, UniqueConstraint
from app.db.base import Base
from app.models.todo import local_now, new_uuid


def ref(table, optional=False):
    return Column(String(36), ForeignKey(table + ".id", ondelete="SET NULL" if optional else "CASCADE"), nullable=optional)


class LedgerRow:
    id = Column(String(36), primary_key=True, default=new_uuid)
    team_id = ref("teams")
    review_type = Column(String(16), nullable=False)
    created_at = Column(DateTime, nullable=False, default=local_now)


class ReviewTopic(LedgerRow, Base):
    __tablename__ = "review_topics"
    __table_args__ = (
        UniqueConstraint("team_id", "topic_key"),
        Index("ix_review_topics_team_story", "team_id", "story_id"),
    )
    topic_key = Column(String(200), nullable=False)
    title = Column(String(200), nullable=False)
    story_id = Column(String(64))
    env_code = Column(String(32))
    branch = Column(String(120))
    authors_json = Column(Text)
    run_count = Column(Integer, nullable=False, default=0)
    latest_run_at = Column(DateTime, nullable=False)


class ReviewRun(LedgerRow, Base):
    __tablename__ = "review_runs"
    __table_args__ = (
        UniqueConstraint("team_id", "source", "idempotency_key"),
        UniqueConstraint("topic_id", "round_no"),
        Index("ix_review_runs_team_created", "team_id", "created_at"),
    )
    topic_id = ref("review_topics")
    source = Column(String(24), nullable=False)
    round_no = Column(Integer, nullable=False)
    branch = Column(String(120))
    authors_json = Column(Text)
    idempotency_key = Column(String(160), nullable=False)
    base_commit = Column(String(128))
    head_commit = Column(String(128))
    changed_files_json = Column(Text)
    summary = Column(String(300), nullable=False)
    team_note_id = ref("team_notes", True)
    created_by = ref("users", True)
    new_issue_count = Column(Integer, default=0, nullable=False)
    persisted_issue_count = Column(Integer, default=0, nullable=False)
    resolved_issue_count = Column(Integer, default=0, nullable=False)
    open_question_count = Column(Integer, default=0, nullable=False)


class ReviewIssue(LedgerRow, Base):
    __tablename__ = "review_issues"
    __table_args__ = (
        Index("ix_review_issues_topic_status", "topic_id", "status"),
        Index("ix_review_issues_team_created", "team_id", "created_at"),
        Index("ix_review_issues_team_author", "team_id", "author_name"),
    )
    topic_id = ref("review_topics")
    item_kind = Column(String(16), nullable=False)
    fingerprint = Column(String(64), nullable=False)
    title = Column(String(200), nullable=False)
    category = Column(String(32), nullable=False)
    severity = Column(String(8), nullable=False)
    location = Column(String(255), nullable=False)
    file_path = Column(String(255))
    author_name = Column(String(120))
    author_email = Column(String(200))
    source_branch = Column(String(120))
    trigger_text = Column(Text, nullable=False)
    mechanism_text = Column(Text, nullable=False)
    impact_text = Column(Text, nullable=False)
    suggestion_text = Column(Text, nullable=False)
    status = Column(String(24), nullable=False, default="PENDING")
    decision_reason = Column(String(32))
    decision_note = Column(String(300))
    decided_by = ref("users", True)
    decided_at = Column(DateTime)
    first_run_id = ref("review_runs")
    last_seen_run_id = ref("review_runs")
    resolved_run_id = ref("review_runs", True)
    seen_rounds = Column(Integer, nullable=False, default=1)


class ReviewIssueOccurrence(Base):
    __tablename__ = "review_issue_occurrences"
    run_id = Column(ForeignKey("review_runs.id", ondelete="CASCADE"), primary_key=True)
    issue_id = Column(ForeignKey("review_issues.id", ondelete="CASCADE"), primary_key=True)
    status_in_run = Column(String(16), nullable=False)
