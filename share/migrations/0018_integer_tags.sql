-- v17 marked lists inspected even when integer entries were skipped.
-- Revisit each available digest once. Keep all existing user decisions.
UPDATE torrent_occurrences SET tag_inspected_on=NULL WHERE tag_inspected_on IS NOT NULL;
