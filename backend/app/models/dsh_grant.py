from __future__ import annotations

from datetime import datetime

from sqlalchemy import Boolean, DateTime, false, ForeignKey, String, UniqueConstraint
from sqlalchemy.orm import Mapped, mapped_column

from app.db.base import Base
from app.models.todo import local_now, new_uuid


class DshTeamEnvironmentGrant(Base):
    __tablename__ = "dsh_team_environment_grants"
    __table_args__ = (
        UniqueConstraint("team_id", "env_code", name="uq_dsh_team_env_grant"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    team_id: Mapped[str] = mapped_column(
        ForeignKey("teams.id", ondelete="CASCADE"), nullable=False, index=True,
    )
    env_code: Mapped[str] = mapped_column(String(32), nullable=False)
    allow_logs: Mapped[bool] = mapped_column(Boolean, default=False, server_default=false(), nullable=False)
    allow_database: Mapped[bool] = mapped_column(Boolean, default=False, server_default=false(), nullable=False)
    created_by: Mapped[str | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL"), nullable=True,
    )
    created_at: Mapped[datetime] = mapped_column(DateTime, default=local_now, nullable=False)
