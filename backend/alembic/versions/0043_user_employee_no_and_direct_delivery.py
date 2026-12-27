"""Add users.employee_no for external notification userIds and allow direct employee-ID deliveries."""

import sqlalchemy as sa
from alembic import op

revision = "0043"
down_revision = "0042"
branch_labels = None
depends_on = None


def upgrade():
    with op.batch_alter_table("users") as batch_op:
        batch_op.add_column(sa.Column("employee_no", sa.String(64), nullable=True))
        batch_op.create_index("ix_users_employee_no", ["employee_no"])
    with op.batch_alter_table("external_notification_deliveries") as batch_op:
        batch_op.alter_column("user_id", existing_type=sa.String(36), nullable=True)


def downgrade():
    with op.batch_alter_table("external_notification_deliveries") as batch_op:
        batch_op.alter_column("user_id", existing_type=sa.String(36), nullable=False)
    with op.batch_alter_table("users") as batch_op:
        batch_op.drop_index("ix_users_employee_no")
        batch_op.drop_column("employee_no")
