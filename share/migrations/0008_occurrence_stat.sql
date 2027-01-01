-- Both observations concern the local metainfo file. Existing observations
-- remain unknown until a stable read supplies the entire stat fingerprint.
ALTER TABLE torrent_occurrences ADD COLUMN inode INTEGER CHECK (inode >= 0);
-- Signed Unix microseconds. ctime describes a status change, not creation.
ALTER TABLE torrent_occurrences ADD COLUMN ctime INTEGER;
