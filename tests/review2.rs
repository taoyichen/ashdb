//! Regression tests for the phase-2 adversarial review findings.

mod common;

use std::fs;
use std::time::Duration;

use ashdb::{Database, Error, Options, WriteBatch};
use common::TestDir;

fn put_one(database: &Database, k: &str, v: &str) -> u64 {
    let mut b = WriteBatch::new();
    b.put(k.as_bytes().to_vec(), v.as_bytes().to_vec(), 0);
    database.commit(&b).unwrap()
}

/// Missing referenced segment = invalid group, never a stuck database.
#[test]
fn missing_segment_invalidates_version_not_database() {
    let t = TestDir::new("missing-segment");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "a", "1"); // v1 = [seg1]
    put_one(&database, "b", "2"); // v2 = [seg2, seg1]

    // Delete v2's newest segment: v2 becomes a torn group.
    let seg2 = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0);
    common::remove_file(&seg2);

    // A fresh handle (the pod-restart view — the cached handle would keep
    // serving its pinned fds) falls back to v1: no error, no infinite rescan.
    let database = Database::open(&t.0).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, 1);
    assert_eq!(
        snapshot.get(b"a").unwrap().unwrap().value.to_vec().unwrap(),
        b"1"
    );
    assert!(snapshot.get(b"b").unwrap().is_none());

    // Commits keep working, targeting above the torn version.
    assert_eq!(put_one(&database, "c", "3"), 3);
    assert_eq!(
        database.get(b"c").unwrap().unwrap().value.to_vec().unwrap(),
        b"3"
    );

    // gc classifies the torn v2 as invalid; once latest valid (v3) exceeds
    // it, it is deletable garbage.
    let database = Database::open_with(
        &t.0,
        Options {
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    let r = database.garbage_collect().unwrap();
    assert_eq!(r.removed_invalid, 1);
    assert!(!t.0.join("db.v000000000002").exists());
}

/// A fresh directory whose only version is a torn group: empty database,
/// not an error; the first commit revives it.
#[test]
fn all_versions_torn_reads_as_empty_and_recovers() {
    let t = TestDir::new("all-torn");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "a", "1"); // v1 = [seg1]
    let seg1 = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0);
    common::remove_file(&seg1);

    // Fresh handle: the only version is a torn group -> empty database.
    let database = Database::open(&t.0).unwrap();
    assert!(database.snapshot().unwrap().is_none());
    assert!(database.get(b"a").unwrap().is_none());
    // max_version_seen still counts the torn v1: the next commit targets v2.
    assert_eq!(put_one(&database, "x", "9"), 2);
    assert_eq!(
        database.get(b"x").unwrap().unwrap().value.to_vec().unwrap(),
        b"9"
    );
}

/// `keep_versions` = 0 must not let gc wipe the latest version.
#[test]
fn keep_versions_zero_is_clamped() {
    let t = TestDir::new("keep0");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 0,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    for i in 0..3 {
        put_one(&database, "k", &format!("v{i}"));
    }
    let r = database.garbage_collect().unwrap();
    assert_eq!(r.latest, Some(3));
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"v2"
    );
    assert!(database.snapshot().unwrap().is_some());
}

/// A corrupt block in a base run must not brick commits: the pair merge
/// hits the corruption and the commit publishes over budget instead
/// (degraded mode); the corruption still surfaces on reads and on explicit
/// `compact()`. `max_runs` = 1 forces the damaged run into every merge — with a
/// larger budget the tiered policy would simply merge around it.
#[test]
fn corrupt_block_degrades_but_writes_stay_available() {
    let t = TestDir::new("degraded");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 1,
            ..Options::default()
        },
    )
    .unwrap();
    let mut b = WriteBatch::new();
    for i in 0..200u32 {
        b.put(format!("a{i:04}").into_bytes(), vec![b'x'; 64], 0);
    }
    database.commit(&b).unwrap(); // v1 = [seg1] (budget 1 keeps one run)

    // Flip a bit inside seg1's block payload (footer stays valid).
    let seg1 = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .pop()
        .unwrap();
    let mut bytes = fs::read(&seg1).unwrap();
    bytes[200] ^= 0x01;
    common::write_file(&seg1, &bytes);

    // Next commit must merge L0 with the damaged run (budget 1): the merge
    // hits the corrupt block, degrades to publishing over budget, and the
    // commit SUCCEEDS.
    let v = put_one(&database, "c0", "still-writable");
    assert_eq!(v, 2);
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.runs(), 2, "degraded mode exceeds the run budget");
    assert_eq!(
        snapshot
            .get(b"c0")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        b"still-writable"
    );

    // Explicit compaction reports the corruption loudly.
    assert!(matches!(database.compact(), Err(Error::Corrupt(_))));

    // Reads touching the damaged run error; a scan over it fails.
    let res: Result<Vec<_>, _> = snapshot.range(Some(b"a"), Some(b"b")).collect();
    assert!(matches!(res, Err(Error::Corrupt(_))));
}

/// The point of tiered compaction: a large base run is NOT rewritten by a
/// stream of small over-budget commits — small runs merge with each other.
#[test]
fn tiered_merge_leaves_large_base_run_alone() {
    let t = TestDir::new("tiered");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 4,
            ..Options::default()
        },
    )
    .unwrap();
    // Build a large base run.
    let mut b = WriteBatch::new();
    for i in 0..2000u32 {
        b.put(format!("base{i:05}").into_bytes(), vec![b'x'; 100], 0);
    }
    database.commit(&b).unwrap();
    database.compact().unwrap();
    let base_path = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .pop()
        .unwrap();

    // A stream of small commits, many of them over budget.
    for i in 0..20u32 {
        put_one(&database, &format!("small{i:03}"), "v");
        let snapshot = database.snapshot().unwrap().unwrap();
        assert!(snapshot.runs() <= 4, "run budget violated");
        assert!(
            snapshot
                .run_paths(database.directory())
                .contains(&base_path),
            "commit {i}: large base run was rewritten by a small commit"
        );
    }
    // All data still present.
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.iter_all().count(), 2020);
}

/// Tombstones survive partial merges (they must keep shadowing older runs)
/// and die only when a merge includes the oldest run.
#[test]
fn tombstones_survive_partial_merges() {
    let t = TestDir::new("tombstone-partial");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 3,
            ..Options::default()
        },
    )
    .unwrap();
    // The victim key lives in the (large) oldest run.
    let mut b = WriteBatch::new();
    for i in 0..500u32 {
        b.put(format!("k{i:04}").into_bytes(), vec![b'x'; 64], 0);
    }
    database.commit(&b).unwrap();
    database.compact().unwrap();

    // Delete it, then push small commits so the tombstone gets carried
    // through partial merges among the small runs.
    let mut b = WriteBatch::new();
    b.delete(&b"k0100"[..]);
    database.commit(&b).unwrap();
    for i in 0..10u32 {
        put_one(&database, &format!("pad{i:02}"), "v");
        assert!(
            database.get(b"k0100").unwrap().is_none(),
            "commit {i}: deleted key resurrected — tombstone lost in a partial merge"
        );
    }

    // Full compaction reaches the oldest run: tombstone does its work and dies.
    database.compact().unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.runs(), 1);
    assert!(snapshot.get(b"k0100").unwrap().is_none());
    assert_eq!(snapshot.iter_all().count(), 499 + 10);
    assert_eq!(
        snapshot.raw_record_count(),
        499 + 10,
        "tombstone not dropped"
    );
}

/// Range pruning: corruption in a run whose keys are disjoint from the
/// queried range must not affect the query.
#[test]
fn range_pruning_isolates_disjoint_corruption() {
    let t = TestDir::new("prune");
    let database = Database::open(&t.0).unwrap();
    let mut b = WriteBatch::new();
    for i in 0..100u32 {
        b.put(format!("a{i:04}").into_bytes(), vec![b'x'; 64], 0);
    }
    database.commit(&b).unwrap(); // seg1: a* keys only
    let mut b = WriteBatch::new();
    for i in 0..100u32 {
        b.put(format!("b{i:04}").into_bytes(), vec![b'y'; 64], 0);
    }
    database.commit(&b).unwrap(); // seg2: b* keys only

    let seg1 = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .pop()
        .unwrap(); // oldest = seg1
    let mut bytes = fs::read(&seg1).unwrap();
    bytes[200] ^= 0x01;
    common::write_file(&seg1, &bytes);

    let snapshot = database.snapshot().unwrap().unwrap();
    // The b* range never touches seg1: must succeed despite its corruption.
    let got: Vec<_> = snapshot
        .range(Some(b"b"), Some(b"c"))
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert_eq!(got.len(), 100);
    // The a* range does touch it: must error, not silently skip.
    let res: Result<Vec<_>, _> = snapshot.range(Some(b"a"), Some(b"b")).collect();
    assert!(matches!(res, Err(Error::Corrupt(_))));
}
