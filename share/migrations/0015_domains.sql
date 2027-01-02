-- Hostnames only. Keep original URLs in acquisition evidence. DNS labels
-- are ASCII (including IDNA A-labels) and a terminal root dot is stripped
-- by the caller. Hostnames are independent of logical tracker ownership.
CREATE TABLE domains (
    domain_id INTEGER PRIMARY KEY CHECK(domain_id>0),
    hostname TEXT NOT NULL COLLATE NOCASE UNIQUE
        CHECK(length(hostname) BETWEEN 1 AND 253 AND instr(hostname,char(0))=0
          AND hostname NOT GLOB '*[^A-Za-z0-9.-]*'
          AND substr(hostname,1,1) NOT IN ('.','-')
          AND substr(hostname,-1) NOT IN ('.','-')
          AND instr(hostname,'..')=0 AND instr(hostname,'.-')=0 AND instr(hostname,'-.')=0
          AND hostname GLOB '*[A-Za-z]*'),
    status TEXT NOT NULL DEFAULT 'UNKNOWN'
        CHECK(status IN ('UNKNOWN','ACTIVE','LOST','QUARANTINED')),
    discovered_on INTEGER NOT NULL CHECK(discovered_on>=0),
    last_seen INTEGER CHECK(last_seen>=discovered_on),
    status_changed_on INTEGER CHECK(status_changed_on>=discovered_on)
) STRICT;

CREATE TRIGGER domain_labels BEFORE INSERT ON domains
BEGIN
    SELECT RAISE(ABORT,'Domain label too long') WHERE EXISTS (
        WITH RECURSIVE labels(rest) AS (
            SELECT NEW.hostname||'.'
            UNION ALL
            SELECT substr(rest,instr(rest,'.')+1) FROM labels WHERE rest<>''
        )
        SELECT 1 FROM labels WHERE instr(rest,'.')>64
    );
END;
CREATE TRIGGER domain_identity BEFORE UPDATE OF hostname ON domains
WHEN NEW.hostname<>OLD.hostname
BEGIN
    SELECT RAISE(ABORT,'Domain names are immutable');
END;

-- Carry forward the previously confirmed block on a fresh database too.
INSERT INTO domains(hostname,status,discovered_on,status_changed_on)
VALUES('empornium.is','LOST',unixepoch(),unixepoch());

CREATE TABLE domain_replacements (
    replacement_id INTEGER PRIMARY KEY CHECK(replacement_id>0),
    source_domain_id INTEGER NOT NULL REFERENCES domains ON DELETE RESTRICT,
    target_domain_id INTEGER NOT NULL REFERENCES domains ON DELETE RESTRICT,
    source_context TEXT NOT NULL CHECK(source_context IN
        ('ANNOUNCE','COMMENT','COVER_URL','DESCRIPTION','METADATA')),
    context TEXT NOT NULL CHECK(context IN
        ('ANNOUNCE','COMMENT','COVER_URL','DESCRIPTION','METADATA')),
    scope TEXT NOT NULL CHECK(scope IN ('TORRENT','TRACKER','GLOBAL')),
    relationship_id INTEGER REFERENCES torrent_trackers ON DELETE RESTRICT,
    tracker_id INTEGER REFERENCES trackers ON DELETE RESTRICT,
    include_subdomains INTEGER NOT NULL DEFAULT 0 CHECK(include_subdomains IN (0,1)),
    status TEXT NOT NULL DEFAULT 'PROPOSED'
        CHECK(status IN ('PROPOSED','CONFIRMED','REJECTED','DISABLED')),
    discovered_on INTEGER NOT NULL CHECK(discovered_on>=0),
    confirmed_on INTEGER CHECK(confirmed_on>=discovered_on),
    last_applied INTEGER CHECK(confirmed_on IS NOT NULL AND last_applied>=confirmed_on OR last_applied IS NULL),
    CHECK(source_domain_id<>target_domain_id),
    CHECK((scope='TORRENT' AND relationship_id IS NOT NULL AND tracker_id IS NULL)
       OR (scope='TRACKER' AND tracker_id IS NOT NULL AND relationship_id IS NULL)
       OR (scope='GLOBAL' AND tracker_id IS NULL AND relationship_id IS NULL)),
    CHECK(status<>'CONFIRMED' OR confirmed_on IS NOT NULL),
    -- A metadata suggestion never authorizes authenticated communication.
    CHECK(status<>'CONFIRMED' OR context<>'ANNOUNCE'
          OR (source_context='ANNOUNCE' AND include_subdomains=0))
) STRICT;

CREATE INDEX idx_replacements_source ON domain_replacements(source_domain_id,context,status);
CREATE INDEX idx_replacements_target ON domain_replacements(target_domain_id);
CREATE INDEX idx_replacements_relationship ON domain_replacements(relationship_id);
CREATE INDEX idx_replacements_tracker ON domain_replacements(tracker_id);
CREATE UNIQUE INDEX uq_replacement_global
    ON domain_replacements(source_domain_id,context,include_subdomains)
    WHERE scope='GLOBAL' AND status='CONFIRMED';
CREATE UNIQUE INDEX uq_replacement_tracker
    ON domain_replacements(tracker_id,source_domain_id,context,include_subdomains)
    WHERE scope='TRACKER' AND status='CONFIRMED';
CREATE UNIQUE INDEX uq_replacement_torrent
    ON domain_replacements(relationship_id,source_domain_id,context,include_subdomains)
    WHERE scope='TORRENT' AND status='CONFIRMED';

-- Match complete DNS labels. A lost parent overrides any child disposition.
CREATE VIEW blocked_domains AS
SELECT d.domain_id FROM domains d WHERE EXISTS (
    SELECT 1 FROM domains b WHERE b.status IN ('LOST','QUARANTINED')
    AND (d.hostname=b.hostname OR lower(substr(d.hostname,-length(b.hostname)-1))='.'||lower(b.hostname))
);

-- Revoke rather than silently reactivate rules if a block is later lifted.
CREATE TRIGGER domain_block_insert AFTER INSERT ON domains
WHEN NEW.status IN ('LOST','QUARANTINED')
BEGIN
    UPDATE domain_replacements SET status='DISABLED'
    WHERE status='CONFIRMED' AND target_domain_id IN blocked_domains;
END;
CREATE TRIGGER domain_block_update AFTER UPDATE OF status ON domains
WHEN NEW.status IN ('LOST','QUARANTINED')
BEGIN
    UPDATE domain_replacements SET status='DISABLED'
    WHERE status='CONFIRMED' AND target_domain_id IN blocked_domains;
END;

-- Only rules applicable to the same relationship and URL context can
-- form a chain. UNION bounds traversal even for a proposed cycle.
CREATE VIEW cyclic_replacements AS
WITH RECURSIVE
rules AS (
    SELECT r.replacement_id,r.source_domain_id,r.target_domain_id,r.context,
           r.relationship_id,coalesce(r.tracker_id,t.tracker_id) AS owner
    FROM domain_replacements r LEFT JOIN torrent_trackers t USING(relationship_id)
    WHERE r.status='CONFIRMED'
),
walk(first,origin,destination,context,relationship_id,owner) AS (
    SELECT replacement_id,source_domain_id,target_domain_id,context,relationship_id,owner FROM rules
    UNION
    SELECT w.first,w.origin,r.target_domain_id,
           CASE WHEN w.context='METADATA' THEN r.context ELSE w.context END,
           coalesce(w.relationship_id,r.relationship_id),coalesce(w.owner,r.owner)
    FROM walk w JOIN rules r ON r.source_domain_id=w.destination
    WHERE (w.relationship_id IS NULL OR r.relationship_id IS NULL OR w.relationship_id=r.relationship_id)
      AND (w.owner IS NULL OR r.owner IS NULL OR w.owner=r.owner)
      AND (w.context=r.context OR (w.context='METADATA' AND r.context<>'ANNOUNCE')
           OR (r.context='METADATA' AND w.context<>'ANNOUNCE'))
)
SELECT first AS replacement_id FROM walk WHERE origin=destination;

CREATE TRIGGER validate_replacement_insert AFTER INSERT ON domain_replacements
WHEN NEW.status='CONFIRMED'
BEGIN
    SELECT RAISE(ABORT,'Blocked replacement destination') WHERE NEW.target_domain_id IN blocked_domains;
    SELECT RAISE(ABORT,'Unassigned tracker relationship') WHERE NEW.relationship_id IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM torrent_trackers WHERE relationship_id=NEW.relationship_id AND tracker_id IS NOT NULL);
    SELECT RAISE(ABORT,'Circular domain replacement') WHERE NEW.replacement_id IN cyclic_replacements;
END;
CREATE TRIGGER validate_replacement_update AFTER UPDATE ON domain_replacements
WHEN NEW.status='CONFIRMED'
BEGIN
    SELECT RAISE(ABORT,'Blocked replacement destination') WHERE NEW.target_domain_id IN blocked_domains;
    SELECT RAISE(ABORT,'Unassigned tracker relationship') WHERE NEW.relationship_id IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM torrent_trackers WHERE relationship_id=NEW.relationship_id AND tracker_id IS NOT NULL);
    SELECT RAISE(ABORT,'Circular domain replacement') WHERE NEW.replacement_id IN cyclic_replacements;
END;
