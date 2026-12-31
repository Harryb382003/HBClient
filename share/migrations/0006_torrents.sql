-- Preserve unknown values for partial discoveries. Hex checks reject embedded
-- NULs too, because SQLite text length and GLOB stop at the first NUL.
CREATE TABLE torrents (
    ih TEXT PRIMARY KEY NOT NULL CHECK (
        length(ih) IN (40,64) AND instr(ih,char(0))=0 AND ih NOT GLOB '*[^0-9a-f]*'),
    ih_v2 TEXT CHECK (ih_v2 IS NULL OR
        length(ih)=40 AND length(ih_v2)=64 AND instr(ih_v2,char(0))=0
        AND ih_v2 NOT GLOB '*[^0-9a-f]*' AND meta_version IS 2),
    name TEXT,
    length INTEGER CHECK (length >= 0),
    piece_length INTEGER CHECK (piece_length > 0),
    meta_version INTEGER CHECK (meta_version = 2),
    private INTEGER CHECK (private IN (0,1)),
    source TEXT,
    total_length INTEGER CHECK (total_length >= 0),
    file_count INTEGER CHECK (file_count >= 0),
    piece_count INTEGER CHECK (piece_count >= 0),
    pieces_fingerprint TEXT CHECK (pieces_fingerprint IS NULL OR
        length(ih)=40 AND length(pieces_fingerprint)=32
        AND instr(pieces_fingerprint,char(0))=0 AND pieces_fingerprint NOT GLOB '*[^0-9a-f]*'),
    discovered_on INTEGER NOT NULL,
    CHECK (length(ih)=40 OR length IS NULL)
) STRICT;
CREATE UNIQUE INDEX idx_torrents_v2 ON torrents(ih_v2) WHERE ih_v2 IS NOT NULL;
CREATE INDEX idx_torrents_name ON torrents(name);
CREATE INDEX idx_torrents_dimensions ON torrents(total_length,file_count);
CREATE INDEX idx_torrents_pieces ON torrents(piece_length,pieces_fingerprint);

-- Insert the first occurrence before its identity inside one transaction.
-- Deferral allows either statement to fail without leaving an orphan at commit.
CREATE TABLE torrent_occurrences (
    hbid INTEGER PRIMARY KEY AUTOINCREMENT CHECK (hbid > 0),
    ih TEXT NOT NULL REFERENCES torrents(ih) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
    md5 TEXT CHECK (length(md5)=32 AND instr(md5,char(0))=0 AND md5 NOT GLOB '*[^0-9a-f]*'),
    volume_uuid TEXT,
    path TEXT CHECK (path <> '' AND substr(path,1,1) <> '/' AND instr(path,char(0))=0
        AND instr('/'||path||'/','/../')=0 AND instr('/'||path||'/','/./')=0
        AND instr('/'||path||'/','//')=0),
    size INTEGER CHECK (size >= 0),
    mtime INTEGER,
    keeper INTEGER NOT NULL DEFAULT 0 CHECK (keeper IN (0,1)),
    origin TEXT,
    discovered_on INTEGER NOT NULL,
    last_seen INTEGER
) STRICT;
CREATE INDEX idx_occurrences_ih ON torrent_occurrences(ih);
CREATE INDEX idx_occurrences_md5 ON torrent_occurrences(md5);
CREATE UNIQUE INDEX idx_occurrences_location ON torrent_occurrences(volume_uuid,path)
    WHERE volume_uuid IS NOT NULL AND path IS NOT NULL;
CREATE UNIQUE INDEX idx_occurrences_keeper ON torrent_occurrences(ih) WHERE keeper=1;

CREATE TRIGGER require_occurrence BEFORE INSERT ON torrents
WHEN NOT EXISTS (SELECT 1 FROM torrent_occurrences WHERE ih=NEW.ih)
BEGIN
    SELECT RAISE(ABORT,'Missing first occurrence');
END;
CREATE TRIGGER retain_occurrence AFTER DELETE ON torrent_occurrences
WHEN EXISTS (SELECT 1 FROM torrents WHERE ih=OLD.ih)
 AND NOT EXISTS (SELECT 1 FROM torrent_occurrences WHERE ih=OLD.ih)
BEGIN
    SELECT RAISE(ABORT,'Cannot retire last occurrence');
END;
CREATE TRIGGER stable_occurrence BEFORE UPDATE ON torrent_occurrences
WHEN NEW.hbid IS NOT OLD.hbid OR NEW.ih IS NOT OLD.ih
BEGIN
    SELECT RAISE(ABORT,'Immutable occurrence identity');
END;

-- A hybrid's v2 alias cannot also be an independent primary identity.
CREATE TRIGGER distinct_identity BEFORE INSERT ON torrents
WHEN EXISTS (SELECT 1 FROM torrents WHERE ih=NEW.ih_v2 OR ih_v2=NEW.ih)
BEGIN
    SELECT RAISE(ABORT,'Conflicting torrent identity');
END;
CREATE TRIGGER stable_identity BEFORE UPDATE OF ih,ih_v2 ON torrents
WHEN NEW.ih IS NOT OLD.ih OR (OLD.ih_v2 IS NOT NULL AND NEW.ih_v2 IS NOT OLD.ih_v2)
 OR EXISTS (SELECT 1 FROM torrents WHERE ih=NEW.ih_v2)
BEGIN
    SELECT RAISE(ABORT,'Immutable or conflicting torrent identity');
END;

-- Keep original components separate from searchable display paths.
CREATE TABLE torrent_files (
    ih TEXT NOT NULL REFERENCES torrents(ih) ON DELETE RESTRICT,
    file_index INTEGER NOT NULL CHECK (file_index >= 0),
    path TEXT NOT NULL CHECK (path <> '' AND instr(path,char(0))=0),
    filename TEXT NOT NULL CHECK (filename <> '' AND instr(filename,'/')=0
        AND instr(filename,char(0))=0 AND (path=filename OR substr(path,-length(filename)-1)='/'||filename)),
    path_components BLOB NOT NULL CHECK (length(path_components)>0),
    length INTEGER NOT NULL CHECK (length >= 0),
    attr TEXT,
    pieces_root BLOB CHECK (pieces_root IS NULL OR length > 0 AND length(pieces_root)=32),
    sha1 BLOB CHECK (length(sha1)=20),
    symlink_path BLOB,
    PRIMARY KEY (ih,file_index)
) STRICT;
CREATE INDEX idx_files_length ON torrent_files(length);
CREATE INDEX idx_files_path ON torrent_files(path);
CREATE INDEX idx_files_filename_length ON torrent_files(filename,length);
