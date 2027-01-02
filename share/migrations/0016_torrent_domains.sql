-- NULL means no completed inspection. An empty set after inspection is valid.
ALTER TABLE torrent_occurrences ADD COLUMN domain_inspected_on INTEGER
    CHECK(domain_inspected_on >= 0);

CREATE TABLE torrent_domains (
    hbid INTEGER NOT NULL CHECK(hbid > 0)
        REFERENCES torrent_occurrences(hbid) ON DELETE CASCADE,
    domain_id INTEGER NOT NULL CHECK(domain_id > 0)
        REFERENCES domains(domain_id) ON DELETE RESTRICT,
    context TEXT NOT NULL CHECK(context IN
        ('ANNOUNCE','ANNOUNCE_LIST','COMMENT','COVER_URL','DESCRIPTION')),
    reference_count INTEGER NOT NULL DEFAULT 1 CHECK(reference_count > 0),
    PRIMARY KEY (hbid, domain_id, context)
) STRICT, WITHOUT ROWID;

CREATE INDEX torrent_domains_by_domain ON torrent_domains(domain_id, context, hbid);
