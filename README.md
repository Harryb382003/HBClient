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

## Error handling

Each DB object creates a profile-specific HBClient::Errors instance or accepts one via `errors => $errors`. Public DB operations log a failure once and raise the original message. A failed rollback gets a separate critical event with the primary cause. Before a valid profile exists, errors go to STDERR.

Use `report(condition => ..., operation => ..., message => ..., severity => ..., scope => ...)` for nonfatal reports. Callers decide whether to retry, stop or continue. A handler receives a sanitized event and returns a hash with an action. Supply callbacks by condition in the constructor's handlers hash. Known database conditions default to record_only. Preview mode (`preview => 1`) skips logging and callbacks.

- logs/errors.log contains JSON lines pairing an event with its handler outcome by event_id. Handler completion means dispatch succeeded, even if the operation failed.
- DEV/errors.log records unknown errors and handler failures with stack, context and environment. Review locally with Perlbrew using `perl DEV/bin/hbc-errors PROFILE_DIRECTORY`. Append a row number for details. The viewer belongs in the development checkout only.
- Diagnostic sampling keeps the first occurrence, every hundredth and the next occurrence after an hour. Counts in the viewer cover sampled intervals only. Up to 512 signatures are tracked per reporter. Both logs rotate to one previous file at 10 MiB by default (constructor option max_bytes).
- Redaction is best effort. Keep logs private and review paths and messages before sharing. Never pass raw request bodies, credentials or metainfo to the reporter.

## Runtime and development modules

HBClient::Errors diagnoses failures and builds diagnostic records. HBClient::Log owns file output, sampling, rotation and STDERR fallback. Other callers can use `$log->write_record('logs/activity.log', $record)` directly. Supply safe structured fields and use `HBClient::Log::clean` on untrusted text before logging.

Ship lib/ and share/ without the repository DEV/ directory. The profile's DEV/errors.log still works. To enable Git revision details in a checkout, add DEV/lib to Perl's module search path. Run `prove -l -I DEV/lib t` for development or `prove -l t` without that path. Only Errors::diagnose requests the optional provider.
