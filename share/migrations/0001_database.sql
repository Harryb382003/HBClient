CREATE TABLE database_info (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    database_id TEXT NOT NULL UNIQUE,
    created_on INTEGER NOT NULL
);
INSERT INTO database_info VALUES (1, lower(hex(randomblob(16))), unixepoch());

CREATE TABLE schema_migrations (
    version INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    checksum TEXT NOT NULL,
    applied_on INTEGER NOT NULL
);
