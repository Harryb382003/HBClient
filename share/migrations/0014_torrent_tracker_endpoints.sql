-- These paired parent keys prevent a relationship from borrowing another
-- tracker's endpoint, even when both trackers have the same torrent.
CREATE UNIQUE INDEX uq_relationship_owner ON torrent_trackers(relationship_id,tracker_id);
CREATE UNIQUE INDEX uq_endpoint_owner ON tracker_endpoints(endpoint_id,tracker_id);

CREATE TABLE torrent_tracker_endpoints (
    relationship_id INTEGER NOT NULL CHECK(relationship_id>0),
    tracker_id INTEGER NOT NULL CHECK(tracker_id>0),
    endpoint_id INTEGER NOT NULL CHECK(endpoint_id>0),
    tier INTEGER CHECK(tier>=1),
    position INTEGER CHECK(position>=1),
    status TEXT NOT NULL DEFAULT 'PENDING'
        CHECK(status IN ('PENDING','ACTIVE','DISABLED','QUARANTINED')),
    last_result TEXT CHECK(last_result IN ('SUCCESS','UNREGISTERED','AUTHENTICATION_FAILED',
        'TIMEOUT','CONNECTION_FAILED','INVALID_RESPONSE','OTHER')),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    last_attempt INTEGER,
    last_success INTEGER CHECK(last_success IS NULL OR
        (last_attempt IS NOT NULL AND last_success<=last_attempt)),
    PRIMARY KEY(relationship_id,endpoint_id),
    FOREIGN KEY(relationship_id,tracker_id)
        REFERENCES torrent_trackers(relationship_id,tracker_id) ON DELETE RESTRICT,
    FOREIGN KEY(endpoint_id,tracker_id)
        REFERENCES tracker_endpoints(endpoint_id,tracker_id) ON DELETE RESTRICT,
    CHECK((tier IS NULL)=(position IS NULL)),
    CHECK(status!='ACTIVE' OR tier IS NOT NULL)
) STRICT;
CREATE INDEX idx_relationships_by_endpoint
    ON torrent_tracker_endpoints(endpoint_id,relationship_id);
CREATE UNIQUE INDEX uq_relationship_slot
    ON torrent_tracker_endpoints(relationship_id,tier,position) WHERE tier IS NOT NULL;

-- Recover observed associations only. Original tiers belong to each hbid.
-- A historical observation gives no authority to announce or assign a keeper.
INSERT INTO torrent_tracker_endpoints
    (relationship_id,tracker_id,endpoint_id,discovered_on,last_seen)
SELECT r.relationship_id,r.tracker_id,a.endpoint_id,
       min(coalesce(o.announce_inspected_on,o.discovered_on)),
       max(coalesce(o.announce_inspected_on,o.discovered_on))
FROM torrent_announces a
JOIN torrent_occurrences o USING(hbid)
JOIN tracker_endpoints e USING(endpoint_id)
JOIN torrent_trackers r ON r.ih=o.ih AND r.tracker_id=e.tracker_id
GROUP BY r.relationship_id,r.tracker_id,a.endpoint_id;
