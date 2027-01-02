CREATE TABLE tracker_imghosts (
    tracker_id INTEGER NOT NULL CHECK(tracker_id>0)
        REFERENCES trackers(tracker_id) ON DELETE RESTRICT,
    imghost_id INTEGER NOT NULL CHECK(imghost_id>0)
        REFERENCES domains(domain_id) ON DELETE RESTRICT,
    role TEXT NOT NULL DEFAULT 'PENDING'
        CHECK(role IN ('PENDING','PREFERRED','ALTERNATIVE','HISTORICAL','REJECTED')),
    discovered_on INTEGER NOT NULL CHECK(discovered_on>=0),
    confirmed_on INTEGER CHECK(confirmed_on>=discovered_on),
    modified_on INTEGER CHECK(modified_on>=discovered_on),
    CHECK(role IN ('PENDING','REJECTED') OR confirmed_on IS NOT NULL),
    PRIMARY KEY(tracker_id,imghost_id)
) STRICT, WITHOUT ROWID;

CREATE INDEX tracker_imghosts_by_host ON tracker_imghosts(imghost_id,tracker_id);
CREATE UNIQUE INDEX tracker_imghosts_preferred ON tracker_imghosts(tracker_id)
    WHERE role='PREFERRED';

-- Global safety decisions apply even before tracker ownership is known.
-- Keep existing blocks and never infer last_seen from a seed.
INSERT INTO domains(hostname,status,discovered_on,status_changed_on) VALUES
    ('hamsterimg.net','ACTIVE',unixepoch(),unixepoch()),
    ('hamster.is','LOST',unixepoch(),unixepoch()),
    ('jerking.empornium.ph','QUARANTINED',unixepoch(),unixepoch())
ON CONFLICT(hostname) DO UPDATE SET status=excluded.status,
    status_changed_on=max(domains.discovered_on,excluded.status_changed_on)
WHERE domains.status='UNKNOWN' OR
      (domains.status='ACTIVE' AND excluded.status IN ('LOST','QUARANTINED'));
