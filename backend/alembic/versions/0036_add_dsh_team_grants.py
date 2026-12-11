"""Add team environment grants for DeepSeek Harness Web proxy."""

from alembic import op
import sqlalchemy as sa


revision = "0036"
down_revision = "0035"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "dsh_team_environment_grants",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("team_id", sa.String(36), sa.ForeignKey("teams.id", ondelete="CASCADE"), nullable=False),
        sa.Column("env_code", sa.String(32), nullable=False),
        sa.Column("created_by", sa.String(36), sa.ForeignKey("users.id", ondelete="SET NULL"), nullable=True),
        sa.Column("created_at", sa.DateTime(), nullable=False),
        sa.UniqueConstraint("team_id", "env_code", name="uq_dsh_team_env_grant"),
    )
    op.create_index("ix_dsh_team_env_grants_team_id", "dsh_team_environment_grants", ["team_id"])


def downgrade() -> None:
    op.drop_index("ix_dsh_team_env_grants_team_id", table_name="dsh_team_environment_grants")
    op.drop_table("dsh_team_environment_grants")
