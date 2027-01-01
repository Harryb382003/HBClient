-- Acquisition source belongs to an occurrence. torrents.source preserves
-- the original info.source value independently of how we acquired it.
ALTER TABLE torrent_occurrences RENAME COLUMN origin TO source;
