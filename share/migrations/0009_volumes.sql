CREATE TABLE volumes (
    volume_uuid TEXT PRIMARY KEY COLLATE NOCASE CHECK(length(volume_uuid)>0),
    name TEXT NOT NULL CHECK(length(name)>0),
    mount_point TEXT CHECK(substr(mount_point,1,1)='/'),
    filesystem TEXT,
    capacity INTEGER CHECK(capacity>=0),
    internal INTEGER CHECK(internal IN (0,1)),
    removable INTEGER CHECK(removable IN (0,1)),
    ejectable INTEGER CHECK(ejectable IN (0,1)),
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER NOT NULL CHECK(last_seen>=discovered_on)
) STRICT;

-- Preserve legacy identifiers and observations until hardware supplies a name.
INSERT INTO volumes(volume_uuid,name,discovered_on,last_seen)
SELECT volume_uuid,volume_uuid,min(discovered_on),max(max(discovered_on,coalesce(last_seen,discovered_on)))
FROM torrent_occurrences WHERE volume_uuid IS NOT NULL GROUP BY volume_uuid COLLATE NOCASE;

DROP INDEX idx_occurrences_location;
ALTER TABLE torrent_occurrences RENAME COLUMN volume_uuid TO legacy_volume;
ALTER TABLE torrent_occurrences ADD COLUMN volume_uuid TEXT COLLATE NOCASE REFERENCES volumes(volume_uuid) ON DELETE RESTRICT;
UPDATE torrent_occurrences SET volume_uuid=legacy_volume WHERE legacy_volume IS NOT NULL;
ALTER TABLE torrent_occurrences DROP COLUMN legacy_volume;
CREATE UNIQUE INDEX idx_occurrences_location ON torrent_occurrences(volume_uuid,path)
    WHERE volume_uuid IS NOT NULL AND path IS NOT NULL;
