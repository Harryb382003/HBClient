-- Save the reasons for retrying even when both periodic triggers are off.
ALTER TABLE backup_state ADD COLUMN retry_events TEXT NOT NULL DEFAULT '';

CREATE TRIGGER clear_backup_events
AFTER UPDATE OF last_backup_id ON backup_state
WHEN NEW.retry_events <> ''
BEGIN
    UPDATE backup_state SET retry_events = '' WHERE singleton = NEW.singleton;
END;
