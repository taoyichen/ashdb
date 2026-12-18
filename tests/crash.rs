//! Crash and corruption behavior, per DESIGN.md §5/§7: torn or garbage files
//! are skipped by recovery; tmp litter is invisible; detected corruption in
//! the live file surfaces as an error rather than silent data.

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

fn version_path(directory: &std::path::Path, v: u64) -> std::path::PathBuf {
    directory.join(format!("db.v{v:012}"))
}

#[test]
fn torn_higher_version_is_skipped_and_not_reused() {
    let t = TestDir::new("torn");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "a", "1");
    put_one(&database, "b", "2"); // v2 is latest valid

    // Simulate a half-migrated copy appearing as db.v3: truncated payload.
    let v2 = fs::read(version_path(&t.0, 2)).unwrap();
    common::write_file(version_path(&t.0, 3), &v2[..v2.len() / 2]);

    // Reads fall back to v2.
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, 2);
    assert_eq!(
        database.get(b"b").unwrap().unwrap().value.to_vec().unwrap(),
        b"2"
    );

    // A new commit must not collide with the torn v3: it takes v4.
    let v = put_one(&database, "c", "3");
    assert_eq!(v, 4);
    assert_eq!(database.snapshot().unwrap().unwrap().version, 4);
    assert_eq!(
        database.get(b"c").unwrap().unwrap().value.to_vec().unwrap(),
        b"3"
    );
}

#[test]
fn garbage_file_and_tmp_litter_are_harmless() {
    let t = TestDir::new("garbage");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "k", "v");

    common::write_file(version_path(&t.0, 9), b"total garbage, not a snapshot");
    common::write_file(t.0.join("tmp/12345.0.tmp"), b"crashed writer leftovers");
    common::write_file(t.0.join("unrelated.txt"), b"ignored");

    assert_eq!(database.snapshot().unwrap().unwrap().version, 1);
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"v"
    );

    // Next commit targets 10 (max_version_seen=9), then recovery prefers it.
    assert_eq!(put_one(&database, "k2", "v2"), 10);
    assert_eq!(database.snapshot().unwrap().unwrap().version, 10);
}

#[test]
fn truncation_at_every_point_never_yields_wrong_data() {
    let t = TestDir::new("truncate-sweep");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "stable", "base"); // v1
    put_one(&database, "extra", "x"); // v2
    let v2_bytes = fs::read(version_path(&t.0, 2)).unwrap();
    common::remove_file(version_path(&t.0, 2));

    // Re-create v2 truncated at every length: recovery must yield either
    // v1 (torn v2 skipped) or, only at full length, v2.
    for cut in 0..=v2_bytes.len() {
        common::write_file(version_path(&t.0, 2), &v2_bytes[..cut]);
        let snapshot = database.snapshot().unwrap().unwrap();
        if cut == v2_bytes.len() {
            assert_eq!(snapshot.version, 2, "full file must validate");
        } else {
            assert_eq!(snapshot.version, 1, "cut at {cut} must fall back to v1");
            assert_eq!(
                snapshot
                    .get(b"stable")
                    .unwrap()
                    .unwrap()
                    .value
                    .to_vec()
                    .unwrap(),
                b"base"
            );
        }
    }
}

#[test]
fn block_bitflip_is_detected_not_silent() {
    let t = TestDir::new("bitflip");
    let database = Database::open(&t.0).unwrap();
    let mut b = WriteBatch::new();
    for i in 0..500u32 {
        b.put(format!("key{i:04}").into_bytes(), vec![b'x'; 100], 0);
    }
    database.commit(&b).unwrap();

    // Flip one bit inside the SEGMENT's data region (past the header). The
    // manifest still validates (file length unchanged, segment footer fine),
    // so the version opens; the damaged block must surface Corrupt on read —
    // never wrong data, never a silent skip.
    let seg_path = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0);
    let mut bytes = fs::read(&seg_path).unwrap();
    bytes[100] ^= 0x01;
    common::write_file(&seg_path, &bytes);

    let snapshot = database.snapshot().unwrap().unwrap();
    let res: Result<Vec<_>, _> = snapshot.iter_all().collect();
    assert!(matches!(res, Err(Error::Corrupt(_))));
}

#[test]
fn segment_truncation_invalidates_whole_version() {
    // Group atomicity: a manifest whose segment is torn (e.g. half-migrated)
    // must invalidate the entire version, falling back to the previous one.
    let t = TestDir::new("segment-trunc");
    let database = Database::open(&t.0).unwrap();
    put_one(&database, "a", "1"); // v1
    put_one(&database, "b", "2"); // v2 = [seg2, seg1]

    let seg_path = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0); // newest segment, belongs to v2 only
    let seg_bytes = fs::read(&seg_path).unwrap();

    for cut in [0, 1, seg_bytes.len() / 2, seg_bytes.len() - 1] {
        common::write_file(&seg_path, &seg_bytes[..cut]);
        // Fresh handle per cut: external in-place damage is discovered by
        // the pod-restart view (a live handle's pinned fds are by design
        // immune to file swaps and surface damage as read errors instead).
        let database = Database::open(&t.0).unwrap();
        let snapshot = database.snapshot().unwrap().unwrap();
        assert_eq!(snapshot.version, 1, "cut at {cut}: must fall back to v1");
        assert!(snapshot.get(b"b").unwrap().is_none());
    }
    common::write_file(&seg_path, &seg_bytes);
    let database = Database::open(&t.0).unwrap();
    assert_eq!(database.snapshot().unwrap().unwrap().version, 2);
    assert_eq!(
        database.get(b"b").unwrap().unwrap().value.to_vec().unwrap(),
        b"2"
    );
}

#[test]
fn gc_cleans_garbage_but_respects_grace() {
    let t = TestDir::new("gc-grace");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 2,
            garbage_collection_grace: Duration::from_secs(0), // everything is instantly expired
            ..Options::default()
        },
    )
    .unwrap();
    for i in 0..5 {
        put_one(&database, "k", &format!("v{i}"));
    }
    // Invalid file BELOW latest valid (5): deletable garbage.
    common::write_file(version_path(&t.0, 2), b"corrupted in place");
    // Invalid file ABOVE latest valid: holds max_version_seen up, must be kept.
    common::write_file(version_path(&t.0, 99), b"garbage");
    common::write_file(t.0.join("tmp/1.1.tmp"), b"junk");

    let r = database.garbage_collect().unwrap();
    assert_eq!(r.removed_old_versions, 2); // kept v5, v4; removed valid v3, v1
    assert_eq!(r.removed_invalid, 1); // v2 only
    assert_eq!(r.removed_tmp, 1);
    assert_eq!(r.latest, Some(5));
    assert!(
        version_path(&t.0, 99).exists(),
        "invalid max must survive gc"
    );
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"v4"
    );

    // With a long grace, fresh garbage must survive gc even below latest.
    let db2 = Database::open_with(
        &t.0,
        Options {
            keep_versions: 2,
            garbage_collection_grace: Duration::from_secs(3600),
            ..Options::default()
        },
    )
    .unwrap();
    common::write_file(version_path(&t.0, 3), b"fresh garbage");
    common::write_file(t.0.join("tmp/2.2.tmp"), b"fresh junk");
    let r2 = db2.garbage_collect().unwrap();
    assert_eq!(r2.removed_invalid, 0);
    assert_eq!(r2.removed_tmp, 0);
    assert!(version_path(&t.0, 3).exists());
}

#[test]
fn gc_never_regresses_max_seen() {
    // The CAS is only sound if version numbers never regress. An invalid
    // file holding the max version number must survive gc until real
    // commits grow past it — otherwise two writers can commit at different
    // numbers and one acked commit silently vanishes (review finding).
    let t = TestDir::new("gc-maxseen");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 2,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    put_one(&database, "a", "1");
    put_one(&database, "b", "2"); // v1, v2 valid
    common::write_file(version_path(&t.0, 50), b"torn migration copy");

    let r = database.garbage_collect().unwrap();
    assert_eq!(
        r.removed_invalid, 0,
        "invalid max_version_seen holder must be kept"
    );
    assert!(version_path(&t.0, 50).exists());

    // Commits target above the invalid file, never colliding below it.
    assert_eq!(put_one(&database, "c", "3"), 51);
    assert_eq!(put_one(&database, "d", "4"), 52);

    // Now latest_valid (52) exceeds it: it is deletable garbage.
    let r2 = database.garbage_collect().unwrap();
    assert_eq!(r2.removed_invalid, 1);
    assert!(!version_path(&t.0, 50).exists());
}

#[test]
fn snapshot_survives_gc_of_its_file() {
    let t = TestDir::new("pin");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    put_one(&database, "k", "old");
    let pinned = database.snapshot().unwrap().unwrap(); // holds fd to v1

    put_one(&database, "k", "new"); // v2
    let r = database.garbage_collect().unwrap();
    assert_eq!(r.removed_old_versions, 1); // v1 unlinked

    // POSIX: the open fd keeps the inode alive; the pinned snapshot still reads.
    assert_eq!(
        pinned.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"old"
    );
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        b"new"
    );
}

#[test]
fn gc_segment_pass_fails_closed_on_unresolved_invalid_manifest() {
    // Round-A regression: while an invalid version file remains (here: one
    // ABOVE latest valid, which pass 2a must preserve for max_version_seen),
    // gc must not delete ANY segment — a bytes-corrupt manifest yields zero
    // references, and reclaiming "unreferenced" segments would turn a
    // repairable fault into permanent loss.
    let t = TestDir::new("gc-fail-closed");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    put_one(&database, "a", "1"); // v1: [seg1]
    put_one(&database, "b", "2"); // v2: [seg2, seg1]
    common::write_file(version_path(&t.0, 50), b"bit-flipped manifest");

    let segments_before = fs::read_dir(t.0.join("segment")).unwrap().count();
    let report = database.garbage_collect().unwrap();
    assert!(report.segment_pass_skipped, "skip flag must be visible");
    assert_eq!(report.removed_segments, 0);
    assert_eq!(
        fs::read_dir(t.0.join("segment")).unwrap().count(),
        segments_before,
        "no segment may be deleted while an invalid manifest is unresolved"
    );

    // Once commits grow past the invalid file and gc clears it, segment
    // collection resumes.
    let mut batch = WriteBatch::new();
    batch.put(&b"c"[..], &b"3"[..], 0);
    database.commit(&batch).unwrap(); // v51
    database.garbage_collect().unwrap(); // removes invalid v50 (below latest)
    let report = database.garbage_collect().unwrap();
    assert!(!report.segment_pass_skipped);
    assert_eq!(
        database.get(b"a").unwrap().unwrap().value.to_vec().unwrap(),
        b"1"
    );
}
