-- A profile upgraded from v16 must inspect even unchanged metadata once.
ALTER TABLE torrent_occurrences ADD COLUMN tag_inspected_on INTEGER
    CHECK(tag_inspected_on >= 0);

CREATE TABLE tags (
    tag_id INTEGER PRIMARY KEY CHECK(tag_id > 0),
    tag TEXT NOT NULL COLLATE BINARY UNIQUE
        CHECK(instr(tag,char(0))=0 AND length(trim(tag,
          char(9,10,11,12,13,32,133,160,5760,8192,8193,8194,8195,8196,8197,
               8198,8199,8200,8201,8202,8232,8233,8239,8287,12288)))>0),
    source TEXT NOT NULL DEFAULT 'USER' CHECK(source IN ('IMPORTED','USER')),
    status TEXT NOT NULL DEFAULT 'ACTIVE' CHECK(status IN ('ACTIVE','SUPPRESSED','REDIRECTED')),
    exportable INTEGER NOT NULL DEFAULT 0 CHECK(exportable IN (0,1)),
    discovered_on INTEGER NOT NULL CHECK(discovered_on>=0),
    modified_on INTEGER CHECK(modified_on>=discovered_on),
    replacement_tag_id INTEGER REFERENCES tags(tag_id) ON DELETE CASCADE,
    CHECK((status='REDIRECTED')=(replacement_tag_id IS NOT NULL)),
    CHECK(replacement_tag_id<>tag_id)
) STRICT;
CREATE INDEX tags_by_target ON tags(replacement_tag_id) WHERE replacement_tag_id IS NOT NULL;

CREATE TABLE torrent_tags (
    ih TEXT NOT NULL REFERENCES torrents(ih) ON DELETE CASCADE,
    tag_id INTEGER NOT NULL REFERENCES tags(tag_id) ON DELETE CASCADE,
    source TEXT NOT NULL DEFAULT 'USER' CHECK(source IN ('IMPORTED','USER')),
    status TEXT NOT NULL DEFAULT 'ACTIVE' CHECK(status IN ('ACTIVE','SUPPRESSED')),
    assigned_on INTEGER NOT NULL CHECK(assigned_on>=0),
    modified_on INTEGER CHECK(modified_on>=assigned_on),
    PRIMARY KEY(ih,tag_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX torrent_tags_by_tag ON torrent_tags(tag_id,status,ih);

-- Only canonical tags own assignments. Move inbound aliases and assignments
-- before converting a canonical tag into an alias.
CREATE TRIGGER tag_redirect_insert AFTER INSERT ON tags
WHEN NEW.status='REDIRECTED'
BEGIN
    SELECT RAISE(ABORT,'Invalid tag target') WHERE NOT EXISTS
        (SELECT 1 FROM tags WHERE tag_id=NEW.replacement_tag_id AND status<>'REDIRECTED');
END;
CREATE TRIGGER tag_redirect_update BEFORE UPDATE OF status,replacement_tag_id ON tags
WHEN NEW.status='REDIRECTED'
BEGIN
    SELECT RAISE(ABORT,'Invalid tag redirect') WHERE
        NOT EXISTS (SELECT 1 FROM tags WHERE tag_id=NEW.replacement_tag_id AND status<>'REDIRECTED')
        OR EXISTS (SELECT 1 FROM tags WHERE replacement_tag_id=NEW.tag_id)
        OR EXISTS (SELECT 1 FROM torrent_tags WHERE tag_id=NEW.tag_id);
END;
CREATE TRIGGER tag_assignment_insert BEFORE INSERT ON torrent_tags
WHEN EXISTS (SELECT 1 FROM tags WHERE tag_id=NEW.tag_id AND status='REDIRECTED')
BEGIN
    SELECT RAISE(ABORT,'Cannot assign alias');
END;
CREATE TRIGGER tag_assignment_update BEFORE UPDATE OF tag_id ON torrent_tags
WHEN EXISTS (SELECT 1 FROM tags WHERE tag_id=NEW.tag_id AND status='REDIRECTED')
BEGIN
    SELECT RAISE(ABORT,'Cannot assign alias');
END;

CREATE VIEW active_torrent_tags AS
SELECT a.ih,t.tag_id,t.tag,t.exportable,a.source,a.assigned_on,a.modified_on
FROM torrent_tags a JOIN tags t USING(tag_id)
WHERE t.status='ACTIVE' AND a.status='ACTIVE';
