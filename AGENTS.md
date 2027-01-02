# HBClient conventions

**Aim for the beach, not the weeds.**

Build a practical standalone BitTorrent client with strong recovery capabilities. Favor readable code and simple solutions to demonstrated problems. Let generic diagnostics capture uncommon cases and put peripheral improvements in TODO.md so the core client keeps moving forward.

- Implement known common cases first. Route unexpected variants to the generic DEV handler with safe, useful context and continue unaffected work. Use observed frequency, severity and practical consequences to prioritize specific handlers. Rare conditions may remain generic indefinitely. Preserve safety checks when an operation cannot proceed reliably.

- Use Perlbrew Perl exclusively, including for tests and tools. Never use system Perl. Use Perl 5.40 signatures and common::sense.
- Before saving Perl changes, run the user's Perlbrew perltidy with ~/.perltidyrc on every changed Perl file, including tests. Review the result and run tests after formatting.
- Optimize for following an operation from beginning to end. Normally keep single-caller logic inline. Extract substantial repeated logic shared by multiple callers. Leave a few straightforward lines inline. Apply the same restraint to module boundaries.
- Use descriptive variable and method names. Familiar names such as $ih, $hbid, $db, $dbh, $sth, $md5, $uuid and obvious loop counters are fine.
- Prefer “unless ( $database_exists ) { ... }” for simple negative conditions. Use explicit blocks. When a block has multiple failure paths, put each condition first in an explicit if or unless block, with die inside. Reserve trailing conditionals for isolated simple guards where they improve readability. Avoid clever expressions, nested ternaries and long call chains.
- Separate stages of longer routines with descriptive section comments. Explain intent, especially deferred work, recovery decisions and seemingly incomplete data.
- Use ih as the authoritative content-derived torrent identity across all acquisition sources. HBClient may calculate it or receive it. Use hbid to identify a specific occurrence of that identity.
- Every known ih must have at least one hbid and may have several. Each hbid belongs to one ih and is unique within the HBClient installation. Independent installations may assign different numbers. Reserve hbid for occurrences.
- An occurrence can exist without a physical .torrent file, a payload or complete metadata. Enrich it as information arrives. Repeated observations of the same occurrence should preserve its hbid.
- Establish the first occurrence together with its ih. Consolidation may retire redundant occurrences but must preserve at least one for each retained ih. Removing a torrent from active operation must preserve its participation history.
- Never normalize, repair or change case of an ih. Validate exact lowercase ASCII hexadecimal length by version (40 for v1, 64 for v2). Only explicit user-entered v1 tokens may have surrounding ASCII whitespace stripped. Reject invalid records individually with diagnostic context.
- Rank metadata key usage by distinct torrent identities. Track physical copies separately.
- HBClient is standalone. QBTL and qBittorrent are references and import sources. Keep SQL and schema migrations in HBClient::DB::Core. Keep filesystem payload operations, network calls, business decisions and UI outside it.
- Missing or unreadable data never establishes absence. Use disposable profiles for tests. Never initialize over a missing established database. Keep user data outside Git.

## Deployment and ownership

- Keep the tracked root `.hbclientrc` a template only. Use runtime overrides over the selected file over defaults. Explicit `config_path` replaces `~/.hbclientrc`. Never select a configuration by database root. Isolate tests with temporary homes and explicit fixture paths.

- Keep the same core usable from a desktop application, a background process independent of the GUI, or an unattended service. GUI, CLI and API callers handle interaction. Keep prompts and platform-specific session management outside the core.
- Support configurable storage paths. Do not assume a graphical login, a particular home directory or a dedicated service account.
- Distinguish the account running HBClient, the database owner and the payload owner. They may differ. Check effective access for each operation, including permissions granted through groups or ACLs. Restrict database and backup access independently of payload access.
- Expect authorized users to manage payloads directly. Preserve the torrent manifest as the expected layout and record filesystem observations separately. Reconcile moves, renames, edits and deletions before acting. Never assume unrelated files in a shared directory belong to a torrent or blindly overwrite or delete them.
- An offline volume or denied access leaves payload status unknown. Defer affected work and let unrelated work continue.

## Nouns, verbs and module layout

- Every object represents a noun. Every noun need not be an object. Use descriptive nouns for things and verbs for operations. Treat returned values as nouns, whether scalars, collections, reports or objects. Return callbacks when deferred execution is intentional.
- Give a thing its own object when independent identity, state, behavior or lifetime makes it useful. Keep decisions with the owner of the relevant state and authority. Prefer simple Perl values for ordinary results.
- Keep a single-file module at the parent level. When splitting it into components, move the entry point and all components into one directory. Choose namespaces and object ownership independently of file boundaries. Load and instantiate `HBClient::DB::Core` from `DB/Core.pm`. Individual backup files and their inventory use `HBClient::Backup::Snapshot` and `HBClient::Backup::Inventory`.
- A file boundary need not create a new object or call layer. DB/*.pm files contribute methods to HBClient::DB::Core and share its connection, transaction and lock ownership. Avoid forwarding methods or inheritance solely for organization. A substantial independent stage may merit extraction even with a single caller when it makes a long operation easier to follow.
- In each module put new() first when present, then public subroutines in alphabetical order, then a separate alphabetical block of private _subroutines. Keep intent comments with their subroutines.
- Start use declarations with use v5.40; and use common::sense; in that order. Separate groups with a blank line. Alphabetize Perl modules and pragmas together, then alphabetize repository packages in their own group.

## BitTorrent vocabulary and key classification

- Start the torrent model with the metainfo specification. Extend it through additional fields or related tables. Keep the same vocabulary across SQL, Perl variables, hash keys, documentation and user-facing descriptions.
- Preserve exact bencoded key bytes, spelling, case and dictionary context on input, storage and output. For implementation identifiers use underscores for spaces and hyphens where necessary (piece length → piece_length, announce-list → announce_list). Never silently merge keys whose implementation names collide. Use context to distinguish repeated names such as length.
- Classify by key and context. CORE covers the base v1 and v2 specifications. EXTENSION covers identified extensions, with their source recorded. OBSERVED covers encountered keys whose meaning or authority has not been established. HBC covers values calculated, assigned or maintained by HBClient, including ih, hbid and file_count. Describe how each HBC field is obtained instead of creating separate derived and internal categories.
- Distinguish key classification from value availability, requiredness, edit permission and SQL storage. Keep incomplete discoveries possible. Preserve unknown keys and tally them by distinct ih. Separate dynamic dictionary entries and importer-generated labels from actual metainfo keys.

## Keeper provenance

- Preserve the original top-level `encoding` declaration when present. Exclude it from completeness and ranking. Report unexpected declarations during acquisition without transcoding or rewriting the source.

- Preserve the original top-level `creation date` and `created by` values verbatim when present, including across HBClient rewrites. If absent, an otherwise necessary consolidation may supply them from another candidate. Missing or competing provenance never affects completeness, ranking or tie-breaking and never triggers a conflict, consolidation or rewrite on its own.
- Record a separate HBClient `modification date` only on a successful metainfo rewrite. Ignore it for keeper selection. Selection, copying and relocation leave the dates unchanged. Keep all such edits outside the original encoded `info` dictionary.
- Use `created by` for statistical analysis by distinct ih. Group creator families and versions only for reporting. Treat creator popularity as one signal for migration priorities and compare it with installed-client discovery when available.

## Payloads, references and participation

- Keep three independent nouns. A torrent (ih) describes expected content. An occurrence (hbid) identifies an instance of that torrent. A payload is actual data on disk and may be discovered before any matching torrent. Distinguish the .torrent keeper from the payload.
- Preserve one operational .torrent keeper per ih and logical tracker to support cross-seeding. A shared ih establishes content identity only. Each independent tracker relationship must survive consolidation even when the payload is shared. Protect unresolved candidates until ownership and keeper selection are established.
- Distinguish a logical tracker from its announce endpoints. Preserve the original announce field, tier membership and ordering. Require confirmation before merging presumed aliases. Never merge independent private tracker credentials or announce state. Keep tracker-specific reporting separate when changing the keeper hbid.
- Model the payload pointer stack as relational references. Multiple occurrences, even across different ih, may share all or part of a payload. Count distinct current referring hbid values on demand. References can be released in any order. Pausing or losing access never releases them.
- Map expected manifest entries to observed files individually. Protect shared files even across different payload groupings, mapped names and overlapping directories. Equal content alone does not establish shared physical storage. A candidate match is not proof of verification.
- Removing an occurrence from service releases only its own active references. Preserve participation history separately from current payload evidence. Distinguish a previously removed torrent from one never loaded. Ignoring a prompt leaves disk and client state alone while accounting continues.
- Zero remaining references establishes eligibility only. Require separate deletion authorization and recheck references, file identity and availability before acting. Defer uncertain cases. Never cascade a database deletion into filesystem removal.
- Record observed size, verification and completion independently of transfer counters. A fully verified payload may have zero bytes downloaded by HBClient. Verify against each torrent's own layout and piece requirements. Keep actual transfers attributable to the client session and occurrence, with separate tracker reporting state. Never infer traffic from existing data or multiply it by the number of trackers.

## Processing cost and reuse

- Defer expensive work until its results are needed. Apply inexpensive filters before deeper processing. Once data has been acquired or calculated, reuse it while it remains trustworthy. Avoid redundant reads, decoding, hashing, traversal and database queries.
- Choose retention lifetime according to likely reuse and storage cost. Keep transient results in memory when they serve the current pass. Persist useful results across runs when they can be validated cheaply. Document intentional deferrals and what later stage will supply the missing information.

## Interface changes and verification

- Require a concrete compatibility need before preserving a legacy interface. Update callers, tests and development tools with the interface. Never retain a deprecated path solely to satisfy tests or hide a required argument behind a default.
- Keep acquisition, business validation, culling and workload planning outside DB. Database methods own SQL record identification and retrieval, including generated and composite keys. The verified batch engine compares submitted projections by caller-supplied dataset identifiers. Keep a dataset and its children indivisible through rollback and retry.
- Keep verification callbacks in their injector while they have one caller. When adding or revising an injector, and during periodic code reviews, compare its write and read-back callbacks with those of other injectors. Extract substantial repeated SQL interactions into a shared DB component once multiple callers need the same behavior. Keep injector-specific decisions with the caller.
- When asked to commit, push the successful commit with `git push origin main` unless explicitly directed otherwise.

## Acquisition and injection

- Call `discover()` on an `HBClient::Source::Core` instance for local scans. Core assembles exclusions, retains their provenance and passes an explicit path list to `Source::Local`. Local never reads configuration or calls other sources. Use the returned exclusions for reporting.
- HBClient::Source modules discover and acquire data. Local prunes configured exclusions before directory traversal or file inspection. Explicit inputs follow the same rules. Treat inaccessible paths as unknown. Future client adapters can serve multiple configured installations. Migration must be explicit.
- Keep user-quarantined paths in `[exclude]` independent of client ownership. Keep client names in `[installed clients]`. Each future client-specific Source module (e.g. `HBClient::Source::qBittorrent`) resolves its own managed directories from client settings. Keep client-specific knowledge out of Local.
- Combine both sets for ordinary discovery and housekeeping while preserving why each path is excluded. Explicit migration may access only the selected client's managed paths and must still respect user quarantine. Until adapters exist, list managed paths explicitly under `[exclude]`. Both sections take one entry per line.
- HBClient::Injector modules compare observations with stored records, coordinate validation and pre-culling, reconcile metadata and prepare verified batches. Keep keeper selection and file disposition separate from duplicate identification.
- HBClient::DB modules handle SQL, schema, transactions and verification. Source modules do not write inventory records. Injectors use database methods for retrieval and persistence.

- Separate volume observations from configured permissions. Preserve excluded volumes and last known mounts. Never auto-mount or infer absence from failed probes. Use the live UUID and effective permission before any file mutation. Readonly sources can be computationally culled and can serve as the only keeper. Prefer a suitable writable keeper when available. Never queue protected copies for removal.
- Headless discovery automatically defers an undecided volume under `ask` without persisting a refusal. On explicit ADD from removable, external or readonly storage, default to retaining a verified managed .torrent copy. Reuse an equivalent managed keeper where possible. Protect the source and keep payload copying separate. Discovery alone never initiates that copy.

## Runtime and user decisions

- The application runtime owns execution mode and interaction policy. Determine mode at startup and track interface availability separately. A daemon may operate with or without an attached frontend.
- Route questions through a single runtime decision API. Individual modules must never probe for a terminal, detect a GUI, or prompt directly. If interaction is unavailable, defer only the affected work and continue independent tasks.
- Keep unanswered decisions pending across restarts. Deferral grants no permission and records no refusal. Revalidate identity, availability and permissions before acting on a delayed answer.

## Cleanup mode

- Ordinary scans retain every distinct occurrence, including byte-identical writable copies. Reuse decoded data by digest. Keeper selection may run independently and never authorizes culling, consolidation, relocation, rewriting or deletion.
- Cleanup is opt-in per operation. Only an explicit deduplication request in cleanup mode permits pre-culling. Metadata consolidation is a separate choice. Leave every unselected operation off in both interactive and headless runs.

- Tag Cleanup operates independently of torrent cleanup. Users can organize the library without changing torrent files, and recovery or keeper selection can proceed without a tag review. Never let one operation implicitly enable the other.

## Decisions and learning from review

- Automate deterministic decisions within authorized scope. For ambiguous cases, show the evidence, likely alternatives and impact. Leave the choice with the user, persist progress and allow review to resume later. Pending decisions are normal work. Continue unrelated processing without reporting a user deferral as an error.
- Reuse explicit decisions within their original scope. Learn from accepted and rejected suggestions to rank similar future choices and avoid repeated prompts. Explain why a suggestion appears. Similarity alone never authorizes a merge, edit, deletion or global rule. Let users inspect, revise and forget learned preferences. Honor explicit exceptions and never treat skipping or deferring as approval.

## Image host naming

- Use `imghost` for an image host's hostname and `imghost_id` for the foreign key referencing `domains.domain_id`. In Perl use `$imghost` and `$imghost_id`. Name the tracker association table `tracker_imghosts`. Keep the hostname in `domains.hostname` and use `domain_id` for general domain references.
- Several imghosts may serve complementary roles for the same tracker. PREFERRED supplies a default for new hosting decisions only. Require a confirmed replacement rule before substituting a hostname. Preserve the relationship between thumbnails and full-size links, their URL components and surrounding markup.
- Check imghost availability with a known credential-free image URL and verify the response is an image. A 403 at the root alone does not establish failure. Never probe quarantined hosts or infer a replacement from availability alone.

## Domain correction authority

- Record where a correction originated in `source_context` and what it applies to in `context`. Authority flows down from the tracker. A confirmed tracker domain migration authorizes corresponding automatic metadata corrections within that torrent and logical tracker (`relationship_id`). Preserve subdomain labels and all other URL components. An individual hostname edit alone does not establish a parent-domain migration.
- Metadata links can suggest corrections in any direction. They cannot authorize an announce change or a sibling field correction. Require explicit approval for broader contexts, other torrents, tracker-wide or global scope. Apply global safety blocks first and recheck the actual destination, including derived subdomains. Never automatically redirect credentials.
- Resolve narrower scopes first (torrent, tracker, global), then specific contexts before general metadata, then exact hosts before the most specific matching parent. Respect narrower rejections. Defer ambiguity. Selecting an existing corrected copy never authorizes writing changes.

## Quarantine

- Quarantine a trackerless occurrence from participation as soon as inspection establishes that it has no usable tracker, regardless of cause. Preserve its metainfo, payload references and locks. Continue offline recovery and reconciliation. Incomplete inspection is unknown and cannot authorize participation. A matching ih alone never authorizes borrowing credentials.
- Use one confirmed lost-domain registry for tracker requests, redirects, comment links, descriptions and remote artwork. Block the exact hostname and its subdomains at DNS label boundaries before any request or navigation. Preserve the original URL as inactive text. A dead comment link alone does not quarantine a working tracker relationship.
- A confirmed replacement may support a corrected link. Recheck its destination and never transmit credentials to a replacement without explicit authorization. Blocking unsafe destinations takes priority over repairing links.

## Tracker ownership and credentials

- A logical tracker survives changes of domain and protocol. Confirm ownership before linking a new endpoint. Leave tracker_id NULL meanwhile and report unknown_tracker_endpoint through generic diagnostics once per newly acquired endpoint. Defer unanswered association decisions, including in headless mode.
- Preserve announce and announce-list positions per hbid. Use (0,0) for announce and positive, one-based tiers and positions for announce-list. An endpoint template contains no secrets. Keep acquisition evidence separate from operational credential choice.
- torrent_trackers.keeper_hbid is the sole keeper designation. A combined occurrence can supply acquisition evidence for several trackers. Each private tracker needs its own operational keeper hbid, even when the only source combines trackers. Prefer a verified single-tracker occurrence. Otherwise plan separate managed copies with only the respective tracker’s announces, credentials and tiers. Preserve the exact encoded info bytes and verify the resulting ih. Protect the original until every independent keeper is verified. Never rewrite a source in place. Require the same ih and evidence for that tracker. A migrated keeper lacking tracker evidence stays PENDING with no tracker or credentials until reconciled. Never invent a tracker.
- Store plaintext credential_value in tracker_credentials. HBClient::Credentials is the exclusive application interface for storing, replacing and retrieving credentials. Keep credential values out of generic SQL projections and verification datasets. Preserve unresolved legacy references without ever treating them as passkeys. A NULL relationship credential inherits the logical tracker default. Only a same-tracker override is valid. Preserve conflicting acquisition evidence securely and report tracker_credential_conflict without secret values. Never automatically replace a default or treat inheritance as permission to contact an endpoint.
- UNREGISTERED applies only to the ih and tracker pair. Unknown, quarantined and retired endpoints cannot authorize participation. Never log credentials or raw authenticated URLs.

## Privacy and diagnostic exports

- Treat the live SQLite database, backups and .torrent keepers as sensitive plaintext. Use 0600 for database and backup files and 0700 for dedicated private directories. Do not change permissions on a shared installation or project root. Mask credentials in the GUI by default.
- Bind secrets as SQL parameters. Exclude values, raw URLs, requests, bind parameters and database rows from logs, exceptions, diagnostic context, DEV reports and stderr. Use fixed messages and safe identifiers. Test with synthetic secrets, including failed writes and rotated logs.
- Never require production databases, backups, credentials or original torrent files for routine bug reports. Build diagnostic exports from an allowlist of safe fields. Use synthetic reproductions for database problems.

### Logical tracker identification

- Prefer an existing confirmed endpoint assignment, then an explicitly recognized exact announce hostname. Keep unknown aliases pending. Treat historical endpoints as inactive until confirmed. Never infer ownership from a shared ih, passkey, hostname fragment or comment.
- Comment and metadata links can support review. Treat info.source as historical evidence only. Report contradictory recognized source labels to DEV with the field name, preserve the original info bytes and continue acquisition.
- Retain one relationship per ih and logical tracker independently of keeper selection. Assign an initial default only from a single unambiguous credential for that owner. Keep conflicting candidates available for review without choosing by frequency or discovery order. Existing defaults and explicit overrides take precedence. Acquisition never authorizes communication.

- Recognize BeLoad at tracker.beload.org. Reserve HBServer for the credential-free HTTP loopback endpoint 127.0.0.1:34000/announce and mark it development-only. Keep development and production ownership separate.
