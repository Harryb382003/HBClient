-- Keep original endpoint IDs, tier positions and keeper evidence across
-- SQLite's table rebuild. The migration runner owns the transaction.
ALTER TABLE torrent_occurrences ADD COLUMN announce_inspected_on INTEGER
    CHECK(announce_inspected_on>=0);
CREATE TEMP TABLE saved_endpoints AS SELECT * FROM tracker_endpoints;
CREATE TEMP TABLE saved_announces AS SELECT * FROM torrent_announces;
DROP TRIGGER keeper_insert;
DROP TRIGGER keeper_change;
DROP TRIGGER keeper_unlink;
DROP TRIGGER keeper_replace;
DROP TRIGGER keeper_assign;
DROP VIEW unsupported_keepers;
DROP TABLE torrent_announces;
DROP TABLE tracker_endpoints;
CREATE TABLE tracker_endpoints (
    endpoint_id INTEGER PRIMARY KEY CHECK(endpoint_id>0),
    tracker_id INTEGER REFERENCES trackers,
    scheme TEXT NOT NULL CHECK(scheme IN ('http','https','udp','wss')),
    hostname TEXT NOT NULL COLLATE NOCASE CHECK(length(hostname)>0 AND hostname NOT GLOB '*[^a-zA-Z0-9.:-]*' OR (substr(hostname,1,1)='[' AND substr(hostname,-1)=']' AND length(hostname)>3 AND substr(hostname,2,length(hostname)-2) NOT GLOB '*[^a-fA-F0-9:]*')),
    port INTEGER CHECK(port BETWEEN 1 AND 65535),
    path_template TEXT NOT NULL CHECK(substr(path_template,1,1)='/'),
    status TEXT NOT NULL DEFAULT 'UNKNOWN' CHECK(status IN ('UNKNOWN','ACTIVE','RETIRED','QUARANTINED')),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    CHECK(port IS NOT NULL OR scheme='udp'),
    CHECK(status!='ACTIVE' OR (tracker_id IS NOT NULL AND port IS NOT NULL)),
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


-- An ordinary UNIQUE constraint allows repeated NULLs.
CREATE UNIQUE INDEX idx_endpoints_missing_port
    ON tracker_endpoints(hostname,scheme,path_template) WHERE port IS NULL;
INSERT INTO tracker_endpoints SELECT * FROM saved_endpoints;
INSERT INTO torrent_announces SELECT * FROM saved_announces;
DROP TABLE saved_announces;
DROP TABLE saved_endpoints;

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
