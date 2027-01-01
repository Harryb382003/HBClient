CREATE TABLE trackers (
    tracker_id INTEGER PRIMARY KEY CHECK(tracker_id>0),
    name TEXT NOT NULL CHECK(length(trim(name))>0),
    default_credential_id INTEGER,
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    FOREIGN KEY(tracker_id,default_credential_id)
        REFERENCES tracker_credentials(tracker_id,credential_id)
) STRICT;

CREATE TABLE tracker_credentials (
    credential_id INTEGER PRIMARY KEY CHECK(credential_id>0),
    tracker_id INTEGER NOT NULL REFERENCES trackers,
    credential_type TEXT NOT NULL CHECK(length(trim(credential_type))>0),
    secret_ref TEXT NOT NULL CHECK(length(trim(secret_ref))>0),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    UNIQUE(tracker_id,credential_id),
    UNIQUE(tracker_id,secret_ref)
) STRICT;

CREATE TABLE tracker_endpoints (
    endpoint_id INTEGER PRIMARY KEY CHECK(endpoint_id>0),
    tracker_id INTEGER REFERENCES trackers,
    scheme TEXT NOT NULL CHECK(scheme IN ('http','https','udp')),
    hostname TEXT NOT NULL COLLATE NOCASE CHECK(length(hostname)>0 AND hostname NOT GLOB '*[^a-zA-Z0-9.:-]*'),
    port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
    path_template TEXT NOT NULL CHECK(substr(path_template,1,1)='/'),
    status TEXT NOT NULL DEFAULT 'UNKNOWN' CHECK(status IN ('UNKNOWN','ACTIVE','RETIRED','QUARANTINED')),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    CHECK(status!='ACTIVE' OR tracker_id IS NOT NULL),
    UNIQUE(hostname,scheme,port,path_template)
) STRICT;
CREATE INDEX idx_endpoints_tracker ON tracker_endpoints(tracker_id);

CREATE TABLE torrent_announces (
    hbid INTEGER NOT NULL REFERENCES torrent_occurrences ON DELETE CASCADE,
    endpoint_id INTEGER NOT NULL REFERENCES tracker_endpoints,
    field TEXT NOT NULL,
    tier INTEGER NOT NULL,
    position INTEGER NOT NULL,
    CHECK((field='announce' AND tier=0 AND position=0) OR
          (field='announce-list' AND tier>0 AND position>0)),
    PRIMARY KEY(hbid,field,tier,position)
) STRICT;
CREATE INDEX idx_announces_endpoint ON torrent_announces(endpoint_id,hbid);

CREATE UNIQUE INDEX idx_occurrences_identity ON torrent_occurrences(ih,hbid);
-- A stable row key lets the SQL API address an unresolved legacy keeper.
CREATE TABLE torrent_trackers (
    relationship_id INTEGER PRIMARY KEY CHECK(relationship_id>0),
    ih TEXT NOT NULL REFERENCES torrents,
    tracker_id INTEGER REFERENCES trackers,
    keeper_hbid INTEGER,
    credential_id INTEGER,
    status TEXT NOT NULL DEFAULT 'PENDING' CHECK(status IN ('PENDING','ACTIVE','UNREGISTERED','QUARANTINED')),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    UNIQUE(ih,tracker_id),
    FOREIGN KEY(ih,keeper_hbid) REFERENCES torrent_occurrences(ih,hbid),
    FOREIGN KEY(tracker_id,credential_id) REFERENCES tracker_credentials(tracker_id,credential_id),
    CHECK(tracker_id IS NOT NULL OR (status='PENDING' AND credential_id IS NULL AND keeper_hbid IS NOT NULL)),
    CHECK(status!='ACTIVE' OR keeper_hbid IS NOT NULL)
) STRICT;
CREATE UNIQUE INDEX idx_pending_keeper ON torrent_trackers(ih) WHERE tracker_id IS NULL;
CREATE INDEX idx_tracker_membership ON torrent_trackers(tracker_id,credential_id);
CREATE INDEX idx_tracker_keeper ON torrent_trackers(keeper_hbid);

INSERT INTO torrent_trackers(ih,keeper_hbid,discovered_on)
SELECT ih,hbid,discovered_on FROM torrent_occurrences WHERE keeper=1;
DROP INDEX idx_occurrences_keeper;
ALTER TABLE torrent_occurrences DROP COLUMN keeper;

-- An unassigned legacy keeper is the only exception to endpoint evidence.
CREATE VIEW unsupported_keepers AS
SELECT r.relationship_id,r.keeper_hbid,r.tracker_id FROM torrent_trackers r
WHERE r.keeper_hbid IS NOT NULL AND r.tracker_id IS NOT NULL
AND NOT EXISTS (
    SELECT 1 FROM torrent_announces a JOIN tracker_endpoints e USING(endpoint_id)
    WHERE a.hbid=r.keeper_hbid AND e.tracker_id=r.tracker_id
);
CREATE TRIGGER keeper_insert AFTER INSERT ON torrent_trackers
WHEN EXISTS (SELECT 1 FROM unsupported_keepers WHERE relationship_id=NEW.relationship_id)
BEGIN
    SELECT RAISE(ABORT,'Keeper lacks tracker evidence');
END;
CREATE TRIGGER keeper_change AFTER UPDATE OF keeper_hbid,tracker_id ON torrent_trackers
WHEN EXISTS (SELECT 1 FROM unsupported_keepers WHERE relationship_id=NEW.relationship_id)
BEGIN
    SELECT RAISE(ABORT,'Keeper lacks tracker evidence');
END;
CREATE TRIGGER keeper_unlink AFTER DELETE ON torrent_announces
WHEN EXISTS (SELECT 1 FROM unsupported_keepers WHERE keeper_hbid=OLD.hbid)
BEGIN
    SELECT RAISE(ABORT,'Keeper lacks tracker evidence');
END;
CREATE TRIGGER keeper_replace AFTER UPDATE OF endpoint_id,hbid ON torrent_announces
WHEN EXISTS (SELECT 1 FROM unsupported_keepers WHERE keeper_hbid=OLD.hbid)
BEGIN
    SELECT RAISE(ABORT,'Keeper lacks tracker evidence');
END;
CREATE TRIGGER keeper_assign AFTER UPDATE OF tracker_id ON tracker_endpoints
WHEN EXISTS (SELECT 1 FROM unsupported_keepers WHERE tracker_id=OLD.tracker_id)
BEGIN
    SELECT RAISE(ABORT,'Keeper lacks tracker evidence');
END;
