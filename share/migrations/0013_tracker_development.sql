-- A development tracker remains identifiable even if its display name changes.
ALTER TABLE trackers ADD COLUMN development INTEGER NOT NULL DEFAULT 0
    CHECK(development IN (0,1));

-- Reinspect matching cached files once. Credentials were never stored for
-- unknown owners and cannot be recovered from a sanitized endpoint template.
UPDATE torrent_occurrences SET announce_inspected_on=NULL
WHERE hbid IN (
    SELECT a.hbid FROM torrent_announces a JOIN tracker_endpoints e USING(endpoint_id)
    WHERE e.tracker_id IS NULL AND e.status='UNKNOWN' AND (
        (e.hostname='tracker.beload.org' AND e.scheme IN ('http','https'))
        OR (e.hostname='127.0.0.1' AND e.scheme='http' AND e.port=34000 AND e.path_template='/announce')
    )
);
