-- A v10 reference is not a usable credential. Preserve assignments while
-- rebuilding the parent table with foreign keys enabled throughout.
CREATE TEMP TABLE old_credentials AS SELECT * FROM tracker_credentials;
CREATE TEMP TABLE old_defaults AS
    SELECT tracker_id,default_credential_id FROM trackers WHERE default_credential_id IS NOT NULL;
CREATE TEMP TABLE old_overrides AS
    SELECT relationship_id,credential_id FROM torrent_trackers WHERE credential_id IS NOT NULL;
UPDATE trackers SET default_credential_id=NULL WHERE default_credential_id IS NOT NULL;
UPDATE torrent_trackers SET credential_id=NULL WHERE credential_id IS NOT NULL;
DROP TABLE tracker_credentials;
CREATE TABLE tracker_credentials (
    credential_id INTEGER PRIMARY KEY CHECK(credential_id>0),
    tracker_id INTEGER NOT NULL REFERENCES trackers,
    credential_type TEXT NOT NULL CHECK(length(trim(credential_type))>0),
    credential_value TEXT CHECK(length(trim(credential_value))>0
        AND instr(credential_value,char(0))=0 AND instr(credential_value,char(10))=0
        AND instr(credential_value,char(13))=0),
    legacy_ref TEXT CHECK(length(trim(legacy_ref))>0),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    CHECK((credential_value IS NULL) != (legacy_ref IS NULL)),
    UNIQUE(tracker_id,credential_id),
    UNIQUE(tracker_id,credential_value)
) STRICT;
INSERT INTO tracker_credentials(credential_id,tracker_id,credential_type,legacy_ref,discovered_on,last_seen)
    SELECT credential_id,tracker_id,credential_type,secret_ref,discovered_on,last_seen FROM old_credentials;
UPDATE trackers SET default_credential_id=d.default_credential_id
    FROM old_defaults d WHERE trackers.tracker_id=d.tracker_id;
UPDATE torrent_trackers SET credential_id=o.credential_id
    FROM old_overrides o WHERE torrent_trackers.relationship_id=o.relationship_id;
DROP TABLE old_overrides;
DROP TABLE old_defaults;
DROP TABLE old_credentials;
