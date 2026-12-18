mod common;

use ashdb::{Database, Error, WriteBatch};
use common::TestDir;

#[test]
fn empty_db_reads() {
    let t = TestDir::new("empty");
    let database = Database::open(&t.0).unwrap();
    assert!(database.get(b"k").unwrap().is_none());
    assert!(database.snapshot().unwrap().is_none());
}

#[test]
fn put_get_delete_roundtrip() {
    let t = TestDir::new("roundtrip");
    let database = Database::open(&t.0).unwrap();

    let mut b = WriteBatch::new();
    b.put(&b"apple"[..], &b"red"[..], 100);
    b.put(&b"banana"[..], &b"yellow"[..], 200);
    b.put(&b"cherry"[..], &b"dark"[..], 300);
    let v1 = database.commit(&b).unwrap();
    assert_eq!(v1, 1);

    let record = database.get(b"banana").unwrap().unwrap();
    assert_eq!(record.value.to_vec().unwrap(), b"yellow");
    assert_eq!(record.ts, 200);
    assert!(database.get(b"durian").unwrap().is_none());

    // Overwrite and delete in a second commit.
    let mut b = WriteBatch::new();
    b.put(&b"banana"[..], &b"green"[..], 201);
    b.delete(&b"apple"[..]);
    let v2 = database.commit(&b).unwrap();
    assert_eq!(v2, 2);

    assert!(database.get(b"apple").unwrap().is_none());
    assert_eq!(
        database
            .get(b"banana")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        b"green"
    );
    assert_eq!(
        database
            .get(b"cherry")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        b"dark"
    );

    // Old snapshot still readable if held (snapshot isolation).
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, 2);
    assert_eq!(snapshot.iter_all().count(), 2);
}

#[test]
fn arbitrary_bytes_keys_values() {
    let t = TestDir::new("bytes");
    let database = Database::open(&t.0).unwrap();

    let keys: Vec<Vec<u8>> = vec![
        vec![], // empty key
        vec![0x00],
        vec![0x00, 0x00],
        vec![0x00, 0x01],
        vec![0x7f],
        vec![0xff],
        vec![0xff, 0xff, 0xff],
        b"utf8 key \xe4\xb8\xad\xe6\x96\x87".to_vec(),
    ];
    let mut b = WriteBatch::new();
    for (i, k) in keys.iter().enumerate() {
        let val = if i % 2 == 0 {
            vec![]
        } else {
            vec![u8::try_from(i % 256).unwrap(); i]
        };
        b.put(k.clone(), val, i as u64);
    }
    database.commit(&b).unwrap();

    let snapshot = database.snapshot().unwrap().unwrap();
    for (i, k) in keys.iter().enumerate() {
        let record = snapshot.get(k).unwrap().unwrap();
        assert_eq!(record.ts, i as u64);
    }

    // Scan must return byte-lexicographic order.
    let all: Vec<Vec<u8>> = snapshot.iter_all().map(|r| r.unwrap().key).collect();
    let mut sorted = keys;
    sorted.sort();
    assert_eq!(all, sorted);
}

#[test]
fn range_scan_bounds() {
    let t = TestDir::new("range");
    let database = Database::open(&t.0).unwrap();
    let mut b = WriteBatch::new();
    for i in 0..100u32 {
        b.put(
            format!("k{i:03}").into_bytes(),
            i.to_string().into_bytes(),
            0,
        );
    }
    database.commit(&b).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();

    // [from, to): inclusive start, exclusive end.
    let got: Vec<Vec<u8>> = snapshot
        .range(Some(b"k010"), Some(b"k015"))
        .map(|r| r.unwrap().key)
        .collect();
    assert_eq!(
        got,
        vec![
            b"k010".to_vec(),
            b"k011".to_vec(),
            b"k012".to_vec(),
            b"k013".to_vec(),
            b"k014".to_vec()
        ]
    );

    // from between keys, to past the end, unbounded sides.
    assert_eq!(snapshot.range(Some(b"k0985"), None).count(), 1); // only k099
    assert_eq!(snapshot.range(None, Some(b"k002")).count(), 2);
    assert_eq!(snapshot.range(None, None).count(), 100);
    assert_eq!(snapshot.range(Some(b"zzz"), None).count(), 0);
    assert_eq!(snapshot.range(None, Some(b"a")).count(), 0);
}

#[test]
fn occ_commit_at() {
    let t = TestDir::new("occ");
    let database = Database::open(&t.0).unwrap();

    // Empty database: base must be None.
    let mut b = WriteBatch::new();
    b.put(&b"x"[..], &b"1"[..], 0);
    assert!(matches!(
        database.commit_at(&b, Some(7)),
        Err(Error::Conflict { .. })
    ));
    let v1 = database.commit_at(&b, None).unwrap();

    // Stale base rejected, current base accepted.
    let mut b2 = WriteBatch::new();
    b2.put(&b"x"[..], &b"2"[..], 1);
    assert!(matches!(
        database.commit_at(&b2, None),
        Err(Error::Conflict { .. })
    ));
    let v2 = database.commit_at(&b2, Some(v1)).unwrap();
    assert_eq!(
        database.get(b"x").unwrap().unwrap().value.to_vec().unwrap(),
        b"2"
    );
    assert!(v2 > v1);
}

#[test]
fn empty_batch_and_empty_snapshot() {
    let t = TestDir::new("emptysnap");
    let database = Database::open(&t.0).unwrap();

    // Deleting from an empty database produces a valid empty snapshot.
    let mut b = WriteBatch::new();
    b.delete(&b"ghost"[..]);
    let v = database.commit(&b).unwrap();
    assert_eq!(v, 1);
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.iter_all().count(), 0); // one raw tombstone, zero live
    assert!(snapshot.get(b"anything").unwrap().is_none());
}

/// Every Options field clamps to a usable range so a hostile/careless config
/// can't crash or livelock the engine (M2/T5). The engine opens and commits
/// under each extreme; grace is deliberately NOT lower-clamped (P02).
#[test]
fn options_clamp_to_usable_ranges() {
    use ashdb::Options;
    use std::time::Duration;

    let extremes = [
        Options {
            keep_versions: 0,
            ..Options::default()
        },
        Options {
            max_runs: 0,
            ..Options::default()
        },
        Options {
            merge_size_ratio: 0,
            ..Options::default()
        },
        Options {
            vlog_block_bytes: 0,
            ..Options::default()
        },
        Options {
            vlog_block_bytes: u32::MAX,
            ..Options::default()
        },
        Options {
            extent_threshold_bytes: 0,
            ..Options::default()
        },
        // A tiny cap must be lifted above the extent threshold so a value
        // never triggers one-byte-per-vlog rolls.
        Options {
            vlog_cap_bytes: 1,
            extent_threshold_bytes: 8 << 10,
            ..Options::default()
        },
        Options {
            block_target_bytes: 0,
            ..Options::default()
        },
        // grace 0 is allowed (disables liveness protection) and must open.
        Options {
            garbage_collection_grace: Duration::from_secs(0),
            ..Options::default()
        },
    ];
    for (i, options) in extremes.into_iter().enumerate() {
        let t = TestDir::new(&format!("opt-clamp-{i}"));
        let database = Database::open_with(&t.0, options).unwrap();
        let mut batch = WriteBatch::new();
        // A value large enough to externalize under any clamped threshold.
        batch.put(format!("k{i}").into_bytes(), vec![b'v'; 300 << 10], 0);
        database.commit(&batch).unwrap();
        assert_eq!(
            database
                .get(format!("k{i}").as_bytes())
                .unwrap()
                .unwrap()
                .value
                .len(),
            (300 << 10) as u64
        );
    }
}
