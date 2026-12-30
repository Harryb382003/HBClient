-- A failed automatic attempt leaves both scheduling thresholds outstanding.
ALTER TABLE backup_state ADD COLUMN retry_after_epoch INTEGER
    CHECK (retry_after_epoch IS NULL OR
           (typeof(retry_after_epoch) = 'integer' AND retry_after_epoch >= 0));

-- A verified manual backup or a restored snapshot also supersedes a retry.
CREATE TRIGGER clear_backup_retry
AFTER UPDATE OF last_backup_id ON backup_state
WHEN NEW.retry_after_epoch IS NOT NULL
BEGIN
    UPDATE backup_state SET retry_after_epoch = NULL WHERE singleton = NEW.singleton;
END;
