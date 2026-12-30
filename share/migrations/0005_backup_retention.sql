-- The first writer to observe a new target starts its retention window.
CREATE TABLE backup_retention (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    target INTEGER NOT NULL CHECK (target > 0),
    changed_epoch INTEGER NOT NULL,
    deferred INTEGER NOT NULL CHECK (deferred IN (0,1))
);

-- Publication order remains meaningful across clock changes and restarts.
CREATE TABLE backup_replacements (
    sequence INTEGER PRIMARY KEY,
    backup_id TEXT NOT NULL UNIQUE
);
