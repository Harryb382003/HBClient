# HBClient TODO

## Payload reconciliation

- [ ] Answer “Have payload?” for each known `ih` using current observations. Keep participation history and current locations only. Distinguish present, partial, absent and unknown. Track integrity separately. An expected zero-byte file is valid. A zero-byte placeholder for a nonempty file needs repair.
- [ ] Check equivalent hybrid identifiers and current client state first. Leave loaded torrents alone, including paused and stopped entries. Defer offline or unreadable locations.
- [ ] Route a matching payload with no known prior client participation to recovery. Filesystem discovery alone does not establish prior participation. Missing or incomplete history never proves removal.
- [ ] Show the housekeeping prompt only for a present or partial payload whose torrent was previously removed and remains unloaded. Show the name, current path, match evidence and removal history. Recheck these conditions before acting.
  - **ADD to client** — Use the keeper and existing payload location. Recheck the data before starting or repairing. Offer to locate missing metadata.
  - **DELETE payload from disk** — Preview the exact files and require explicit confirmation. Recheck paths and ownership. Exclude shared, ambiguous and unrelated files. Preserve the keeper and participation history.
  - **do NOTHING** — Leave the payload on disk and the torrent unloaded. Record the ignored decision, its time and the current match for housekeeping. Continue normal reconciliation and accounting. Suppress repeat prompts for the unchanged match and reconsider when relevant circumstances change.
- [ ] Test all three choices, continued accounting after dismissal, repeat scans of an ignored match, unseen torrents, incomplete history, removed then re-added torrents, a paused torrent, shared directories, recovery placeholders and a volume disconnecting before action.

## Keeper editing

- [ ] Allow only explicitly supported metadata edits, beginning with the outer comment. Preserve the exact encoded info dictionary, all piece hashes, v2 piece layers and unrelated fields. Never expose an unrestricted editor or regenerate hash data during a keeper edit.
- [ ] Validate the staged file and compare all applicable infohashes and protected bytes against the original before atomic replacement. Reject unsafe or ambiguous changes and leave the original intact. Include tests for hybrid torrents and attempts to change identity-bearing fields.

## qBittorrent mapped_files

- [ ] Before designing payload migration, compare nonempty `mapped_files` in `.fastresume` with the original manifest, current disk paths and API file listing. Establish how file indexes, empty entries, renamed folders and individual file renames are represented. Keep this investigation read-only.
- [ ] Distinguish payload mappings from the client display name (`qBt-name`). The initial survey found 63 of 2,943 resume files with nonempty mappings, including 18 with a display name override. Include examples with and without that override.
- [ ] Decide how HBClient should preserve valid mappings during import and flag unresolved paths during recovery without modifying the original `info` dictionary.

## GUI — cleanup mode

- [ ] Offer a cleanup dialog with independently selectable, initially unchecked actions. Preview the selected work and leave other operations untouched. Normal keeper selection retains all occurrences.
  - [ ] Deduplicate torrents
  - [ ] Consolidate metadata
- [ ] Extend the checklist as cleanup capabilities become available. Keep headless operation equally explicit.
- [ ] Apply confirmed domain rules to metadata with the scope, rejection and authority rules in AGENTS.md. Validate the final hostname after prefix substitution and before any use. Keep credential-bearing changes subject to separate approval.

## GUI — tracker and metadata context menus

- [ ] Flag unexpected tracker responses as errant and show the reason. Offer right-click actions such as retry, inspect diagnostics, edit or switch endpoint, disable and preview affected torrents. Finalize the menu during GUI work. Conceal credentials.
- [ ] Offer right-click actions on comment, cover and embedded metadata links to copy, edit, correct the hostname or view alternatives. Allow opening eligible links on explicit request. Preview affected fields and counts before extending a correction to other torrents, a tracker or the whole library. Keep original values available for undo.
- [ ] After a confirmed tracker domain migration, automatically apply the same domain substitution to matching metadata hosts within the affected torrent and tracker relationship. Preserve subdomain labels and the rest of the URL. Show the resulting edits together. Leave unrelated hosts and other tracker relationships untouched. Defer credential-bearing or ambiguous links for review. Metadata edits never redirect tracker traffic.

## GUI — searchable Metadata tab

- [ ] Make HTTP and HTTPS links in comments and `metadata.cover url` clickable. Open only on explicit user action.

- [ ] Add a Metadata tab alongside the torrent details. Display available publisher title, description, tags, cover reference, media properties and original source. Distinguish publisher title, native name and client display name. Handle missing fields gracefully.
- [ ] Search across the local collection by title, description, tags, source and media properties. Show which fields matched and open the selected torrent. Include a test where a poorly named torrent is found using only its tags or description.
- [ ] Render BBCode safely in the Metadata tab, including linked images, collapsible spoilers and details, bold text and sizing. Keep plain text searchable and preserve the raw description. Require explicit opt-in for remote images. Test offline use and verify that opening the tab makes no unsolicited requests.
  - Why this matters — One real description contained 83 spoiler sections, 180 linked images and two additional image references. Raw markup obscures the content, and automatic image loading could disclose browsing activity to external hosts.

## Deferred filesystem and participation work

- [ ] Schedule a configurable `integrity_interval` sanity check for known keepers and payloads. Inspect each physical file once per pass where possible. Treat cached observations as hints, defer inaccessible volumes and request piece verification when warranted.
- [ ] Keep inverted recovery torrent-centric. Use manifest indexes to screen filesystem observations, allowing for renames, merged directories and zero-byte placeholders. Discard unrelated observations without building a permanent filesystem catalog.
- [ ] Protect individual files through a pointer stack. List referring ih and hbid values, including multiple occurrences of the same ih. Derive protection from current references and recheck before destructive operations. A historical association alone cannot lock a file indefinitely.
- [ ] Preserve participation and deliberate removal history independently of disk observations. Distinguish an unseen torrent, an intentional removal and an expected client entry lost during recovery. Never infer user intent from a missing file.

## Database injection

- [ ] Before implementing the torrent database writer, review QBTL commit `5a9a88b` and the last pre-rewrite version of `lib/QBTL/DB.pm` at `011ea3e^`. Compare `replace_torrent_payload_files()`, `replace_torrent_info_fields()` and `replace_torrent_trackers()` with their callers in `Process/Metadata.pm`. Identify reusable validation, ordering and replacement behavior. Keep the first injector scoped to HBClient's three foundational tables and defer tracker and supplemental metadata storage.

## Standalone installation and directory exclusions

- [ ] During installation, copy the repository template to `~/.hbclientrc` only if absent. Preserve existing user settings.

- [x] Coordinate local discovery through `Source::Core`. Consolidate configured paths, retain their provenance and supply the effective list to `Source::Local`.
- [ ] Default to standalone operation. During installation, discover existing BitTorrent clients and profiles, read only their directory settings and let the user review, add or correct internal storage, resume, export and watch directories. Allow later rediscovery and retain offline paths.
- [x] Parse both list sections in `.hbclientrc`.

  ```ini
  [exclude]
  ~/foo/bar/

  [installed clients]
  qbittorrent
  ```

- [x] Expand leading `~/` for user-quarantined paths.
- [ ] Resolve each installed client name through its Source module. Have `HBClient::Source::qBittorrent` read managed directory locations from qBittorrent settings for each profile. Keep those paths separate from user quarantine.
- [ ] Extend `Source::Core` to supply both sets to ordinary acquisition and housekeeping. Prune before traversal or file inspection, including direct, indexed and aliased inputs. During explicit migration, relax only the selected client's exclusions. Test overlapping exclusions and confirm quarantine still wins.
- [ ] Test missing clients, multiple profiles, offline volumes, symlink aliases, similarly named siblings and unrelated copies of the same ih outside excluded directories. Never infer client ownership solely from an ih.

- [ ] Offer include, readonly, exclude and decide later for unknown volumes in the installer and interactive client. Show previously registered offline volumes and connected unmounted volumes. Preserve user comments when saving UUID preferences.
- [ ] On ADD from borrowed or readonly media, default to a managed .torrent copy, with an optional interactive prompt. Reuse an existing verified keeper when equivalent. Check destination permission and capacity, verify the copy before assigning keeper status and leave the original intact. Report a failed copy without promising future availability. Test removing the source drive after ADD.

## Runtime and user decisions

- [ ] Implement startup modes `auto`, `interactive`, `headless` and `daemon` under `[runtime]`. Default to auto. Track interface attachment and disconnection independently of mode.
- [ ] Implement a shared runtime query API and persistent pending-decision queue. Coalesce repeated questions about the same subject. Present outstanding decisions when an interface connects and distinguish Decide Later from an explicit refusal.
- [ ] Exercise unknown volumes, UUID conflicts, optional managed copies and payloads belonging to previously removed torrents. Test restart, frontend disconnect, duplicate prompts, stale answers and uninterrupted unrelated work.

## Client popularity census

- [ ] Tally top-level `created by` across the inventory by distinct `ih`, ignoring duplicate copies. Preserve raw values and group families and versions for reports only. Show missing, unrecognized and conflicting values separately so multiple variants do not inflate totals. Compare creator prevalence with installation-time client discovery when prioritizing migration support. A torrent creator may use another client for downloading or seeding.

## Metadata consolidation

- [ ] Pass unresolved competing values to generic diagnostics with the exact field name and enclosing dictionary path, ih and occurrence references. Verify that the field survives logging and is distinguished in the tally. Keep credentials out of diagnostics.

### Domain migration

**Goal** — When constructing a consolidated keeper, apply confirmed hostname replacements to editable metadata, including comment and cover URLs. Preserve the original URLs for recovery and the exact encoded `info` bytes. Keep candidate mappings out of keepers. Require separate authorization before redirecting credential-bearing tracker URLs.

- [ ] Run an offline hostname census across the entire accessible inventory. Compare URLs within each `ih` and metadata field. Rank hostname pairs sharing identical paths by distinct supporting `ih` values.
- [ ] Compare evidence across comments, covers, descriptions and tracker announcements. Flag cases that may also require path changes. Establish migration direction separately. Contact no hosts and omit credentials from reports.

### Resource migration

- [ ] Identify possible rehosting by comparing URLs at corresponding BBCode positions across representations of the same `ih`. Record the field and link role. Allow path and query changes and many-to-one relationships. A hostname substitution alone cannot recover these resources.
- [ ] Preserve both originals until equivalence or preference is confirmed. Matching positions provide evidence only. Keep analysis offline, avoid logging private URL components and never apply an image mapping to a tracker announcement.

### Embedded taglists

- [ ] Add a dedicated, resumable Tag Cleanup mode for the entire library. Show the original tag and distinct torrent count, selectable similar library tags with counts, and an editable replacement side by side. Let the user keep, skip, or review later. Save progress, filters and pending decisions across sessions. Preview the affected torrents and offer explicit global scope where applicable. Never merge solely on similarity.
- [ ] Write a detailed tag user guide with worked examples of acquisition, search, name matching, assigning and removing, global and per-torrent suppression, deleting, renaming, merging, redirects, exportability and resuming cleanup. Explain what survives reacquisition and which operations can change a keeper. Preserve original bencoded types for untouched entries during future consolidation.

- [ ] Match torrent names against a curated, user-editable subset of the tag library. Let users choose which tags participate and how to match word boundaries and separators. Suggest matches for review, respect global and per-torrent suppression, and leave unrelated tags out of the search.

- [ ] Remove a tag from a torrent silently. Only when that removal reduces active usage from one distinct ih to zero, ask whether to keep the unused tag in the library (default), suppress it globally or delete it from the library. Dismissing the prompt keeps the tag and the individual removal. Never prompt for an already unused tag. Recheck usage before a global action. Explain that suppression is reversible and confirm deletion separately because it forgets aliases and suppression decisions and permits reacquisition. Keep the library entry in unattended mode.

- [ ] Add an optional new-tag review through the shared runtime decision API. Ask once per unseen spelling across the scan, with options to accept, suppress, redirect to an existing tag or decide later. Keep deferred choices pending across restarts, including headless runs. Never prompt inside acquisition or a database transaction.
- [ ] Plan C3b per ih and logical tracker using original embedded evidence. Preserve base ordering and append exact new tags deterministically. Respect suppressions, redirects and exportability. Keep personal tags private by default. Only explicit cleanup with consolidation enabled may rewrite a keeper.

### Trackerless occurrences

- [ ] Flag each successfully inspected `hbid` with no usable announce endpoint. Distinguish missing, empty and malformed `announce` and `announce-list` fields from incomplete acquisition or a failed parse. Record evidence without credentials.
- [ ] Compare other representations of the same `ih`, the private flag, bootstrap nodes and acquisition source. Distinguish likely intentional trackerless operation from lost tracker data where evidence permits. Leave the cause unresolved otherwise. Preserve the occurrence for review and reassess when new evidence arrives. Never infer authorization to copy a tracker or passkey from another occurrence.

### Quarantine and shared lost-domain protection

- [ ] Immediately suspend trackerless participation, independent of diagnosis. Preserve the torrent, payload locks and recovery eligibility. Test that matching another copy triggers review without automatically enabling participation or importing credentials.
- [ ] Prioritize credential protection. Seed the shared lost-domain registry with user-confirmed `empornium.is` and its subdomains. Check parsed hostnames before announces, scrapes, navigation, image fetching and each redirect. Test case differences, trailing dots, deceptive suffixes and unrelated hosts. Never log passkeys.
- [ ] Use the same registry in the Metadata tab. Show blocked originals as inactive text with a warning. Offer a separately confirmed corrected link on user action. Require independent authorization for credential-bearing replacements. Verify that a lost comment URL leaves a healthy tracker relationship active.

## Diagnostic export

- [ ] Build an opt-in diagnostic export with a preview. Include application revision, OS, Perl and dependency versions, schema version, integrity results, aggregate counts, selected safe configuration settings and relevant sanitized error codes. Construct the export from explicitly permitted fields. Exclude raw logs, credentials, tracker URLs, torrent names, user paths, host and volume identifiers, databases, backups and original torrents. Test with planted secrets and identifying strings, including nested diagnostics. Offer synthetic reproductions for database issues.

## Tracker communication and recovery

- [ ] Add WSS tracker communication for WebTorrent peer discovery. Preserve unsupported endpoints during acquisition and continue using eligible HTTP, HTTPS and UDP alternatives. A WSS entry alone should not block the other endpoints.
- [ ] Investigate DHT recovery for public trackerless torrents, including an empty routing table and missing bootstrap nodes. Keep private and unknown-privacy torrents out of DHT. Require explicit recovery authorization before network participation and preserve quarantine until resolved. Test with a synthetic public torrent lacking both announce fields and nodes.

## Paired recovery fixtures

- [ ] Preserve the two local same-title cases untouched. Reproduce them synthetically in tests. The public trackerless identity has nine copies in four variants, 34 expected files and no located payload. Keep it quarantined and eligible for offline recovery. Never borrow a tracker on a title match.
- [ ] The other identity has two torrent copies, three matching files and 1,601 verified pieces. Treat it as a recovery ADD candidate, check participation history and reverify before any action. No live ADD, file changes or tracker requests during testing.

## Network changes

- [ ] Disable client downloads while connected through a mobile hotspot. Check at startup and on network changes. Pause active downloads, block new starts and preserve user-paused state when leaving the hotspot.

## Announce endpoint repair

- [ ] Add specific handlers for missing_tracker_port, malformed_announce_path and announce_path_contamination. Keep original bytes and tier positions intact. Compare confirmed alternatives before proposing a port, spelling, case or suffix change. Never invent a UDP port or silently strip invisible characters such as U+200B.
- [ ] Show a credential-free preview before applying a repair. Recheck domain ownership and quarantine, preserve the exact info dictionary, and verify the result offline. Defer ambiguous credentials and leave unrelated endpoints usable. Test with synthetic copies of the observed structures.

## Tracker inactivity

- [ ] When a tracker appears to have been unreachable for an extended period, ask once per logical tracker whether the user wants to do anything about it. Leave the actions and timing open for later discussion. Distinguish a persistent outage from local connectivity loss, an individual endpoint failure or a single unregistered torrent. Preserve torrents, metadata and payload links for possible reacquisition elsewhere. No automatic removal.
