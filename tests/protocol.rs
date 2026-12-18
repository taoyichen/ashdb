//! Commit-protocol contract tests (the earlier design notes B0: F17 — DESIGN.md §4
//! steps 4b/6 had no test at all).
//!
//! Coverage honesty: steps 4b (pre-link staleness) and 6 (ABA retraction /
//! descendant absorption) are only reachable through real concurrent
//! interleavings — this file drives them STATISTICALLY with contending
//! writers and asserts the one invariant every interleaving must preserve:
//! an OCC increment is applied exactly once per acknowledged success.
//! (The historical absorption bug reported Ok-committed batches as Conflict,
//! and the retry double-applied them.) Step 7 (post-publish self-check under
//! a mid-publish GC harvest) needs syscall-level fault injection and is
//! deferred to the DST roadmap item (DESIGN.md §9) — recorded here so the
//! gap stays visible, not silently forgotten.
//!
//! This file is deliberately NOT under tests/adversarial_*.rs: the pairing
//! gate requires deterministic red-under-mutation, and a statistical test
//! would make that gate flaky. Its effectiveness check is the assertion
//! itself (exactly-once accounting over hundreds of contended commits).

mod common;

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use ashdb::{Database, Error, Options, WriteBatch};
use common::TestDir;

fn read_counter(database: &Database) -> (Option<u64>, u64) {
    let snapshot = database.snapshot().unwrap();
    snapshot.map_or((None, 0), |s| {
        let version = s.version;
        let value = s.get(b"counter").unwrap().map_or(0, |r| {
            String::from_utf8(r.value.to_vec().unwrap())
                .unwrap()
                .parse::<u64>()
                .unwrap()
        });
        (Some(version), value)
    })
}

/// Contended OCC increments across handles + concurrent aggressive GC:
/// the final counter must equal the number of acknowledged successes —
/// a commit absorbed by a descendant (§4 step 6) must be reported Ok
/// (returning Conflict makes the caller re-apply), and a genuinely
/// conflicted commit must not have landed.
#[test]
fn occ_increments_apply_exactly_once_under_contention() {
    let t = TestDir::new("protocol-occ");
    let acked = Arc::new(AtomicU64::new(0));
    let writers = 3;
    let per_writer = 40;

    std::thread::scope(|scope| {
        let mut writer_handles = Vec::new();
        for _ in 0..writers {
            let directory = t.0.clone();
            let acked = Arc::clone(&acked);
            writer_handles.push(scope.spawn(move || {
                let database = Database::open(&directory).unwrap();
                for _ in 0..per_writer {
                    loop {
                        let (base, value) = read_counter(&database);
                        let mut batch = WriteBatch::new();
                        batch.put(&b"counter"[..], (value + 1).to_string().into_bytes(), 0);
                        match database.commit_at(&batch, base) {
                            Ok(_) => {
                                acked.fetch_add(1, Ordering::SeqCst);
                                break;
                            }
                            Err(Error::Conflict { .. }) => {}
                            Err(other) => panic!("unexpected commit error: {other}"),
                        }
                    }
                }
            }));
        }
        // Aggressive version recycling alongside the writers widens the
        // 4b/6 windows (version numbers freed under stalled writers).
        let directory = t.0.clone();
        let stop = Arc::new(AtomicU64::new(0));
        let stop_flag = Arc::clone(&stop);
        let collector = scope.spawn(move || {
            // grace = 1s, NOT 0: grace 0 disables liveness protection
            // entirely (the earlier design notes §6c) and a concurrent collector
            // would harvest in-flight segments forever — a designed
            // livelock, which is why torture-swarm runs at 2s too.
            let database = Database::open_with(
                &directory,
                Options {
                    keep_versions: 1,
                    garbage_collection_grace: Duration::from_secs(1),
                    ..Options::default()
                },
            )
            .unwrap();
            while stop_flag.load(Ordering::SeqCst) == 0 {
                let _ = database.garbage_collect();
                std::thread::yield_now();
            }
        });
        for handle in writer_handles {
            handle.join().unwrap();
        }
        stop.store(1, Ordering::SeqCst);
        collector.join().unwrap();
    });

    let database = Database::open(&t.0).unwrap();
    let (_, value) = read_counter(&database);
    let total = acked.load(Ordering::SeqCst);
    assert_eq!(
        total,
        u64::try_from(writers * per_writer).unwrap(),
        "a writer under-acked"
    );
    assert_eq!(
        value, total,
        "exactly-once violated: counter {value} vs {total} acknowledged \
         increments (absorption misreport double-applies, or an acked \
         commit vanished)"
    );
}
