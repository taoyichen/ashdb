//! Manifest + runs behavior: run budget, compaction correctness, tombstone
//! elimination, segment GC.

mod common;

use std::collections::BTreeMap;
use std::fs;
use std::time::Duration;

use ashdb::{Database, Options, WriteBatch};
use common::{Lcg, TestDir};

#[test]
fn runs_bounded_and_data_correct_across_compactions() {
    let t = TestDir::new("runs-bound");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 3,
            block_target_bytes: 4 << 10,
            ..Options::default()
        },
    )
    .unwrap();
    let mut model: BTreeMap<Vec<u8>, (Vec<u8>, u64)> = BTreeMap::new();
    let mut rng = Lcg(9);

    for round in 0..12u64 {
        let mut batch = WriteBatch::new();
        for _ in 0..80 {
            let key = rng.bytes(16);
            if rng.next() % 4 == 0 {
                batch.delete(key.clone());
                model.remove(&key);
            } else {
                let value = rng.bytes(60);
                let ts = rng.next() % 1_000_000;
                batch.put(key.clone(), value.clone(), ts);
                model.insert(key, (value, ts));
            }
        }
        database.commit(&batch).unwrap();

        let snapshot = database.snapshot().unwrap().unwrap();
        assert!(
            snapshot.runs() <= 3,
            "round {round}: {} runs exceeds max_runs",
            snapshot.runs()
        );
        let got: Vec<_> = snapshot
            .iter_all()
            .map(|r| {
                let r = r.unwrap();
                (r.key, (r.value.to_vec().unwrap(), r.ts))
            })
            .collect();
        let want: Vec<_> = model.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        assert_eq!(got, want, "round {round}: scan diverged from model");
    }
}

#[test]
fn explicit_compact_drops_tombstones_and_shadowed() {
    let t = TestDir::new("compact");
    let database = Database::open(&t.0).unwrap();

    let mut b = WriteBatch::new();
    for i in 0..100u32 {
        b.put(format!("k{i:03}").into_bytes(), vec![b'v'; 32], 0);
    }
    database.commit(&b).unwrap();

    let mut b = WriteBatch::new();
    for i in 0..40u32 {
        b.delete(format!("k{i:03}").into_bytes());
    }
    for i in 40..60u32 {
        b.put(format!("k{i:03}").into_bytes(), vec![b'w'; 32], 1); // overwrite
    }
    database.commit(&b).unwrap();

    let before = database.snapshot().unwrap().unwrap();
    assert_eq!(before.runs(), 2);
    assert_eq!(before.raw_record_count(), 160); // 100 + 40 tombstones + 20

    let v = database.compact().unwrap();
    let after = database.snapshot().unwrap().unwrap();
    assert_eq!(after.version, v);
    assert_eq!(after.runs(), 1);
    // Tombstones and shadowed versions are gone: raw == live == 60.
    assert_eq!(after.raw_record_count(), 60);
    assert_eq!(after.iter_all().count(), 60);
    assert!(after.get(b"k000").unwrap().is_none());
    assert_eq!(
        after.get(b"k040").unwrap().unwrap().value.to_vec().unwrap(),
        vec![b'w'; 32]
    );
    assert_eq!(
        after.get(b"k099").unwrap().unwrap().value.to_vec().unwrap(),
        vec![b'v'; 32]
    );
}

#[test]
fn unreferenced_segments_are_gced_referenced_kept() {
    let t = TestDir::new("segment-gc");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    )
    .unwrap();
    let mut b = WriteBatch::new();
    b.put(&b"a"[..], &b"1"[..], 0);
    database.commit(&b).unwrap(); // v1: [seg1]
    let mut b = WriteBatch::new();
    b.put(&b"b"[..], &b"2"[..], 0);
    database.commit(&b).unwrap(); // v2: [seg2, seg1]
    database.compact().unwrap(); // v3: [seg3]

    // Plus one orphan from a "crashed writer".
    common::write_file(t.0.join("segment/99999.9.segment"), b"orphan junk");

    let seg_count = fs::read_dir(t.0.join("segment")).unwrap().count();
    assert_eq!(seg_count, 4); // seg1, seg2, seg3, orphan

    let r = database.garbage_collect().unwrap();
    // v1, v2 deleted (beyond keep, unreferenced); seg1, seg2, orphan deleted.
    assert_eq!(r.removed_old_versions, 2);
    assert_eq!(r.removed_segments, 3);
    assert_eq!(fs::read_dir(t.0.join("segment")).unwrap().count(), 1);
    assert_eq!(
        database.get(b"a").unwrap().unwrap().value.to_vec().unwrap(),
        b"1"
    );
    assert_eq!(
        database.get(b"b").unwrap().unwrap().value.to_vec().unwrap(),
        b"2"
    );
}
