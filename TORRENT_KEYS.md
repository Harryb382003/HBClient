# Torrent metainfo and proposed HBClient storage

Design review only. Scope covers .torrent metainfo in [BEP 3](https://www.bittorrent.org/beps/bep_0003.html) and [BEP 52](https://www.bittorrent.org/beps/bep_0052.html), selected extensions from the [BEP index](https://www.bittorrent.org/beps/bep_0000.html), and every key pattern recorded in the inspected QBTL inventory. Tracker messages, peer messages, magnet parameters and client resume data have separate vocabularies.

Paths below describe context. Dots, brackets and wildcard segments are documentation notation. Preserve original keys and path components even when they resemble this notation. An ih can be known before any metainfo is available. Requiredness applies when validating a complete representation.

## CORE

| Metainfo path | Applicability | Proposed home |
|---|---|---|
| `info` | Both formats, required dictionary | Exact original encoded bytes in keeper. Project selected fields into SQL. |
| `announce` | Tracker URL in base formats, see trackerless exception below | `torrent_trackers.announce`, preserve its distinction from the tier list |
| `info.name` | Both, advisory name | `torrents.name`, independent of the local filename or user label |
| `info.piece length` | Both, positive bytes. V2 requires a power of two of at least 16 KiB | `torrents.piece_length` |
| `info.pieces` | Standard v1, ordered 20-byte hashes | Keeper, expose through the piece reader. No permanent SQL copy proposed. |
| `info.length` | V1 single-file only | `torrents.length`, including zero. Never put the multi-file sum here. |
| `info.files` | V1 multi-file only, ordered list | One `torrent_files` row per entry, preserve order via HBC `file_index` |
| `info.files[].length` | Every v1 file entry | `torrent_files.length` |
| `info.files[].path` | Every v1 file entry, nonempty component list | `torrent_files.path`, retain ordered components separately from filesystem rendering |
| `info.meta version` | V2 and hybrid, value 2 | `torrents.meta_version`. Absent in ordinary v1, never synthesize 1. |
| `info.file tree` | V2 and hybrid, nested dictionaries | Map dynamic path components to `torrent_files.path`. They are data, not schema keys. |
| `info.file tree.<components>.""` | Empty key at a file node holds its properties | Structural marker, no column |
| `…."".length` | V2 file length | `torrent_files.length`, allow zero |
| `…."".pieces root` | V2 nonempty file, 32-byte root | `torrent_files.pieces_root`, absent for empty files |
| `piece layers` | Required outer v2 dictionary, entries for files larger than one piece | Preserve in keeper and verify against roots. Binary dictionary keys are data. |

For standard v1 require exactly one of `length` and `files`. For hybrid metainfo validate both descriptions, file order and piece alignment including padding. Keep both full ih values linked after validation. One possible design is a relation between the two ih rows. The occurrence linkage for a shared physical keeper still needs a decision. Avoid double counting files, payload bytes or physical copies. V2-only files have no v1 `info.length` even when there is just one file.

Protect the original info bytes, all hashes, piece layers and unrecognized fields. Classification does not grant editing permission. Keep an explicit outer-field allowlist. Verify the staged keeper against the original before replacement.

## EXTENSION

Recognition records the specification, not a promise to implement every proposal. Preserve unsupported structures in the keeper.

| Source | Key and context | Proposed handling |
|---|---|---|
| [BEP 5](https://www.bittorrent.org/beps/bep_0005.html) | Outer `nodes` | Trackerless alternative to announce. Keep bootstrap hosts and ports separate from trackers. |
| [BEP 12](https://www.bittorrent.org/beps/bep_0012.html) | Outer `announce-list` | `torrent_trackers` rows with tier and position. Preserve ordering and the original `announce` separately. |
| [BEP 17](https://www.bittorrent.org/beps/bep_0017.html), [BEP 19](https://www.bittorrent.org/beps/bep_0019.html) | Outer `httpseeds`, `url-list` | Web seeds with distinct protocols, preserve list or scalar form. |
| [BEP 27](https://www.bittorrent.org/beps/bep_0027.html) | `info.private` | Nullable `torrents.private`. Respect private peer discovery and tracker restrictions. |
| [BEP 30](https://www.bittorrent.org/beps/bep_0030.html) | `info.root hash` | Legacy Merkle alternative to `pieces`, distinct from v2 `pieces root`. |
| [BEP 35](https://www.bittorrent.org/beps/bep_0035.html) | Outer `signatures`, per-signer `certificate`, `info`, `signature` | Preserve signed structures and signer context. |
| [BEP 38](https://www.bittorrent.org/beps/bep_0038.html) | `similar`, `collections`, inside or outside info | Preserve both contexts. Treat as matching hints only. |
| [BEP 39](https://www.bittorrent.org/beps/bep_0039.html) | `update-url` in info or signer info | Retain as metadata. No automatic network action. |
| [BEP 47](https://www.bittorrent.org/beps/bep_0047.html) | File attributes `attr`, `sha1`, `symlink path` | `torrent_files.attr`, `sha1`, `symlink_path`. Preserve padding, distinguish link targets and treat SHA-1 hints separately from piece verification. |
| [BEP 49](https://www.bittorrent.org/beps/bep_0049.html) | `info.bep49` including `bep46 source`, `archive next`, `archive`, `prev` | Preserve feed metadata separately from ordinary file properties. |

## HBC

- `torrents.ih` is the authoritative lookup key. Acquire or calculate it, retain exact validated lowercase hex, and reject invalid input before SQL. `total_length`, `piece_count` and `file_count` are computed summaries. Define padding and hybrid counting rules before persisting them.
- `torrent_occurrences.hbid` identifies an occurrence. Index its nonunique `ih` foreign key. Preserve at least one occurrence per known ih. Allow incomplete discoveries, and avoid permanent rows for every redundant copy.
- Source, discovery times, keeper selection, file MD5, volume and location are HBC observations. Keep physical file size distinct from declared payload length. Client participation and present payload evidence are separate concerns.
- Track unidentified keys by exact key, dictionary context and distinct ih. Record an occurrence reference when provenance matters. Avoid storing a second permanent metainfo blob.

## QBTL comparison

Read-only snapshot of the installed qbtl.db, using the QBTL source at 230586d as parser reference. No rescan. LOC_hash_values has 661,756 rows, 11,453 distinct ih and 41,299 distinct key strings. Exactly 41,280 strings represent two families of numbered file fields, each with 20,640 positions. Collapsing those positions gives **21 patterns**. Counts below are distinct ih per pattern and overlap.

| Stored pattern | ih | Classification and disposition |
|---|---:|---|
| `info.name` | 11,453 | CORE → torrents.name |
| `info.length` | 6,634 | CORE → torrents.length |
| `info.files.count` | 4,821 | HBC equivalent file_count. QBTL generated this label. |
| `info.files.[index].path` | 4,821 | CORE → torrent_files.path, 315,392 observations |
| `info.files.[index].length` | 4,821 | CORE → torrent_files.length, 315,392 observations |
| `metadata` | 4,626 | OBSERVED dictionary. Inspect child keys before assigning semantics. |
| `announce-list` | 2,512 | EXTENSION → torrent_trackers |
| `encoding` | 779 | OBSERVED legacy label. Preserve, no automatic transcoding. |
| `comment.utf-8` | 80 | OBSERVED literal outer key. Keep distinct from comment. |
| `width` | 9 | OBSERVED |
| `height` | 9 | OBSERVED |
| `encoded rate` | 9 | OBSERVED |
| `duration` | 9 | OBSERVED |
| `publisher-url` | 4 | OBSERVED |
| `publisher` | 3 | OBSERVED |
| `publisher-url.utf-8` | 1 | OBSERVED |
| `website` | 1 | OBSERVED |
| `magnet-info` | 1 | OBSERVED dictionary |
| `qbtl-test-obvious-rename-field` | 1 | OBSERVED test marker, exclude from promotion |
| `qbtl-test-obvious-promote-me` | 1 | OBSERVED test marker, exclude from promotion |
| `qbtl-test-obvious-new-key` | 1 | OBSERVED test marker, exclude from promotion |

### Limits and follow-up

- QBTL's Local/Parser.pm skips five handled outer keys in its observation path. LOC_torrents_info_index has non-NULL values for `announce` on 11,452 ih, `comment` on 10,893, `created_by` on 10,339 and `creation_date` on 11,433. Treat the latter three as conventional outer metadata, OBSERVED under this mapping. Keep with the keeper, optionally project per occurrence. The fifth key, `info`, supplies the identity-bearing dictionary.
- Only selected info children reach LOC_hash_values. Missing counts for piece length, pieces, private or v2 fields do not demonstrate absence. All stored ih in this comparison have 40 characters. A v1 observation alone cannot rule out a hybrid.
- Lists and dictionaries become size labels. The 4,626 ih with `metadata` have 4,628 observations containing only a three- or four-entry marker. The tracker URLs and tiers cannot be recovered from `announce-list` observations. Read representative keepers before designing new columns. Do not log credentials or raw tracker URLs.
- QBTL flattens path components and guesses scalar types from text. Four ih have names labeled integer. Use the original bencoded types and raw components when importing.
- Two ih have observations for both `info.length` and `info.files.count`. Both are indexed as multi-file. The observation table lacks a per-source link, so validate the original files before diagnosing a format violation. Retain the evidence and report conflicts through the error handler.
- Use a separate discovery path for unknown keys, including dictionary context. Do not promote literal dotted fields, array indexes, dynamic filenames or test labels to SQL columns.
