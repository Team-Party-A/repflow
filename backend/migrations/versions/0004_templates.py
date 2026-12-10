"""训练模板及删除标记；删除后保留行以挡住更早到达的写入。"""

from alembic import op

revision = "0004_templates"
down_revision = "0003_nutrition"
branch_labels = None
depends_on = None


def upgrade():
    op.execute("""
        CREATE TABLE training_templates (
            template_id uuid PRIMARY KEY,
            user_id uuid NOT NULL REFERENCES users(user_id),
            is_deleted boolean NOT NULL,
            name text, targets jsonb,
            updated_at timestamptz(6) NOT NULL,
            CONSTRAINT ck_training_templates_shape CHECK (
                (is_deleted AND name IS NULL AND targets IS NULL) OR
                (NOT is_deleted AND name IS NOT NULL AND targets IS NOT NULL))
        )
    """)
    op.execute("""CREATE INDEX ix_training_templates_user
        ON training_templates(user_id) WHERE NOT is_deleted""")


def downgrade():
    op.drop_table("training_templates")
