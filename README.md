# HBClient

The first component is the SQLite profile database. Use Perlbrew Perl 5.40 with DBI and DBD::SQLite. Run `prove -l t` from the repository root. Tests use temporary profiles.

## Database lifecycle

`HBClient::DB->new(root => $directory)` selects an existing local profile directory. Keep it outside the repository. Use one initializer per profile at a time.

- `$db->initialize(create => 1)` explicitly creates hbclient.db.
- `$db->initialize(expected_id => $id)` opens an existing profile, checks the optional identity and applies pending migrations after a verified backup.
- `$db->verify` runs SQLite integrity, foreign key and migration history checks.
- `$db->backup` returns a verified snapshot path under backups/.
- `$db->initialize(restore => $snapshot)` restores into a profile with no database. Verify the recovered profile before changing which profile you use.
- `$db->close` disconnects.

Initialization and verification return database_id and schema_version. Failures raise exceptions. The application must retain the expected ID independently. Creation and snapshot publication require local hard-link support. Copy backups off the profile volume for disaster recovery.

Append numbered SQL files under share/migrations. Keep applied files immutable. The engine owns transaction control. Migration SQL must not commit or roll back independently.
