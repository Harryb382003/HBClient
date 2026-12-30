# HBClient conventions

- Use Perlbrew Perl exclusively, including for tests and tools. Never use system Perl. Use Perl 5.40 signatures and common::sense.
- Before saving Perl changes, run the user's Perlbrew perltidy with ~/.perltidyrc on every changed Perl file, including tests. Review the result and run tests after formatting.
- Optimize for following an operation from beginning to end. Normally keep single-caller logic inline. Extract substantial repeated logic shared by multiple callers. Leave a few straightforward lines inline. Apply the same restraint to module boundaries.
- Use descriptive variable and method names. Familiar names such as $ih, $hbid, $db, $dbh, $sth, $md5, $uuid and obvious loop counters are fine.
- Prefer “unless ( $database_exists ) { ... }” for simple negative conditions. Use explicit blocks. When a block has multiple failure paths, put each condition first in an explicit if or unless block, with die inside. Reserve trailing conditionals for isolated simple guards where they improve readability. Avoid clever expressions, nested ternaries and long call chains.
- Separate stages of longer routines with descriptive section comments. Explain intent, especially deferred work, recovery decisions and seemingly incomplete data.
- Use ih for the content-derived torrent identity, independent of HBClient. HBClient may calculate it or obtain it from another source.
- Reserve hbid exclusively for the persistent internal torrent ID assigned by HBClient. Independent installations may assign different hbid values to the same ih. Use descriptive identifiers for other entities.
- Never normalize, repair or change case of an ih. Validate exact lowercase ASCII hexadecimal length by version (40 for v1, 64 for v2). Only explicit user-entered v1 tokens may have surrounding ASCII whitespace stripped. Reject invalid records individually with diagnostic context.
- Rank metadata key usage by distinct torrent identities. Track physical copies separately.
- HBClient is standalone. QBTL and qBittorrent are references and import sources. Keep SQL and schema migrations in HBClient::DB::Core. Keep filesystem payload operations, network calls, business decisions and UI outside it.
- Missing or unreadable data never establishes absence. Use disposable profiles for tests. Never initialize over a missing established database. Keep user data outside Git.

## Deployment and ownership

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
