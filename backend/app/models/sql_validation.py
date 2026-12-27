from datetime import UTC, datetime

from sqlalchemy import JSON, BigInteger, DateTime, ForeignKey, Index, String, UniqueConstraint
from sqlalchemy.orm import Mapped, mapped_column

from app.db.base import Base
from app.models.todo import new_uuid


def sql_now() -> datetime:
    return datetime.now(UTC).replace(tzinfo=None)


class SqlValidationProject(Base):
    __tablename__ = "sql_validation_projects"
    __table_args__ = (
        UniqueConstraint("team_id", "scanner_url", "git_config_id", name="uq_sql_validation_team_repository"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    team_id: Mapped[str] = mapped_column(ForeignKey("teams.id", ondelete="CASCADE"))
    scanner_url: Mapped[str] = mapped_column(String(500))
    git_config_id: Mapped[int] = mapped_column(BigInteger)
    name: Mapped[str] = mapped_column(String(120))
    default_branch: Mapped[str] = mapped_column(String(100))


class SqlValidationSchedule(Base):
    __tablename__ = "sql_validation_schedules"
    __table_args__ = (Index("ix_sql_validation_schedule_due", "enabled", "next_run_at"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    project_id: Mapped[str] = mapped_column(ForeignKey("sql_validation_projects.id", ondelete="CASCADE"), index=True)
    branch: Mapped[str] = mapped_column(String(100))
    daily_time: Mapped[str] = mapped_column(String(5))
    recipient_ids: Mapped[list[str]] = mapped_column(JSON, default=list)
    enabled: Mapped[bool] = mapped_column(default=True)
    next_run_at: Mapped[datetime | None] = mapped_column(DateTime)


class SqlValidationRun(Base):
    __tablename__ = "sql_validation_runs"
    __table_args__ = (Index("ix_sql_validation_runs_poll", "status", "next_check_at"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    project_id: Mapped[str] = mapped_column(ForeignKey("sql_validation_projects.id", ondelete="CASCADE"), index=True)
    schedule_id: Mapped[str | None] = mapped_column(ForeignKey("sql_validation_schedules.id", ondelete="SET NULL"))
    requested_by_id: Mapped[str | None] = mapped_column(ForeignKey("users.id", ondelete="SET NULL"))
    branch: Mapped[str] = mapped_column(String(100))
    status: Mapped[str] = mapped_column(String(16), default="QUEUED")
    scanner_task_id: Mapped[int | None] = mapped_column(BigInteger)
    counts: Mapped[dict[str, int]] = mapped_column(JSON, default=dict)
    error_message: Mapped[str | None] = mapped_column(String(255))
    recipient_ids: Mapped[list[str]] = mapped_column(JSON, default=list)
    report_note_id: Mapped[str | None] = mapped_column(ForeignKey("team_notes.id", ondelete="SET NULL"))
    external_count: Mapped[int] = mapped_column(default=0)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=sql_now)
    finished_at: Mapped[datetime | None] = mapped_column(DateTime)
    next_check_at: Mapped[datetime] = mapped_column(DateTime, default=sql_now)

    @property
    def scheduled(self) -> bool:
        # Deleting a plan clears the foreign key but retains its recipient snapshot.
        return self.schedule_id is not None or bool(self.recipient_ids)
