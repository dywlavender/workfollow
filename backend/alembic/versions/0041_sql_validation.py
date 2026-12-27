"""Store team SQL validation bindings, schedules and runs."""

import sqlalchemy as sa
from alembic import op

revision = "0041"
down_revision = "0040"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table(
        "sql_validation_projects",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("team_id", sa.String(36), sa.ForeignKey("teams.id", ondelete="CASCADE"), nullable=False),
        sa.Column("scanner_url", sa.String(500), nullable=False),
        sa.Column("git_config_id", sa.BigInteger(), nullable=False),
        sa.Column("name", sa.String(120), nullable=False),
        sa.Column("default_branch", sa.String(100), nullable=False),
        sa.UniqueConstraint("team_id", "scanner_url", "git_config_id", name="uq_sql_validation_team_repository"),
    )
    op.create_table(
        "sql_validation_schedules",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("project_id", sa.String(36), sa.ForeignKey("sql_validation_projects.id", ondelete="CASCADE"), nullable=False),
        sa.Column("branch", sa.String(100), nullable=False),
        sa.Column("daily_time", sa.String(5), nullable=False),
        sa.Column("recipient_ids", sa.JSON(), nullable=False),
        sa.Column("enabled", sa.Boolean(), nullable=False),
        sa.Column("next_run_at", sa.DateTime(), nullable=True),
    )
    op.create_index("ix_sql_validation_schedules_project_id", "sql_validation_schedules", ["project_id"])
    op.create_index("ix_sql_validation_schedule_due", "sql_validation_schedules", ["enabled", "next_run_at"])
    op.create_table(
        "sql_validation_runs",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("project_id", sa.String(36), sa.ForeignKey("sql_validation_projects.id", ondelete="CASCADE"), nullable=False),
        sa.Column("schedule_id", sa.String(36), sa.ForeignKey("sql_validation_schedules.id", ondelete="SET NULL"), nullable=True),
        sa.Column("requested_by_id", sa.String(36), sa.ForeignKey("users.id", ondelete="SET NULL"), nullable=True),
        sa.Column("branch", sa.String(100), nullable=False),
        sa.Column("status", sa.String(16), nullable=False),
        sa.Column("scanner_task_id", sa.BigInteger(), nullable=True),
        sa.Column("counts", sa.JSON(), nullable=False),
        sa.Column("error_message", sa.String(255), nullable=True),
        sa.Column("recipient_ids", sa.JSON(), nullable=False),
        sa.Column("report_note_id", sa.String(36), sa.ForeignKey("team_notes.id", ondelete="SET NULL"), nullable=True),
        sa.Column("external_count", sa.Integer(), nullable=False),
        sa.Column("created_at", sa.DateTime(), nullable=False),
        sa.Column("finished_at", sa.DateTime(), nullable=True),
        sa.Column("next_check_at", sa.DateTime(), nullable=False),
    )
    op.create_index("ix_sql_validation_runs_project_id", "sql_validation_runs", ["project_id"])
    op.create_index("ix_sql_validation_runs_poll", "sql_validation_runs", ["status", "next_check_at"])


def downgrade():
    op.drop_table("sql_validation_runs")
    op.drop_table("sql_validation_schedules")
    op.drop_table("sql_validation_projects")
