//! Randomized differential test: ashdb vs `BTreeMap` across many commits,
//! then full-scan and random range-scan equivalence.

mod common;

use std::collections::BTreeMap;

use ashdb::{Database, Options, WriteBatch};
use common::{Lcg, TestDir};

fn check_equiv(database: &Database, model: &BTreeMap<Vec<u8>, (Vec<u8>, u64)>) {
    let snapshot = database.snapshot().unwrap().unwrap();

    let got: Vec<_> = snapshot
        .iter_all()
        .map(|r| {
            let r = r.unwrap();
            (r.key, (r.value.to_vec().unwrap(), r.ts))
        })
        .collect();
    let want: Vec<_> = model.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
    assert_eq!(got, want, "full scan diverged from model");
}

#[test]
fn random_ops_match_model() {
    let t = TestDir::new("model");
    // Small blocks so a few thousand records exercise many blocks.
    let database = Database::open_with(
        &t.0,
        Options {
            block_target_bytes: 4 << 10,
            ..Options::default()
        },
    )
    .unwrap();
    let mut model: BTreeMap<Vec<u8>, (Vec<u8>, u64)> = BTreeMap::new();
    let mut rng = Lcg(42);

    for round in 0..10 {
        let mut batch = WriteBatch::new();
        for _ in 0..300 {
            let key = rng.bytes(24);
            if rng.next() % 5 == 0 {
                batch.delete(key.clone());
                model.remove(&key);
            } else {
                let value = rng.bytes(100);
                let ts = rng.next() % 1_000_000;
                batch.put(key.clone(), value.clone(), ts);
                model.insert(key, (value, ts));
            }
        }
        let v = database.commit(&batch).unwrap();
        assert_eq!(v, round + 1);
        check_equiv(&database, &model);
    }

    // Random range queries against the model.
    let snapshot = database.snapshot().unwrap().unwrap();
    for _ in 0..50 {
        let mut a = rng.bytes(24);
        let mut b = rng.bytes(24);
        if a > b {
            std::mem::swap(&mut a, &mut b);
        }
        let got: Vec<_> = snapshot
            .range(Some(&a), Some(&b))
            .map(|r| r.unwrap().key)
            .collect();
        let want: Vec<_> = model
            .range::<[u8], _>((
                std::ops::Bound::Included(a.as_slice()),
                std::ops::Bound::Excluded(b.as_slice()),
            ))
            .map(|(k, _)| k.clone())
            .collect();
        assert_eq!(got, want, "range [{a:?}, {b:?}) diverged");
    }

    // Point gets for present and absent keys.
    for _ in 0..200 {
        let key = rng.bytes(24);
        assert_eq!(
            snapshot
                .get(&key)
                .unwrap()
                .map(|r| (r.value.to_vec().unwrap(), r.ts)),
            model.get(&key).cloned()
        );
    }
}

#[test]
fn megabyte_scale_multi_block() {
    let t = TestDir::new("mb");
    let database = Database::open(&t.0).unwrap(); // default 64KB blocks
    let mut rng = Lcg(7);

    // ~3000 records x ~1KB values ≈ 3MB — the MVP's stated working size.
    let mut batch = WriteBatch::new();
    let mut model = BTreeMap::new();
    for i in 0..3000u32 {
        let key = format!("user/{:08x}/{i:04}", rng.next() & 0xffff_ffff).into_bytes();
        let value =
            vec![u8::try_from(i % 251).unwrap(); 1000 + usize::try_from(rng.next() % 100).unwrap()];
        batch.put(key.clone(), value.clone(), u64::from(i));
        model.insert(key, (value, u64::from(i)));
    }
    database.commit(&batch).unwrap();

    let snapshot = database.snapshot().unwrap().unwrap();
    assert!(
        snapshot.block_count() > 10,
        "expected many blocks, got {}",
        snapshot.block_count()
    );
    check_equiv(&database, &model);
}
