"""Add decision_reason column to review_issues for convention extraction."""
from alembic import op
import sqlalchemy as sa

revision = "0040"
down_revision = "0039"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("review_issues", sa.Column("decision_reason", sa.String(length=32), nullable=True))


def downgrade():
    op.drop_column("review_issues", "decision_reason")
