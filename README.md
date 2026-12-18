# ashdb

Embedded ordered key–value store whose commit point is a POSIX `link(2)` of an already-fsynced manifest. There is no write-ahead log and no replay. A crash leaves either the previous valid version or a new one that passes group validation; everything else is ignored or garbage-collected.

**Mechanism.** A version is `db.vN`, a small manifest naming immutable sorted segments. `Database::commit` writes the batch as a new segment (`File::sync_all` inside `SnapshotWriter::finish`), fsyncs `segment/` (and `vlog/` when the manifest references one), writes `tmp/…tmp` and fsyncs it, then `link`s that tmp onto `db.v{max_seen+1}`. `EEXIST` is a conflict. After a successful link the database directory is fsynced. `commit` retries conflicts (default 1000). `commit_at(batch, Some(base))` does not retry: it returns `Error::Conflict` unless the newest valid version is still `base`.

**Checked on this machine** (Linux x86_64, `rustc 1.83.0`, Dec 2026): `cargo test` **120 passed**; release `bench --n 5000 --batch 100 --value-size 64` **50 commits, ~0.9 ms/commit, peak VmHWM 3052 KiB**; `cargo test --release --test kill sigkill_live_writer_never_corrupts` **passed** (12 `SIGKILL`s of a live writer).

Normative format and protocol: [DESIGN.md](DESIGN.md). Argument and threat model: [docs/paper.md](docs/paper.md).

## Build and reproduce

Unix, 64-bit only (`compile_error` otherwise). No third-party crates.

```bash
cargo test
cargo fmt --check
cargo build --release

tmp=$(mktemp -d)
target/release/ashdb -d "$tmp" bench --n 5000 --batch 100 --value-size 64
cargo test --release --test kill sigkill_live_writer_never_corrupts
```

`cargo clippy --all-targets` warns. This tree is not clean under `clippy -D warnings`.

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on pull requests, pushes to `main`, and `v*` tags: `cargo fmt --check`, `cargo test`, the release SIGKILL test, `cargo clippy --all-targets` (warnings do not fail the job), and `cargo build --release`. The release `ashdb` binary is uploaded as an artifact; a `v*` tag also attaches it to a GitHub Release.

Optional, needs Docker: `./scripts/linux-test.sh`, `DURATION=60 ./scripts/torture-swarm.sh`. Not run for the numbers above.

## What a commit actually does

Implemented in `Database::attempt_inner` (`src/database.rs`):

1. Read the newest **valid** manifest and `max_version_seen` (highest `db.v*` name, valid or not). The new file is `db.v{max_version_seen+1}`, so a torn higher name is not reused (`directory.rs`).
2. If the batch is non-empty, append an L0 segment. While the run count exceeds `max_runs` (default **8**), merge one adjacent pair: the first pair whose larger file is at most `merge_size_ratio` (default **3**) times the smaller; otherwise the adjacent pair with the smallest combined size. A corrupt block aborts the merge loop and the commit still publishes, over budget. Tombstones drop only when the merged pair includes the oldest run.
3. `fsync` `vlog/` if any run references a vlog; `fsync` `segment/` if this attempt created a segment. Both happen **before** the manifest is linked.
4. Liveness check on files the final manifest will name, then write the manifest to a unique `tmp/` file (`O_EXCL`) and `sync_all` it.
5. If a valid version `>= target` already exists, return `Conflict` and do not link.
6. `std::fs::hard_link(tmp, db.vN)`. That is the visibility point. `AlreadyExists` → `Conflict`.
7. `fsync` the database directory. If that fails, the call returns `Io`. The link may already be visible to other processes.
8. If a higher valid version exists and does not reference a segment this attempt created, unlink **only** the new manifest and return `Conflict`. If a descendant already references those segments, return `Ok` (the batch was absorbed).
9. Re-open the published version. `Corrupt` or `NotFound` → `Conflict`, and the manifest is left in place so `max_version_seen` does not move backwards.

`commit` loops on `Conflict`. `commit_at` checks `expected_base` once, then performs a single `attempt`. Passing `None` means “database must still be empty.”

Readers call `snapshot()`, which opens the highest valid manifest group and caches it by manifest **inode and length**, not by version number alone. A snapshot pins the files it opened. Range scans merge runs newest-first.

Recovery is that directory scan. Invalid manifests and torn segments are skipped (`tests/crash.rs` truncates a manifest at every byte offset). There is no log to replay. `garbage_collect` is explicit, not a background thread. Default grace is **1 hour**, `keep_versions` is **2**. Unreferenced segments and vlogs are renamed into `trash/` and deleted only on a later pass. If a missing referenced file is still in `trash/`, open renames it back (`heal_from_trash`). While any invalid `db.v*` remains, segment reclamation is skipped (`segment_pass_skipped`).

## API

```rust
use ashdb::{Database, WriteBatch};

let db = Database::open("/data/mydb")?;
let mut batch = WriteBatch::new();
batch.put(&b"k1"[..], &b"v1"[..], ts_millis);
batch.delete(&b"old"[..]);
db.commit(&batch)?;                    // upsert; retries Conflict
db.commit_at(&batch, Some(base))?;     // one attempt; Conflict if base moved

if let Some(snap) = db.snapshot()? {
    for rec in snap.range(Some(b"a"), Some(b"z")) { /* ... */ }
}
```

```bash
target/release/ashdb -d /data/mydb put user/alice '{"role":"admin"}'
target/release/ashdb -d /data/mydb get user/alice
target/release/ashdb -d /data/mydb scan --from user/ --to user0
```

Large values are staged into vlog files (threshold default 256 KiB, DESIGN §10). `chronicle` (`src/bin/chronicle/`) is a content-addressed tree stored as ashdb values; its SHA-256 lives in that binary, not in the KV library.

## Tests that pin the claims

| Test | What it checks |
| --- | --- |
| `tests/kill.rs` | 12 `SIGKILL`s of `ashdb bench` at staggered delays; after each, open succeeds, a full scan does not error, record count and version do not decrease; then one more commit |
| `tests/crash.rs` | torn manifest skipped; bit flip in a segment block returns `Corrupt` on read; GC keeps an invalid file that holds the max version; snapshot fd still reads after its manifest is unlinked; segment GC skipped while an invalid manifest remains |
| `tests/concurrency.rs` | 8 threads × 20 commits → version 160, no missing keys; 6 processes → version 6 and the six values; two handles × 30 commits → version 60 |
| `tests/model.rs` | 10 commits × 300 random ops match a `BTreeMap` |

`tests/kill.rs` kills the process. It does not cut power, drop the disk cache, or check that every acknowledged key is still present — only that the visible count and version are monotonic.

## Limits

- Local POSIX `link` and directory `fsync`. Not specified for NFS or for disks that acknowledge `fsync` before data is stable. A crash after `link` and before the directory `fsync` can lose the new name.
- CRC-32 on segment blocks, the segment index, and the manifest payload. A one-bit flip in a data block is detected (`block_bitflip_is_detected_not_silent`). CRC-32 does not detect every error pattern; DESIGN §3b records collisions. It is not authentication.
- One directory, one machine. `distributed/` is a design draft and is not what `cargo test` runs.
- `commit_at` serializes a single batch against one snapshot version. There is no multi-statement transaction object.

## License

MIT. [LICENSE](LICENSE).
