-- One cumulative counter per database. A verified backup advances the
-- baseline without resetting the counter or generating more activity.
CREATE TABLE backup_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    operation_count INTEGER NOT NULL DEFAULT 0
        CHECK (typeof(operation_count) = 'integer' AND operation_count >= 0),
    last_backup_operations INTEGER NOT NULL DEFAULT 0
        CHECK (typeof(last_backup_operations) = 'integer'
               AND last_backup_operations BETWEEN 0 AND operation_count),
    last_backup_epoch INTEGER,
    last_backup_id TEXT,
    CHECK (
        (last_backup_epoch IS NULL AND last_backup_id IS NULL AND last_backup_operations = 0)
        OR
        (typeof(last_backup_epoch) = 'integer' AND last_backup_epoch >= 0
         AND typeof(last_backup_id) = 'text' AND length(last_backup_id) = 32
         AND last_backup_id NOT GLOB '*[^0-9a-f]*')
    )
);
INSERT INTO backup_state (singleton) VALUES (1);
