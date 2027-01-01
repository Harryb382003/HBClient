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

## GUI — searchable Metadata tab

- [ ] Add a Metadata tab alongside the torrent details. Display available publisher title, description, tags, cover reference, media properties and original source. Distinguish publisher title, native name and client display name. Handle missing fields gracefully.
- [ ] Search across the local collection by title, description, tags, source and media properties. Show which fields matched and open the selected torrent. Include a test where a poorly named torrent is found using only its tags or description.
- [ ] Render supported BBCode safely and keep plain text searchable. Keep browsing and search local by default. Fetch remote artwork or embedded images only with explicit opt-in. Test offline use and verify that opening the tab makes no unsolicited requests.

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
