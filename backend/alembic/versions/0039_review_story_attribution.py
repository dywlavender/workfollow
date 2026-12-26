"""Add story and developer attribution fields to review ledger."""
from alembic import op
import sqlalchemy as sa

revision = "0039"
down_revision = "0038"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("review_topics", sa.Column("story_id", sa.String(length=64), nullable=True))
    op.add_column("review_topics", sa.Column("authors_json", sa.Text(), nullable=True))
    op.create_index("ix_review_topics_team_story", "review_topics", ["team_id", "story_id"], unique=False)

    op.add_column("review_runs", sa.Column("branch", sa.String(length=120), nullable=True))
    op.add_column("review_runs", sa.Column("authors_json", sa.Text(), nullable=True))

    op.add_column("review_issues", sa.Column("author_name", sa.String(length=120), nullable=True))
    op.add_column("review_issues", sa.Column("author_email", sa.String(length=200), nullable=True))
    op.add_column("review_issues", sa.Column("source_branch", sa.String(length=120), nullable=True))
    op.create_index("ix_review_issues_team_author", "review_issues", ["team_id", "author_name"], unique=False)


def downgrade():
    op.drop_index("ix_review_issues_team_author", table_name="review_issues")
    op.drop_column("review_issues", "source_branch")
    op.drop_column("review_issues", "author_email")
    op.drop_column("review_issues", "author_name")

    op.drop_column("review_runs", "authors_json")
    op.drop_column("review_runs", "branch")

    op.drop_index("ix_review_topics_team_story", table_name="review_topics")
    op.drop_column("review_topics", "authors_json")
    op.drop_column("review_topics", "story_id")
