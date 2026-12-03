PRAGMA journal_mode = DELETE;
PRAGMA user_version = 1;

CREATE TABLE tasks (
    id TEXT PRIMARY KEY NOT NULL,
    goal TEXT,
    description TEXT,
    area TEXT,
    category TEXT DEFAULT 'General',
    status TEXT DEFAULT 'active',
    environment_path TEXT,
    due_at TEXT,
    review_at TEXT,
    attention TEXT,
    redacted INTEGER NOT NULL DEFAULT 0 CHECK (redacted IN (0, 1)),
    CHECK (
        (redacted = 0 AND length(trim(goal)) > 0 AND goal IS NOT NULL
         AND length(trim(status)) > 0 AND status IS NOT NULL
         AND length(environment_path) > 0 AND environment_path IS NOT NULL)
        OR
        (redacted = 1 AND goal IS NULL AND description IS NULL AND area IS NULL
         AND category IS NULL AND status IS NULL AND environment_path IS NULL
         AND due_at IS NULL AND review_at IS NULL AND attention IS NULL)
    )
);

CREATE VIEW current_tasks AS
SELECT * FROM tasks WHERE redacted = 0;

CREATE VIEW unfinished_tasks AS
SELECT * FROM current_tasks
WHERE lower(status) NOT IN ('complete', 'completed', 'abandoned', 'resolved', 'closed');

CREATE INDEX tasks_area ON tasks(area);
CREATE INDEX tasks_due ON tasks(due_at);
