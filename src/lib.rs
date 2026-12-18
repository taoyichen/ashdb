//! # ashdb
//!
//! Crash-first embedded KV store for turbulent environments: processes that
//! are killed and restarted constantly, power loss mid-write, tiny memory
//! budgets, append-only-friendly media.
//!
//! Design (full spec in DESIGN.md):
//! - Every commit writes the batch as an immutable, sorted, checksummed
//!   segment and publishes a manifest listing all segments with an atomic
//!   `link(2)` — the commit point and the writer-serialization CAS in one
//!   primitive. Over-budget commits merge size-similar adjacent runs
//!   (tiered compaction).
//! - The current database is simply "the highest-numbered file that
//!   validates". Recovery is a directory listing; there is no WAL, no repair.
//! - Crashes at any instant leave only invisible garbage for
//!   [`Database::garbage_collect`].
//! - Readers hold immutable snapshots (free snapshot isolation); writers get
//!   upsert commits ([`Database::commit`]) or OCC transactions ([`Database::commit_at`]).
//!
//! ```no_run
//! use ashdb::{Database, WriteBatch};
//!
//! let database = Database::open("/data/mydb")?;
//! let mut b = WriteBatch::new();
//! b.put(&b"k1"[..], &b"v1"[..], 1723000000000);
//! b.delete(&b"old"[..]);
//! let version = database.commit(&b)?;
//!
//! if let Some(snapshot) = database.snapshot()? {
//!     for record in snapshot.range(Some(b"k"), Some(b"l")) {
//!         let record = record?;
//!         println!("{:?} => {:?} @ {}", record.key, record.value, record.ts);
//!     }
//! }
//! # Ok::<(), ashdb::Error>(())
//! ```

#[cfg(not(all(unix, target_pointer_width = "64")))]
compile_error!(
    "ashdb supports Unix 64-bit targets only: it relies on FileExt positioned \
     reads, inode identity, POSIX fd pinning and u64-to-usize casts."
);

mod batch;
pub mod checksum;
mod database;
mod directory;
mod error;
pub mod format;
mod fsops;
mod manifest;
mod segment;
pub mod varint;
mod view;
mod vlog;
mod writer;

pub use batch::{Op, WriteBatch};
pub use database::StagedValue;
pub use database::{Database, GarbageCollectionReport, Options};
pub use error::{Error, Result};
pub use view::{RangeIterator, Record, Snapshot, Value, ValueReader};
