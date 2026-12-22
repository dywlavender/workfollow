"""Team review ledger."""
from alembic import op
import sqlalchemy as sa

revision = "0038"
down_revision = "0037"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table('review_topics',
    sa.Column('topic_key', sa.String(length=200), nullable=False),
    sa.Column('title', sa.String(length=200), nullable=False),
    sa.Column('env_code', sa.String(length=32), nullable=True),
    sa.Column('branch', sa.String(length=120), nullable=True),
    sa.Column('run_count', sa.Integer(), nullable=False),
    sa.Column('latest_run_at', sa.DateTime(), nullable=False),
    sa.Column('id', sa.String(length=36), nullable=False),
    sa.Column('team_id', sa.String(length=36), nullable=False),
    sa.Column('review_type', sa.String(length=16), nullable=False),
    sa.Column('created_at', sa.DateTime(), nullable=False),
    sa.ForeignKeyConstraint(['team_id'], ['teams.id'], ondelete='CASCADE'),
    sa.PrimaryKeyConstraint('id'),
    sa.UniqueConstraint('team_id', 'topic_key')
    )
    op.create_table('review_runs',
    sa.Column('topic_id', sa.String(length=36), nullable=False),
    sa.Column('source', sa.String(length=24), nullable=False),
    sa.Column('round_no', sa.Integer(), nullable=False),
    sa.Column('idempotency_key', sa.String(length=160), nullable=False),
    sa.Column('base_commit', sa.String(length=128), nullable=True),
    sa.Column('head_commit', sa.String(length=128), nullable=True),
    sa.Column('changed_files_json', sa.Text(), nullable=True),
    sa.Column('summary', sa.String(length=300), nullable=False),
    sa.Column('team_note_id', sa.String(length=36), nullable=True),
    sa.Column('created_by', sa.String(length=36), nullable=True),
    sa.Column('new_issue_count', sa.Integer(), nullable=False),
    sa.Column('persisted_issue_count', sa.Integer(), nullable=False),
    sa.Column('resolved_issue_count', sa.Integer(), nullable=False),
    sa.Column('open_question_count', sa.Integer(), nullable=False),
    sa.Column('id', sa.String(length=36), nullable=False),
    sa.Column('team_id', sa.String(length=36), nullable=False),
    sa.Column('review_type', sa.String(length=16), nullable=False),
    sa.Column('created_at', sa.DateTime(), nullable=False),
    sa.ForeignKeyConstraint(['created_by'], ['users.id'], ondelete='SET NULL'),
    sa.ForeignKeyConstraint(['team_id'], ['teams.id'], ondelete='CASCADE'),
    sa.ForeignKeyConstraint(['team_note_id'], ['team_notes.id'], ondelete='SET NULL'),
    sa.ForeignKeyConstraint(['topic_id'], ['review_topics.id'], ondelete='CASCADE'),
    sa.PrimaryKeyConstraint('id'),
    sa.UniqueConstraint('team_id', 'source', 'idempotency_key'),
    sa.UniqueConstraint('topic_id', 'round_no')
    )
    op.create_index('ix_review_runs_team_created', 'review_runs', ['team_id', 'created_at'], unique=False)
    op.create_table('review_issues',
    sa.Column('topic_id', sa.String(length=36), nullable=False),
    sa.Column('item_kind', sa.String(length=16), nullable=False),
    sa.Column('fingerprint', sa.String(length=64), nullable=False),
    sa.Column('title', sa.String(length=200), nullable=False),
    sa.Column('category', sa.String(length=32), nullable=False),
    sa.Column('severity', sa.String(length=8), nullable=False),
    sa.Column('location', sa.String(length=255), nullable=False),
    sa.Column('file_path', sa.String(length=255), nullable=True),
    sa.Column('trigger_text', sa.Text(), nullable=False),
    sa.Column('mechanism_text', sa.Text(), nullable=False),
    sa.Column('impact_text', sa.Text(), nullable=False),
    sa.Column('suggestion_text', sa.Text(), nullable=False),
    sa.Column('status', sa.String(length=24), nullable=False),
    sa.Column('decision_note', sa.String(length=300), nullable=True),
    sa.Column('decided_by', sa.String(length=36), nullable=True),
    sa.Column('decided_at', sa.DateTime(), nullable=True),
    sa.Column('first_run_id', sa.String(length=36), nullable=False),
    sa.Column('last_seen_run_id', sa.String(length=36), nullable=False),
    sa.Column('resolved_run_id', sa.String(length=36), nullable=True),
    sa.Column('seen_rounds', sa.Integer(), nullable=False),
    sa.Column('id', sa.String(length=36), nullable=False),
    sa.Column('team_id', sa.String(length=36), nullable=False),
    sa.Column('review_type', sa.String(length=16), nullable=False),
    sa.Column('created_at', sa.DateTime(), nullable=False),
    sa.ForeignKeyConstraint(['decided_by'], ['users.id'], ondelete='SET NULL'),
    sa.ForeignKeyConstraint(['first_run_id'], ['review_runs.id'], ondelete='CASCADE'),
    sa.ForeignKeyConstraint(['last_seen_run_id'], ['review_runs.id'], ondelete='CASCADE'),
    sa.ForeignKeyConstraint(['resolved_run_id'], ['review_runs.id'], ondelete='SET NULL'),
    sa.ForeignKeyConstraint(['team_id'], ['teams.id'], ondelete='CASCADE'),
    sa.ForeignKeyConstraint(['topic_id'], ['review_topics.id'], ondelete='CASCADE'),
    sa.PrimaryKeyConstraint('id')
    )
    op.create_index('ix_review_issues_team_created', 'review_issues', ['team_id', 'created_at'], unique=False)
    op.create_index('ix_review_issues_topic_status', 'review_issues', ['topic_id', 'status'], unique=False)
    op.create_table('review_issue_occurrences',
    sa.Column('run_id', sa.String(length=36), nullable=False),
    sa.Column('issue_id', sa.String(length=36), nullable=False),
    sa.Column('status_in_run', sa.String(length=16), nullable=False),
    sa.ForeignKeyConstraint(['issue_id'], ['review_issues.id'], ondelete='CASCADE'),
    sa.ForeignKeyConstraint(['run_id'], ['review_runs.id'], ondelete='CASCADE'),
    sa.PrimaryKeyConstraint('run_id', 'issue_id')
    )


def downgrade():
    op.drop_table("review_issue_occurrences")
    op.drop_table("review_issues")
    op.drop_table("review_runs")
    op.drop_table("review_topics")
