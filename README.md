# HBClient

The first component is the SQLite profile database. Use Perlbrew Perl 5.40 with DBI and DBD::SQLite. Run `prove -l t` from the repository root. Tests use temporary profiles.

## Profile configuration

If you have no existing `~/.hbclientrc`, copy [the repository template](.hbclientrc) there. The database directory and working directory do not select configuration. All assignments in the template are commented out and document their defaults. Uncomment the settings to change. No configuration file is required for ordinary defaults. The application never rewrites the file.

HBClient::DB::Core reads `~/.hbclientrc` when constructed. An explicit file replaces the home file entirely. Pass `config_path => $path` to read a specific file instead. Explicit constructor settings override the selected file, which overrides built-in defaults. File errors are reported even if an override would mask them. Use `backup_qty` in place of the old constructor option `retain`. The configured SQL batch size, rotation, forecast and reserve settings apply immediately to new objects.

`HBClient::Config->new()` reads the same settings independently. Use `$config->get('backup_interval')` to retrieve seconds. Names are case-sensitive. An assignment must appear in its declared section. Duplicate keys, unknown settings or sections, invalid values and missing explicit files are errors. Comments start with # or a semicolon on their own line or after whitespace. Booleans are 0 or 1. Durations use a positive integer followed by s, m, h, d or w. A bare 0 disables an interval or activity trigger. The retry delay must be positive.

### Persistent backup scheduling state

Schema version 2 adds one backup_state row. The backup_state() method returns operation_count, last_backup_operations, last_backup_epoch, last_backup_id and the calculated operations_since_backup. A new profile starts at zero with no previous ID or timestamp. Upgrading from version 1 records the safety snapshot without inventing earlier activity.

Each verified dataset counts once on commit, regardless of child row count. Failed attempts and rejected datasets contribute nothing. An accepted redundant write counts if the caller submitted it. Pass count_operations => 0 on a verified batch of routine statistics. Keep those updates in a separate batch from counted operations.

For ordinary transaction and savepoint calls use operations => N after the callback. The default is zero. Declare only the work belonging to that scope, excluding work already counted in nested scopes. SQLite commits or rolls back the counters with the data. Reads, maintenance and backup bookkeeping add no operations.

Publishing a verified snapshot pair advances the live baseline to the current count and the manifest's epoch and ID. On restoration, the staged copy takes its baseline from the selected managed snapshot. Filesystem publication and the SQLite state update are separate. If bookkeeping fails after publication, the new pair stays on disk, the old baseline remains due and the caller receives an error. A retry can produce an additional backup.

### Database modules and backup objects

Load `HBClient::DB::Core` once. The files under `lib/HBClient/DB/` share that package, its transaction state and its connection locks. They group schema validation, recovery, transactions, verified writes, maintenance and backup SQL. Schedule backups with `HBClient::Scheduler::Backup`.

```perl
my $backup = $db->backup( as_object => 1 );
my $inventory = $db->backup_inventory;
$db->close;
$backup->verify;
my $latest = $inventory->newest_verified;
```

The default `$db->backup` and scheduler result still provide paths. A managed backup object retains the manifest identity and path independently of the writer. It exposes id, database_id, schema_version, created, size and checksum. Verification checks the original manifest fields, digest, SQLite integrity, database identity and migration history. Failure raises an exception. Disconnect the read-only handle returned by `open_verified` when finished. A new destination can accept the object directly through `$destination->db_restore($backup)`.

For offline inspection, load `HBClient::Backup::Inventory` and construct it with `root => $profile` and optionally `expected_id => $database_id`, `directory => $backup_directory` or a custom migrations directory. No live database is required. Each inspection reads the current inventory. Use `scan` for one consistent listing of managed objects and incomplete paths. The count, oldest and newest methods use discovery in filename order. Only `newest_verified` checks the full contents, skipping unusable candidates without deleting them. It rejects ambiguous database identities. Use `HBClient::Backup::Snapshot->new(root => $profile, path => $path)` to inspect a specific managed pair. The root supplies a destination for diagnostic logs.

### Backup scheduling decisions

Create `HBClient::Scheduler::Backup->new(db => $db)` for the open writer. It uses the profile's effective configuration and the system clock. Tests may supply `clock => sub { return $epoch }` and an optional HBClient::Config object via `config`.

- `$scheduler->status` returns the disposition, a boolean due flag and a reasons list. For an eligible writer it also includes the persistent counters, interval deadline, seconds remaining, overdue seconds and operations remaining.
- `$scheduler->due` checks the same conditions and returns the boolean. If you also need the reasons, read status once.
- DUE means the interval elapsed or the committed operation threshold was reached. Simultaneous triggers produce one decision with both reasons. WAITING means neither enabled threshold has been reached. DISABLED means both periodic triggers are zero.
- DEFERRED avoids reading uncommitted activity during a transaction. SUSPENDED covers independent readers, inherited handles and detected external modifications awaiting review. The blocked_by field explains the decision.

The default interval is 24 hours, including idle time. The first deadline uses the database creation timestamp until there is a verified backup. The default activity threshold is 10,000 operations. Zero disables either trigger independently and leaves its countdown undefined. Checking status never writes a snapshot or advances the baseline. An overdue backup remains due across restarts and failed attempts until a successful backup updates the scheduling state.

Call `$scheduler->run` on each application tick. It returns the decision with attempted set to zero when no work can start. When due, it attempts one backup for all outstanding triggers, including missed intervals. COMPLETED includes the snapshot path and reasons. Other checks on that writer defer during execution. The scheduler installs no timer. Startup, import and recovery triggers default to enabled and operate independently of the two periodic thresholds.

- Once startup has stabilized, call `$scheduler->run(ready => 1)` before accepting new work. This signals startup once per writer session. Repeat the call if deferred inside a transaction.
- After `db_restore` or a successful `db_rebuild`, finish reconciliation before signaling readiness. Until then, automatic attempts defer, including periodic ones. Startup and recovery share one snapshot if both are enabled. Disable both to skip that snapshot.
- For an import, call `$db->verified_batches($datasets, bulk_import => 1, ...)` and then `$scheduler->run`. Only a completed run with committed records signals an import. Empty, fully rejected or aborted runs and routine batch updates do not signal completion. Committed operations still count toward the activity threshold.
- Event flags are shared by schedulers on the writer. A successful manual or automatic backup satisfies pending events. Before an attempt, new signals are held in memory. On failure the saved retry includes event reasons, so the next session can retry even with periodic triggers disabled.

FAILED includes the error message. While the writer remains eligible and its baseline is unchanged, the scheduler saves a retry deadline measured from failure (default 15 minutes). RETRY_WAIT reports the remaining seconds and outstanding reasons. Additional activity cannot bypass the delay. If saving the deadline fails, retry_persisted is false and retry_error describes why. The delay then lasts only in memory and may be lost on restart. A successful manual backup clears the delay.

### Changing backup retention

The writer records the effective `backup_qty` and observation time when it opens. An increase allows future backups to fill the additional slots. A decrease starts a new count of verified replacements. For example, reducing ten to three keeps all ten through two successful backups under normal storage conditions. The third successful backup triggers verification and retirement of the excess pairs. Allow space for thirteen snapshots at the peak. A separately enabled low-space early retirement can still remove one pair and precludes a bulk purge on that attempt.

`$db->backup_status->{retention}` reports target, changed_epoch, deferred and replacements. Manual and scheduled backups count once their publication and bookkeeping succeed. The count survives restarts. HBClient checks the recorded backup IDs against available pairs in publication order before cleanup. A missing replacement cannot satisfy the target. Failed verification postpones cleanup. A filesystem failure can leave a partial cleanup for the next successful backup.

Changing the target again resets progress. An increase that still leaves an overfull inventory starts a fresh wait at the new target. Restoring a database resets progress against the destination inventory. Opening a legacy overfull profile starts the same waiting period. Migration safety copies do not count as replacements.


## Database lifecycle

`HBClient::DB::Core->new(root => $directory)` selects an existing local profile directory. Keep it outside the repository. Each local profile permits one writable HBClient instance and independent readers. During startup, the profile directory has a short exclusive lock for a writer or a shared lock for readers. Contention fails immediately. Retry after startup completes.

The writer holds an advisory lock on hbclient.lock until disconnect or process exit. Leave this file in place. Its existence alone does not indicate ownership. External software opening SQLite directly does not participate in this protocol. Open fresh connections in child processes and avoid inheriting live database handles.

- `$db->initialize(create => 1)` explicitly creates hbclient.db.
- `$db->initialize(expected_id => $id)` opens an existing profile, checks the optional identity and applies pending migrations after a verified backup.
- `$db->initialize(read_only => 1)` opens a current, existing database with SQLite read-only and query-only protections. It allows verification and backup status inspection, refuses creation, restore, migrations, transactions and backup rotation, and can be combined with expected_id. Errors still use the normal file logging policy.
- `$db->verify` runs SQLite integrity, foreign key and migration history checks.
- `$db->backup` returns a verified snapshot path under backups/.
- `$db->initialize(restore => $snapshot)` restores into a profile with no database. Verify the recovered profile before changing which profile you use.
- `$db->close` disconnects.

Initialization and verification return database_id and schema_version. Failures raise exceptions. The application must retain the expected ID independently. Creation and snapshot publication require local hard-link support. Copy backups off the profile volume for disaster recovery.

Append numbered SQL files under share/migrations. Keep applied files immutable. The engine owns transaction control. Migration SQL must not commit or roll back independently.

## Creation and recovery

Use a closed DB object with a new destination profile. These methods never overwrite an existing database, bypass a review marker or remove a stranded journal. Keep the damaged profile intact and verify the new one before switching the application to it.

- `$db->db_create()` builds an empty database from the distributed migrations and generates a fresh database_id.
- `$db->db_restore($path, expected_id => $id)` uses only the selected standalone snapshot. The expected ID is optional. Creation and explicit restoration open the writer and return database_id and schema_version on success. Failures raise exceptions. There is no automatic fallback for a nominated path.
- `$db->db_rebuild(expected_id => $id, backup_dir => $directory)` searches timestamped backup pairs newest first. Both arguments are optional. Pass the known database_id when possible. Multiple lineages require an explicit identity. Supplying backup_dir keeps that directory read-only, even when files fail verification.

An explicit rebuild returns a disposition. RESTORED includes the selected source and retains its database_id. CREATED means a fresh identity and empty schema after an empty or conclusively exhausted inventory. Both leave a verified writer open. DEFERRED means recovery remains unresolved, such as a busy or unavailable backup directory, ambiguous identity or unverified candidates with no usable alternative. FAILED carries the operation error, including insufficient destination space. Neither condition authorizes a fresh installation. The caller handles client reconciliation and repopulation.

The default inventory is the destination profile's backups/ directory. An absent default directory counts as an empty inventory. Supply backup_dir explicitly for an expected external location so an absent mount defers recovery. Only a rebuild of the default managed inventory may purge confirmed corrupt pairs. It logs the rejected candidate and checks for file changes before retirement. A failed read, missing checksum, incompatible migration or identity mismatch does not authorize deletion. Ordinary startup never triggers a rebuild.

### Planned CLI option

`hbclient --from_db /path/to/our_db.db` is planned. No CLI switch is installed yet. It will call db_restore with an independent destination profile. Close the source writer and checkpoint outstanding WAL data first. A missing, damaged or mismatched nominated source stops the operation. It never selects another backup or creates a blank database.

### Snapshot verification

New backups use an adjacent .db.json manifest with a unique backup_id, original database_id, schema_version, creation epoch, byte size and SHA-256. Keep both files together. The digest detects accidental changes and cannot authenticate a pair if someone replaces both files. Backup status inventories managed pairs by identity. Recovery verifies checksums and SQLite integrity before trusting a candidate. Early rotation also verifies the surviving pairs. Normal and early retirement remove both members.

Explicit restoration also accepts a .db.sha256 file containing a lowercase SHA-256 digest with an optional final newline. Conflicting or malformed companions are refused. A legacy database without either companion requires a warning and full SQLite validation. Legacy files are excluded from automatic rotation and cannot be silently adopted by a rebuild. The existing clean-shutdown hbclient.db.sha256 remains separate from managed backup metadata.

## Error handling

Each DB object creates a profile-specific HBClient::Errors instance or accepts one via `errors => $errors`. Public DB operations log a failure once and raise the original message. A failed rollback gets a separate critical event with the primary cause. Before a valid profile exists, errors go to STDERR.

Use `report(condition => ..., operation => ..., message => ..., severity => ..., scope => ...)` for nonfatal reports. Callers decide whether to retry, stop or continue. Supply callbacks by condition in the constructor's handlers hash. Pass a stable variant name via `variant` when different cases share a message and origin. Each handler receives the sanitized event and returns a hash. Only `handled => 1` confirms full resolution of this occurrence. Optional `action` and `findings` are plain text. Missing, incomplete and failed handlers fall through automatically. Generic processing only logs and tallies. It never supplies an action. Preview mode (`preview => 1`) skips logging and callbacks.

- logs/errors.log contains JSON lines pairing an event with its handler outcome by event_id. The outcome includes resolution, specific handler evidence and the current count for unresolved occurrences. The return value distinguishes handled from logged.
- DEV/errors.log samples unresolved variants and handler failures with stack, context and environment. Review locally with Perlbrew using `perl DEV/bin/hbc-errors PROFILE_DIRECTORY`. Append a row number for details. The viewer belongs in the development checkout only.
- Diagnostic sampling keeps the first occurrence, every hundredth and the next occurrence after an hour. Counts in the viewer cover sampled intervals only. Up to 512 signatures are tracked per reporter. Both logs rotate to one previous file at 10 MiB by default (constructor option max_bytes).
- Redaction is best effort. Keep logs private and review paths and messages before sharing. Never pass raw request bodies, credentials or metainfo to the reporter.

## Runtime and development modules

HBClient::Errors diagnoses failures and builds diagnostic records. HBClient::Log owns file output, sampling, rotation and STDERR fallback. Other callers can use `$log->write_record('logs/activity.log', $record)` directly. Supply safe structured fields and use `HBClient::Log::clean` on untrusted text before logging.

Ship lib/ and share/ without the repository DEV/ directory. The profile's DEV/errors.log still works. To enable Git revision details in a checkout, add DEV/lib to Perl's module search path. Run `prove -l -I DEV/lib t` for development or `prove -l t` without that path. Only Errors::diagnose requests the optional provider.

## Shared storage assessment

`HBClient::Storage->new(reserve_percent => 2)` accepts an optional `space_probe` callback returning total and available bytes for the supplied absolute directory. By default it runs df. `status(path => $directory)` measures an existing writable destination and returns capacity_bytes, available_bytes, reserve_bytes and usable_bytes. NORMAL here means a successful measurement.

Call `assess(path => $directory, required => $bytes, anticipated => $forecast)` for a decision. The optional forecast is total demand including the immediate operation. Both amounts exclude the reserve. NORMAL and WARNING allow execution. WARNING means only the forecast exceeds usable space. INSUFFICIENT_SPACE blocks execution. The result includes allowed, shortfall_bytes and forecast_shortfall_bytes. Measurements do not reserve space.

Pass `volume_online => 0` when the caller knows the intended volume is offline. The module does not track volume UUIDs. VOLUME_OFFLINE, ACCESS_DENIED and UNKNOWN all block execution without inventing capacity. A missing directory or a failed probe is UNKNOWN. Callers own diagnostics and recovery. Backups retain their normal, warning and blocked levels and report unavailable measurements through backup_probe_failed.

Import `human_bytes` and `utc_timestamp` from HBClient::Utils for display. Sizes use binary units. Use `minimum => 1` to round space requests upward. Timestamps use UTC and whole epoch seconds.

## Profile creation and restoration

Before copying a database to a new profile, HBClient measures the SQLite page count times page size and requires that much available space above the configured reserve on the destination volume. Creation builds the empty schema in memory. Restoration reads a validated snapshot through a read-only connection. Neither operation retires backups to make room.

HBClient verifies the staged copy and rechecks the reserve before installing it by hard link. The final check does not charge for the same pages twice. Insufficient space (profile_space_low) or unavailable measurements (profile_probe_failed) abort installation and discard the temporary copy. Retry initialization when capacity is available. Existing profiles can still open under low space. The next backup forecast remains advisory.

## Schema upgrades and verified imports

For an existing database, HBClient budgets one current image for schema growth and another for journal or working space above the profile reserve. It adds one image for the safety snapshot when backups share the profile filesystem. It checks again after that snapshot and checks logical growth before committing the upgrade. Restoring an older snapshot checks migration headroom on the staged database without taking another backup. Creating a blank profile builds the schema in memory.

Both verified write methods estimate each pending dataset from its serialized size plus dataset token, rounded up to SQLite pages. The batch allowance doubles the sum plus one page for index and journal overhead. A run checks the profile before starting, charges committed estimates against that measurement and refreshes at batch boundaries after ten commits or five seconds, before retries and when less than twice the next allowance remains. It also checks before committing the last batch, unexpectedly large growth, long attempts and batches near the reserve. A separate verified_batch call starts a new assessment.

A blocked preflight leaves untouched records unattempted. If a check fails during a transaction, the current transaction rolls back and prior commits stand. Use the partial report to decide what to resume. These conservative estimates may refuse work that could fit. They cannot reserve capacity, predict arbitrary SQL expansion or guarantee free space on a separate SQLite temporary volume. Direct transaction callbacks do not automatically receive import estimates.

## Database maintenance

Maintenance runs only on request. Both status methods are available to independent readers. Call them outside active transactions for a current view.

- `$db->database_status` runs a quick integrity check and reports identity, schema, journal mode, logical size, reusable pages, writer ownership, external change status, profile storage and the backup forecast. An unavailable forecast is marked unknown. Use verify for full integrity checking.
- `$db->maintenance_status` returns the storage assessment for each operation and the writer's SQLite optimization preview. The optimize_candidates field is undef when the preview is unavailable, including on read-only connections. An empty list means SQLite proposed no updates. Reusable bytes count whole free pages, which can also be reused by future inserts.
- `$db->optimize` asks SQLite to consider all main database tables for planner statistics. Its estimated allowance is one page per table and index plus two pages, doubled for journaling. It checks growth and reserve inside the transaction before commit.
- `$db->vacuum` rebuilds the main database. It requires twice the logical database size above the reserve and performs full validation before and after. SQLite controls the rebuild transaction. An error during post-validation cannot roll back a completed rebuild. Use explicit primary keys for stable identities since implicit rowids may change.

Both operations require the owning writer outside a transaction. Neither creates or rotates backups. They return before_bytes, after_bytes and reclaimed_bytes based on logical pages. A WAL checkpoint or filesystem behavior can delay physical recovery. The storage probe cannot guarantee temporary space on another volume or prevent concurrent disk use.

## Backup storage

Pass `backup_qty => 3`, `space_multiplier => 1.5` and `reserve_percent => 2` to the constructor to override these defaults. The reserve is a percentage of the backup volume's total capacity. The engine queries the destination with df before each manual or migration snapshot. Startup and post-rotation checks warn on STDERR and in the profile log. Call `$db->backup_status` to refresh the forecast after an import.

- Execution requires the current SQLite page count times page size plus the reserve. An unknown capacity blocks the attempt.
- The forecast uses the larger of current size and the mean size of the newest retained snapshots. Multiply by unfilled slots plus the space multiplier, then add the reserve. A forecast warning permits a backup if the execution threshold is met.
- Verified snapshots use UTC names like `hbclient-20261229-140000-123456.db`. Only matching names with this database identity participate. Older randomly named backups, symlinks and unrelated databases are left alone. Normally the oldest excess snapshot is retired after publishing a verified replacement. Deferred retention cleanup can retire multiple excess pairs together. Failed cleanup is reported and may leave extra files.
- These checks estimate space and cannot prevent competing writes or filesystem errors. Keep independent off-volume backups.

### Early rotation

Constructor options default to `early_rotation => 1` and `minimum_retained => 2`. Set the former to 0 to require space for the replacement before retiring anything. The minimum may be increased. It applies only to early retirement, which is unavailable at or below that count.

Only an actual backup attempt below the execution threshold can trigger early retirement. HBClient verifies the managed snapshots and checks that the oldest alone could cover the shortfall without dipping into the reserve. After retiring it, HBClient logs a warning and measures free space again. If space is still low or the replacement fails, the old snapshot is already gone. No second retirement occurs. Capacity forecasts, startup checks and warning-only conditions never cause early retirement.

## Transactions and savepoints

Call `$db->transaction(sub { ... })` with a zero-argument callback. Use DB methods within the callback. Keep network traffic, payload changes and expensive parsing outside the transaction. The callback must return a hash reference with an explicit scalar `ok` value of 1 or 0. Additional fields are returned unchanged.

- `ok => 1` accepts the work. Only the outermost transaction commits it.
- `ok => 0` deliberately rejects the current scope and rolls back its changes. The caller owns any record-level reporting and decides whether to proceed.
- A nested transaction uses a savepoint. Explicit `$db->savepoint(sub { ... })` requires an active transaction. Check scope with `$db->in_transaction`.
- Exceptions and invalid results abort the entire transaction. Catching a savepoint exception inside a callback cannot turn it into a successful commit. A failed outer rollback closes the connection and requires explicit reinitialization.
- Backup and close are prohibited during transactions. Migrations share the outer transaction implementation and remain all-or-nothing.

## Verified batch writes

Use `$db->verified_batches(\%datasets, validate => $validate, write => $writer, read => $reader)` for automatic splitting in sorted token order. The default is 100 datasets per transaction, adjustable through `sql_batch_size`. For one explicit transaction use `verified_batch` with the same required callbacks. Earlier commits survive a later failure.

A token is a caller-chosen hash key for one indivisible dataset. It only correlates submissions, returned projections and reports. A new row can have a token before SQLite assigns its hbid. Group all children that must succeed together under the same token. Database methods must reject ambiguous or duplicate targets before collapsing them into a map.

- The validator receives the token and a copy of the proposed record. Return undef to accept or a log-safe reason to reject that dataset before any writes. Each dataset must be a hash. Torrent callers keyed by ih use `\&HBClient::Torrent::Identity::validate` explicitly. The engine imposes no torrent key convention.
- The writer receives the token and a fresh deep copy per attempt. Perform SQL on the current connection and return a nonempty hash of defined lookup fields, for example `{hbid => $dbh->sqlite_last_insert_rowid}` immediately after insertion or `{ih => $ih, file_index => 0}`. Throw on failure. No external side effects or transaction control.
- The reader receives a copy of the token-to-identity map. Query the same connection independently using those identities and return projections keyed by the submitted tokens. Omit a token for a missing dataset. Throw on query failure. Extra tokens abort the transaction.
- The report's `identities` map contains only committed tokens and their final database identities. Discard provisional IDs after rollback. Retry the surviving datasets once, obtaining fresh identities. A mismatched child rejects its entire submitted dataset.
- Use plain hashes, ordered arrays, scalars and undef. At every hash level, submitted keys must exist even when their value is undef. Ignore additional retrieved fields. Array lengths and order remain exact. Scalar comparison is exact string equality, including binary strings. Normalize representations before submission where appropriate. The engine cannot detect unrelated changes outside the reader's projection.
- Both methods return a summary. To retain it across a runtime exception, pass a separate empty hash with `report => \%report`. Catch the exception and inspect the hash before deciding how to resume. Invalid method arguments still raise an exception before processing.
- The four outcomes are disjoint. `committed` lists confirmed commits. `rejected` maps each invalid key or record and each verification mismatch to its reason. `failed` lists remaining records whose writes were attempted on either pass but whose commit was never confirmed. `unattempted` lists records the writer never reached, including any in the interrupted batch. Verify database state before replaying a run with an uncertain commit or failed rollback.
- Counts include the interrupted batch and attempts started. An aborted run sets ok=0. Partial success has ok=1. All rejected has ok=0. Empty input is a successful no-op. Mismatches reach Errors.pm after rollback without logging raw field values. Only mismatches permit one retry. A second mismatch, unexpected dataset token, concurrent change between attempts or SQL failure raises an exception.
- Run `perl -Ilib DEV/bin/benchmark-verified` with Perlbrew from the checkout. Output columns are round, batch size, files per torrent, mode, total milliseconds and individual batch durations in milliseconds. Benchmark profiles are disposable.

## Database stress test

From the checkout, run `/usr/bin/time -l perl DEV/bin/stress-db` with Perlbrew. Optional arguments are torrent count (a positive multiple of 100) and random seed. Defaults are 100000 and 42148. For a quick check use `perl DEV/bin/stress-db 1000`.

The utility creates temporary profiles and accepts no database path. It compares plain and verified insert times, applies shuffled partial updates with deliberate mismatches, tests retry limits and competing writers, and exits a child process mid-transaction. A separate reader compares all synthetic rows against an in-memory reference after each phase. Use the timer's maximum resident set size for process memory including the reference dataset.

## External database changes

Keep one writer connection per profile. HBClient compares SQLite data_version on that connection and checks the database file identity during startup, before transaction callbacks (including retries), around backups and at shutdown. Call `$db->check_external_changes` periodically from the application's idle loop outside a transaction. The database module has no background timer. Configure journal mode before opening a writer session. Switching modes during a session can change the counter.

Call `$db->close` explicitly. The writer checks for interference, checkpoints WAL if needed, disconnects and publishes hbclient.db.sha256 while holding the application lock. The next writer verifies and consumes the digest before migrations or ordinary writes. Readers leave it alone. A missing digest on an existing profile triggers a warning and full integrity checks, including on first adoption. This cannot establish whether valid data changed during an unclean shutdown. An incomplete checkpoint leaves no trusted digest.

A detected external change suspends writes and backups and creates hbclient.db.review. Inspect logs/errors.log and use a read-only connection to assess the changes. Preserve the profile and compare it with a trusted snapshot before accepting edits. If accepting the inspected database, close all connections and archive the review marker and any stale checksum outside the profile. The next writer will perform full validation. Otherwise recover a verified snapshot into a separate profile.

These checks detect accidental changes at checkpoints. They cannot exclude uncooperative writers during shutdown or authenticate files against someone able to replace both database and digest.

## Planning injector batches

Configure `maximum_batch_datasets` (100) and `maximum_batch_operations` (10,000) under `[injector]`. Both require positive integers. Pass the profile's config object to `HBClient::Injector::Batch->new(config => $config, errors => $errors)`. The planner never opens a database.

For each ih, call `required_operations($changes)` with only the planned writes. An optional `torrent` hash counts once and each entry in the optional `occurrences` and `files` arrays counts once. Omit unchanged rows and skip zero-work datasets. Pass the resulting ih-to-count map to `plan(\%work)`. Its report contains `rejected` and ordered `batches`. Each batch has `keys` (sorted ih values), `operations` and an `oversized` flag. Adding a dataset that exceeds either limit starts a new batch. A single oversized dataset stays intact in its own batch.

The caller retains the original datasets. Submit each planned subset to `verified_batch` as one transaction. The separate `sql_batch_size` applies to automatic database splitting via `verified_batches`. Planned row counts do not change backup accounting.

For a read-only estimate of a fresh import, pipe NUL-separated .torrent paths to Perlbrew's `perl -Ilib DEV/bin/benchmark-injector`. It models one keeper per successfully decoded identity, compares three operation limits and reports median planning time over 21 passes. It never writes torrent records.

## Database table methods

Schema 7 renames `torrent_occurrences.origin` to `source` for acquisition provenance. The independent `torrents.source` field still represents native metainfo. Use the existing HBClient::DB::Core connection for all three methods.

- `$db->select(table => 'torrent_occurrences', fields => [qw(hbid ih)], where => {volume_uuid => $uuid, md5 => \@digests})` returns an array of hashes ordered by primary key. Specify fields explicitly. Omitting where reads all rows. Predicates use equality joined by AND. An undef matches SQL NULL. One field may take an array of defined values, with an empty array matching nothing. Large lists use multiple statements. Use an enclosing transaction for a consistent writer snapshot across statements.
- `$db->insert(table => 'torrent_files', records => \@rows)` accepts a nonempty array and returns primary key hashes in input order. Omit generated hbid values. A new torrent requires an explicit transaction containing its first occurrence, then its torrent row and any manifest rows. Bind binary fields as raw octets. Provide serialized path components and link targets before submission.
- `$db->update(table => 'torrent_occurrences', where => {hbid => $id}, set => {last_seen => $now})` returns the updated key hash. Supply the full primary key only. A missing target fails. Omitted columns stay unchanged and an explicit undef assigns NULL where allowed. Manifest updates and changes to primary keys or an occurrence's ih are prohibited.

Only the three registered torrent tables and their named columns are accessible. A standalone write uses one atomic transaction and counts as one logical operation. Enclosing transactions own their own accounting. For verified ingestion use these methods inside the verified writer and reader callbacks. Generated keys remain provisional until commit. A failed write aborts the transaction even if the callback catches the exception.

## Local acquisition settings

In `~/.hbclientrc`, list one absolute or `~/` directory per line under `[exclude]`. Put comments on separate lines. Discovery prunes these paths before traversal and accepts offline paths. Move any old `[injector]` JSON exclusions into this section. List client identifiers under `[installed clients]`. Client adapters are pending, so keep managed directories explicitly excluded. Inventory benchmarks use their own input lists.

```ini
[exclude]
~/foo/bar/

[installed clients]
qbittorrent
```

Schema 8 adds nullable `inode` and `ctime` to torrent_occurrences. For new complete observations, use signed Unix microseconds for both file timestamps, mtime and ctime. The latter records the last filesystem status change. The upgrade preserves existing mtime values unchanged. A missing inode or ctime requires a fresh observation before reusing cached data. These fields describe the .torrent file, independently of download progress.

## Volume discovery on macOS

The volume probe uses diskutil and XML::LibXML. Configure [discovery] and [volumes] in ~/.hbclientrc using the repository template. Each permission names a filesystem UUID. A renamed volume retains its preference. The default ask policy defers traversal until a decision is supplied. There is no interactive installer yet.

Use HBClient::Injector::Volume->discover($db, $source, \@roots) with an open database and a Source::Core instance to retain observations. Discovery records eligible excluded and unmounted disks without traversing them. Last known mount points are historical data only. Unavailable disks do not authorize file operations. Readonly allows discovery and prevents write authorization even on writable filesystems. Future mutation callers must invoke Source::Volume->require_write on existing sources and destination directories before changing them.

Run a one-time inventory with Perlbrew Perl from the checkout.

    perl -Ilib DEV/bin/discover-local --readonly-unknown "$HOME" /Volumes/*

This uses a disposable registry. The flag temporarily permits read-only discovery on undecided volumes. Explicit permissions and directory exclusions still apply. Exit status 2 indicates incomplete discovery or failed path verification.

## Local fingerprint comparison

Run `perl -Ilib DEV/bin/precull-local "$HOME" /Volumes/*` with Perlbrew Perl. This two-pass dry run uses a disposable database and diagnostic directory. It closes and reopens the database between passes, traverses eligible roots again and treats undecided volumes as readonly for the run. Explicit exclusions still apply. Exit status 2 means some paths or records could not be processed.

Pass the discovery result to `HBClient::Injector::Local->compare` on an injector instance. It checks the volume UUID and relative path, then inode, size, mtime and ctime. Stable fingerprints reuse stored identities. Changed and new files are read once, checked for changes and grouped by whole-file MD5 and ih. The first shallow decode of an unfamiliar MD5 for an already observed ih produces a `known_ih_unrecognized_md5` notice. Counts include identities observed earlier in the same pass. They cannot distinguish old discarded metadata from a genuinely new variant.

Call `retain` with that comparison to persist identified readonly occurrences in verified batches. Each protected path keeps its own hbid. Unchanged occurrences require no writes. A changed ih at an existing path is deferred for reconciliation. Writable candidates remain available for later keeper selection. Shallow identification does not validate a payload manifest or authorize filesystem cleanup.

### Tracker imghost preferences

On macOS, use Perlbrew Perl from the repository root with an existing, populated profile directory. The picker opens the profile as its writer, including normal startup migrations.

```sh
perl DEV/bin/imghost-picker "/path/to/profile"
```

Select the tracker, then an available imghost or **New…**. Enter only the hostname and confirm with **Save**. The previous preferred host becomes an alternative in the same transaction. Cancel leaves preferences unchanged. A new association does not verify availability, authorize a network request, edit a torrent or change a replacement rule.

Schema 19 separates tracker-specific roles from global domain safety. Local acquisition establishes the reviewed Empornium associations and exact metadata rules when it recognizes the tracker owner. Rejected associations and disabled rules survive subsequent scans. A blocked host retains its recorded role but is unavailable in the picker.
