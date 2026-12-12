"""Separate access to logs and databases within a team environment."""

from alembic import op
import sqlalchemy as sa

revision = "0037"
down_revision = "0036"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for name in ("allow_logs", "allow_database"):
        op.add_column("dsh_team_environment_grants", sa.Column(name, sa.Boolean(), server_default=sa.false(), nullable=False))


def downgrade() -> None:
    with op.batch_alter_table("dsh_team_environment_grants") as table:
        table.drop_column("allow_database")
        table.drop_column("allow_logs")
