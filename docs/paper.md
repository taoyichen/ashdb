# ashdb: an embedded KV store whose commit is a link of an fsynced manifest

Yichen Tao

## Abstract

ashdb is a single-directory ordered key–value library. A commit writes an immutable sorted segment, fsyncs that file and its directory, writes a manifest to a temporary file, fsyncs the temporary file, and publishes it with `link(2)` onto `db.vN`. Readers open the highest-numbered manifest whose own CRC and referenced segments validate. There is no write-ahead log and no replay. `Database::commit` retries conflicts; `Database::commit_at` returns `Conflict` unless the newest valid version is still the version the caller read. On a Linux x86_64 VM with Rust 1.83.0 we ran `cargo test` (120 passed) and a 5,000-record release benchmark (50 commits, about 0.9 ms/commit, peak VmHWM 3052 KiB). A separate test sends `SIGKILL` to a live writer twelve times; after each kill the directory still opens and the visible record count does not fall. Those runs do not include a power cut or a check of every key.

## 1. Crash model

The failure the code is built for is a process that stops at an arbitrary point, including `SIGKILL`, after some `write` and `fsync` calls have returned and others have not. Recovery is a new process calling `Database::open` on the same directory.

What must be true of the filesystem, and what the code does not establish:

- `link` of a new name in one directory is atomic: concurrent readers see the old directory entry or the new one, not a partial manifest. `fsops::hard_link` is `std::fs::hard_link`. This is the usual local-POSIX assumption. It is not claimed for NFS.
- `File::sync_all` on a file pushes that file’s data and metadata. `fsync_directory` opens the directory and `sync_all`s it, and if that returns an error the commit returns `Error::Io` (`directory.rs`). The comment there states the intent: acknowledging a commit whose directory entry might not survive power loss would void the guarantee. The implementation still `link`s first and fsyncs the directory second. A crash in that window can drop the new name on a filesystem that does not persist a link until the directory is fsynced. If the directory fsync fails after the link, other processes can already see `db.vN` while this caller sees an I/O error.
- `SIGKILL` of the writer is what `tests/kill.rs` does. Power loss, torn sectors, and disks that complete `fsync` before the media is stable are not injected.
- Bit flips are not part of the crash model as silent repair. A flipped bit inside a segment block fails the block CRC on read (`Error::Corrupt`). CRC-32 does not catch every pattern; DESIGN §3b exhibits equal CRCs for some messages that differ by trailing zeros and for a 33-bit burst. Truncation is rejected by length fields and footer geometry, which `tests/crash.rs` sweeps. Checksums are not a MAC.
- Bytes that are never read under a checksum (a lie from the block device that preserves CRCs, a replaced file of equal length and equal CRC) are outside what the tests show.

The library does not replay a log and does not rewrite a torn manifest into a valid one. `open` skips a `db.v*` that fails validation and uses an older valid one. The one rename-back path is `heal_from_trash`: garbage collection quarantines unreferenced files under `trash/`, and if a later open finds a manifest that still names a file sitting in `trash/`, it renames that file back. That heals a quarantine race. It does not reconstruct a half-written segment.

Out of scope of the crate evaluated here: replication, RPC, and the drafts under `distributed/`.

## 2. Storage and concurrency

### 2.1 Files

```text
db.v000000000041          manifest (immutable once linked)
segment/<pid>.<epoch>.<seq>.segment
vlog/                     large values (DESIGN §10)
tmp/                      unpublished manifests
trash/                    GC quarantine
```

A manifest lists runs newest-first: relative path, file length, record count, optional key bounds, and vlog live-byte tallies, with a payload CRC (`src/manifest.rs`, DESIGN §3a). A segment is a header, ~64 KiB blocks of strictly increasing keys, an index (offset, length, CRC, first key), and a 24-byte tail. `SnapshotWriter::finish` writes the index and tail, then `sync_all`s the segment file. The file is still invisible until a manifest names it.

The current version is not a pointer file. `scan_directory` lists `db.v*` names. `max_version_seen` is the largest name. The readable version is the largest name that opens: manifest CRC, every segment present, length match, footer check. A torn higher name still occupies its number so the next commit uses `max_version_seen + 1` (`tests/crash.rs`, `torn_higher_version_is_skipped_and_not_reused`).

### 2.2 Publish path

`attempt_inner` is the protocol. For a normal commit:

1. Encode the batch as an L0 segment unless the batch is empty. `commit` of an empty batch does not add a segment; `compact` merges all runs into one, dropping tombstones.
2. If `runs > max_runs` (default 8), repeatedly merge one adjacent pair until the count fits or a merge sees `Corrupt`. `select_merge_pair` walks from the newest pair and takes the first whose larger length is at most `merge_size_ratio` (default 3) times the smaller. If no pair qualifies, it merges the adjacent pair with the smallest sum. The comment on that function records why it is not “cheapest pair”: that policy rewrote the neighbor of every tiny L0 and was simulated to O(database) write amplification. A `Corrupt` block stops merging and the commit publishes with more than `max_runs` runs so writes continue; reads of the damaged range still fail. A missing input segment returns `Conflict` so the caller retries against a fresh listing.
3. Fsync `vlog/` when the manifest’s runs reference a vlog. Fsync `segment/` when this attempt created a segment. Both precede the manifest write.
4. `publish_liveness_protocol` re-checks that files the final manifest will name are still present, so a slow merge cannot publish names a concurrent GC already removed.
5. Write `tmp/<unique>.tmp` with `O_EXCL` and `sync_all`.
6. If any valid version numbered `>= target` exists, return `Conflict` without linking.
7. `hard_link` the tmp onto `db.v{target}`. `AlreadyExists` is `Conflict`. `NotFound` on the tmp (GC removed it) is `Conflict`.
8. Fsync the database directory.
9. If a higher valid version exists, and one of those manifests names a segment this attempt created, return `Ok(target)` — a faster writer stacked on this commit. Otherwise unlink only the new manifest and return `Conflict`. Unlinking the manifest and not the segments is deliberate: a descendant may already reference the segments.
10. `Snapshot::open_version` on the new file. Failure with `Corrupt` or `NotFound` returns `Conflict` and leaves the bad manifest in place. Deleting it would let `max_version_seen` decrease.

`commit` repeats this on `Conflict` until `max_commit_retries` (default 1000). `commit_at` compares the newest valid version to `expected_base` and, on a match, runs `attempt` once. It does not loop. The library comment calls snapshot-read plus `commit_at` a serializable transaction. The concrete predicate is the database version: any successful publish moves that version, so a batch predicated on a stale snapshot cannot link as if it had read the new state. There is no transaction object, no separate read set, and no retry inside `commit_at`. A caller that needs another try reads again and calls `commit_at` again. Blind `commit` is an upsert onto whatever the newest valid version is at each attempt, which is the wrong API for a read-modify-write.

Deletes are tombstones in the new segment. They disappear when a merge includes the oldest run (`includes_oldest` in the merge call).

### 2.3 Reads

`snapshot` opens that newest valid group and caches the `Arc<Snapshot>` under `(version, inode, file_len)`. The inode is part of the key because a version number can be retracted and reused. Iteration merges runs in newest-first order. `tests/concurrency.rs` checks writers, not a linearizability proof: 8 threads × 20 commits leave version 160 and every key; 6 processes each `put` a distinct key and the snapshot contains those six values at version 6; two `Database` values in one process × 30 commits leave version 60 (unique tmp names, so one pid cannot truncate the other’s file).

### 2.4 Garbage collection

`garbage_collect` is a function call. Pass 2a deletes an invalid version only when its number is strictly below the newest valid version and the grace has elapsed. An invalid file at or above that version is kept so version numbers cannot go backwards (`gc_never_regresses_max_seen`). Pass 2b drops valid versions beyond `keep_versions` (default 2) after the same grace. If any invalid version file is still present, the function sets `segment_pass_skipped` and does not delete segments (`gc_segment_pass_fails_closed_on_unresolved_invalid_manifest`). Otherwise unreferenced segments and vlogs are renamed into `trash/` and removed only by a later `purge_trash` after another grace. `tests/crash.rs` also keeps a snapshot readable after its manifest is unlinked, which is the POSIX behavior of an open file descriptor, not a portable Windows guarantee. The crate refuses to compile off Unix 64-bit.

## 3. What the tests actually lock

| Claim | Evidence in tree |
| --- | --- |
| Torn manifest is not current | `truncation_at_every_point_never_yields_wrong_data` |
| Torn segment drops the whole version, not the database | `segment_truncation_invalidates_whole_version` |
| One flipped data bit does not return a wrong value | `block_bitflip_is_detected_not_silent` returns `Corrupt` |
| Process kill does not make a later open fail or shrink the visible count | `sigkill_live_writer_never_corrupts`: delays `3 + (round * 9) % 45` ms, 12 rounds, then key `post-carnage` |
| Random batches match a map | `random_ops_match_model`: 10 × 300 ops, seed 42 |
| GC will not harvest segments while a bad manifest remains | `gc_segment_pass_fails_closed_on_unresolved_invalid_manifest` |

`tests/kill.rs` does not record which commits the child had already returned, and it does not compare keys to a model. Monotonic counts rule out a recovery that deletes visible records. They do not rule out a lost commit that never became visible, which is the intended outcome of a kill before `link`.

Rocq, TLA+, Alloy, and Promela files under `verification/` and `distributed/` were not executed for this note.

## 4. Evaluation

Environment: Linux x86_64 cloud VM, `rustc 1.83.0 (90b35a623 2024-11-26)`, repository checkout of `taoyichen/ashdb`.

```bash
cargo test
cargo test --release --test kill sigkill_live_writer_never_corrupts
cargo build --release
tmp=$(mktemp -d)
target/release/ashdb -d "$tmp" bench --n 5000 --batch 100 --value-size 64
```

`cargo test` (debug): 120 passed, 0 failed, about 15 s. The kill test (release): 1 passed, about 0.26 s. The benchmark writes 5,000 records of 64 bytes in batches of 100: 50 commits, 0.044 s to 0.048 s, about 0.9 ms/commit, final version 50. Sampling `/proc/<pid>/status` `VmHWM` during one of those runs reported 3052 KiB. That is the benchmark process, not a 16 MiB cgroup measurement. DESIGN’s 16 MiB figure is a design budget; this run did not enforce it.

`cargo fmt --check` exited 0. `cargo clippy --all-targets` completed with warnings. `scripts/linux-test.sh` and `scripts/torture-swarm.sh` were not run.

The benchmark is a single-threaded load of small inline values on a tmpfs or local disk of this VM (whatever `mktemp` used). It is not a comparison with RocksDB or SQLite.

## 5. Limitations

**Filesystem.** Durability of an acknowledged `Ok` requires that `sync_all` on the segment, the manifest tmp, `segment/` or `vlog/` as applicable, and the database directory all returned before `Ok`. The code orders them that way. It cannot detect a disk that lies about barriers. `link` atomicity is assumed and not tested on a network filesystem.

**Checksums.** Detection is CRC-32 plus structural lengths. Collision patterns in DESIGN §3b are real. There is no cryptographic integrity on the KV records. Chronicle hashes blob bytes with SHA-256 in `src/bin/chronicle/sha256.rs` when verifying a snapshot; that hash is not the segment format.

**Scope.** One process set, one directory. `commit_at` covers one batch predicated on one version. Compaction can publish more than `max_runs` segments when a merge hits corruption. Grace `Duration::ZERO` disables the liveness window on purpose (`Options` documents that as an operator error in production). Values at or above `extent_threshold_bytes` (default 256 KiB) leave the segment and live in vlogs; the 3 MiB figure does not apply to that path.

**This branch’s code change.** Stable Rust 1.83 has neither `u64::is_multiple_of` nor `Duration::from_hours`. The tests and the CLI hex parser use `%` and `from_secs(3600)`. Commit, manifest, and segment code are unchanged.

## References in this repository

- DESIGN.md — format and the protocol this paper is checked against
- `src/database.rs` — `attempt_inner`, `commit`, `commit_at`, `garbage_collect`
- `src/directory.rs` — version scan and directory fsync
- `src/writer.rs` — segment `sync_all` before return from `finish`
- `tests/kill.rs`, `tests/crash.rs`, `tests/concurrency.rs`, `tests/model.rs`
