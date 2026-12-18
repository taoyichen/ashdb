//! Adversarial liveness tests for two-phase trash reaping.
//! Pairing contract: see `tests/adversarial_format.rs` header.

mod common;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use ashdb::{Database, Options, WriteBatch};
use common::{Lcg, TestDir};

fn put_one(database: &Database, k: &str, v: &str) -> u64 {
    let mut b = WriteBatch::new();
    b.put(k.as_bytes().to_vec(), v.as_bytes().to_vec(), 0);
    database.commit(&b).unwrap()
}

/// The fail-closed heart of two-phase reaping (DESIGN.md §6): a file sitting
/// in trash/ that is STILL referenced by a live manifest must be healed back
/// to its original location, never purged. This is the interleaving the
/// design calls out as the phase-1 residual — a writer publishes a manifest
/// naming a file gc quarantined a moment earlier — and the only deletion
/// point that could otherwise destroy acked data.
#[test]
fn referenced_file_in_trash_is_healed_not_purged() {
    let t = TestDir::new("heal-referenced");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    put_one(&database, "k", "v"); // v1 = [seg1], seg1 referenced by the live manifest

    // Simulate gc having quarantined seg1 into trash/ (a genuine rename, as
    // the reaper does) while the manifest still references it — the phase-1
    // residual. purge_trash must heal it back, not delete it.
    let seg1 = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0);
    let name = seg1.file_name().unwrap().to_owned();
    let trash_copy = t.0.join("trash").join(&name);
    common::rename(&seg1, &trash_copy);
    assert!(trash_copy.exists() && !seg1.exists());

    let report = database.garbage_collect().unwrap();

    // The trash entry was referenced: healed, not purged.
    assert_eq!(report.purged_from_trash, 0, "a referenced file was purged");
    assert!(
        report.healed_from_trash >= 1,
        "referenced trash file not healed"
    );
    assert!(
        !trash_copy.exists(),
        "healed file still lingering in trash/"
    );
    // Data intact and readable — no torn group.
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"v"
    );
    assert!(seg1.exists(), "referenced segment destroyed");
}

/// Re-audit #2 (F04-class loss): a staged value's sealed vlog must survive a
/// STREAMING merge whose single pass outlives the whole gc grace, under a
/// concurrent gc storm. The in-merge heartbeat only fired BETWEEN merge
/// pairs, so one long pair-merge left the staged vlog silent past grace; a
/// concurrent gc quarantined it and the live writer's commit died with the
/// terminal `StagedValueExpired`. The fix moves the heartbeat checkpoint into
/// the streaming loops (DESIGN.md §4 rule 3): max silence of every
/// to-be-referenced file ≤ grace/4 regardless of merge duration.
#[test]
fn staged_vlog_survives_streaming_merge_longer_than_grace() {
    let t = TestDir::new("merge-heartbeat");
    let grace = Duration::from_millis(500);

    // Setup: two similar-size runs, big enough that ONE pair-merge streams
    // for a multiple of `grace` in a debug build (measured ~4x on a fast
    // 2026 laptop — headroom for faster machines; slower machines only gain
    // margin). Observed pre-fix failure: the attempt's fresh L0 segment (as
    // well as the staged vlog) went silent past grace during the pair-merge
    // and was quarantined, so EVERY retry failed the same way — a Conflict
    // livelock that burned all retries. max_runs = 8 so setup never merges.
    let setup = Database::open_with(
        &t.0,
        Options {
            max_runs: 8,
            garbage_collection_grace: grace,
            ..Options::default()
        },
    )
    .unwrap();
    let mut lcg = Lcg(42);
    for run in 0..2u8 {
        let mut batch = WriteBatch::new();
        for i in 0..30_000u32 {
            let mut value = vec![0u8; 3000];
            for byte in &mut value {
                *byte = u8::try_from((lcg.next() >> 32) & 0xff).unwrap();
            }
            batch.put(format!("bulk/{run}/{i:06}").into_bytes(), value, 0);
        }
        setup.commit(&batch).unwrap();
    }
    drop(setup);

    // The writer under test: run budget 1 forces the commit to merge every
    // pair; the staged value's vlog is sealed at commit start and from then
    // on only heartbeats keep it alive. Retries are capped low so the
    // broken-heartbeat failure mode (observed pre-fix: EVERY attempt loses
    // the staged vlog to gc mid-merge and Conflicts — a livelock that burned
    // all 1000 default retries) reddens in seconds, not minutes; the fixed
    // code publishes on the first attempt, so the cap is never felt.
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 1,
            max_commit_retries: 3,
            garbage_collection_grace: grace,
            ..Options::default()
        },
    )
    .unwrap();
    let payload: Vec<u8> = (0..2_000_000u32).map(|i| (i % 251) as u8).collect();
    let staged = database
        .stage_value(&mut std::io::Cursor::new(payload.clone()))
        .unwrap();
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"big"[..], staged, 0);

    // Concurrent reaper: a second handle running gc in a tight loop for the
    // whole duration of the commit.
    let stop = Arc::new(AtomicBool::new(false));
    let reaper = {
        let directory = t.0.clone();
        let stop = Arc::clone(&stop);
        std::thread::spawn(move || {
            let gc = Database::open_with(
                &directory,
                Options {
                    garbage_collection_grace: grace,
                    ..Options::default()
                },
            )
            .unwrap();
            while !stop.load(Ordering::Relaxed) {
                let _ = gc.garbage_collect();
                std::thread::sleep(Duration::from_millis(25));
            }
        })
    };

    let result = database.commit(&batch);
    stop.store(true, Ordering::Relaxed);
    reaper.join().unwrap();

    result.expect("a live writer's commit failed during a long merge under concurrent gc");
    let got = database
        .get(b"big")
        .unwrap()
        .expect("staged value missing after merge");
    assert_eq!(got.value.to_vec().unwrap(), payload);
}
