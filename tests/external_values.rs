//! External values (DESIGN.md §10): large values live in vlog files, the
//! record holds a descriptor, and every guarantee the engine makes for
//! inline values must hold identically for them — atomic commit, snapshot
//! isolation, group validation, gc by referenced-set, crash safety.

mod common;

use std::fs;
use std::io::{Cursor, Read};
use std::time::Duration;

use ashdb::{Database, Error, Options, WriteBatch};
use common::{Lcg, TestDir};

fn small_options() -> Options {
    // Thresholds shrunk so tests exercise externalization without moving
    // gigabytes: values >= 4KB externalize, vlogs roll at 64KB.
    Options {
        extent_threshold_bytes: 4 << 10,
        vlog_cap_bytes: 64 << 10,
        vlog_block_bytes: 4 << 10,
        ..Options::default()
    }
}

fn pseudo_random_bytes(seed: u64, length: usize) -> Vec<u8> {
    let mut rng = Lcg(seed);
    (0..length)
        .map(|_| u8::try_from((rng.next() >> 32) & 0xff).unwrap())
        .collect()
}

#[test]
fn large_values_roundtrip_through_vlogs() {
    let t = TestDir::new("external-roundtrip");
    let database = Database::open_with(&t.0, small_options()).unwrap();

    let small = b"inline".to_vec();
    let medium = pseudo_random_bytes(1, 10 << 10); // one vlog, one span
    let large = pseudo_random_bytes(2, 200 << 10); // spans several vlogs

    let mut batch = WriteBatch::new();
    batch.put(&b"small"[..], small.clone(), 1);
    batch.put(&b"medium"[..], medium.clone(), 2);
    batch.put(&b"large"[..], large.clone(), 3);
    database.commit(&batch).unwrap();

    let snapshot = database.snapshot().unwrap().unwrap();
    let small_record = snapshot.get(b"small").unwrap().unwrap();
    assert!(!small_record.value.is_external());
    assert_eq!(small_record.value.to_vec().unwrap(), small);

    for (key, expected) in [(&b"medium"[..], &medium), (&b"large"[..], &large)] {
        let record = snapshot.get(key).unwrap().unwrap();
        assert!(record.value.is_external(), "{key:?} should externalize");
        assert_eq!(record.value.len(), expected.len() as u64);
        assert_eq!(&record.value.to_vec().unwrap(), expected);

        // Streaming yields the same bytes.
        let mut streamed = Vec::new();
        record.value.reader().read_to_end(&mut streamed).unwrap();
        assert_eq!(&streamed, expected);

        // Random access, including ranges that cross span boundaries.
        for (offset, len) in [
            (0usize, 1usize),
            (100, 1000),
            (expected.len() / 2, 4096),
            (expected.len() - 7, 7),
        ] {
            let mut buffer = vec![0u8; len];
            record.value.read_at(&mut buffer, offset as u64).unwrap();
            assert_eq!(
                &buffer,
                &expected[offset..offset + len],
                "at {offset}+{len}"
            );
        }
        let mut past_end = vec![0u8; 8];
        assert!(record
            .value
            .read_at(&mut past_end, expected.len() as u64 - 4)
            .is_err());
    }

    // Scans yield handles without materializing.
    let keys: Vec<Vec<u8>> = snapshot.iter_all().map(|r| r.unwrap().key).collect();
    assert_eq!(
        keys,
        vec![b"large".to_vec(), b"medium".to_vec(), b"small".to_vec()]
    );
}

#[test]
fn staged_values_stream_without_materializing() {
    let t = TestDir::new("external-staged");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let content = pseudo_random_bytes(7, 150 << 10);

    let staged = database
        .stage_value(&mut Cursor::new(content.clone()))
        .unwrap();
    assert_eq!(staged.len(), content.len() as u64);
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"streamed"[..], staged, 42);
    database.commit(&batch).unwrap();

    let record = database.get(b"streamed").unwrap().unwrap();
    assert_eq!(record.ts, 42);
    assert_eq!(record.value.to_vec().unwrap(), content);

    // A handle outlives its iteration and still reads (pins its vlogs).
    let held = {
        let snapshot = database.snapshot().unwrap().unwrap();
        snapshot.get(b"streamed").unwrap().unwrap().value
    };
    assert_eq!(held.to_vec().unwrap(), content);
}

#[test]
fn merges_move_descriptors_and_preserve_bytes() {
    let t = TestDir::new("external-merge");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 2,
            ..small_options()
        },
    )
    .unwrap();

    let big = pseudo_random_bytes(11, 100 << 10);
    let mut batch = WriteBatch::new();
    batch.put(&b"big"[..], big.clone(), 0);
    database.commit(&batch).unwrap();

    // A stream of small commits forces merges; the external value must
    // survive every descriptor move unchanged.
    for i in 0..10u32 {
        let mut batch = WriteBatch::new();
        batch.put(format!("k{i:02}").into_bytes(), vec![b'v'; 16], 0);
        database.commit(&batch).unwrap();
        let record = database.get(b"big").unwrap().unwrap();
        assert_eq!(record.value.len(), big.len() as u64, "commit {i}");
    }
    assert_eq!(
        database
            .get(b"big")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        big
    );

    // Full compaction likewise preserves it.
    database.compact().unwrap();
    assert_eq!(
        database
            .get(b"big")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        big
    );
    assert_eq!(database.snapshot().unwrap().unwrap().runs(), 1);
}

#[test]
fn vlog_garbage_collection_respects_references() {
    let t = TestDir::new("external-gc");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..small_options()
        },
    )
    .unwrap();

    let first = pseudo_random_bytes(21, 20 << 10);
    let second = pseudo_random_bytes(22, 20 << 10);
    let mut batch = WriteBatch::new();
    batch.put(&b"key"[..], first, 0);
    database.commit(&batch).unwrap();
    let mut batch = WriteBatch::new();
    batch.put(&b"key"[..], second.clone(), 1);
    database.commit(&batch).unwrap();
    database.compact().unwrap(); // only the second value survives

    let vlogs_before = fs::read_dir(t.0.join("vlog")).unwrap().count();
    assert!(vlogs_before >= 2);
    let report = database.garbage_collect().unwrap();
    assert!(
        report.removed_vlogs >= 1,
        "superseded vlog must be collected"
    );
    // The live value is intact and its vlog was NOT collected.
    assert_eq!(
        database
            .get(b"key")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        second
    );
    assert!(fs::read_dir(t.0.join("vlog")).unwrap().count() >= 1);
}

#[test]
fn missing_or_damaged_vlog_invalidates_the_version() {
    let t = TestDir::new("external-damage");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let mut batch = WriteBatch::new();
    batch.put(&b"a"[..], vec![b'a'; 16], 0);
    database.commit(&batch).unwrap(); // v1: inline only
    let mut batch = WriteBatch::new();
    batch.put(&b"b"[..], pseudo_random_bytes(31, 20 << 10), 0);
    database.commit(&batch).unwrap(); // v2: references a vlog

    let vlog_path = fs::read_dir(t.0.join("vlog"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .next()
        .unwrap();
    let bytes = fs::read(&vlog_path).unwrap();

    // Missing vlog: the whole version is invalid, recovery falls back.
    common::remove_file(&vlog_path);
    let fresh = Database::open_with(&t.0, small_options()).unwrap();
    let snapshot = fresh.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, 1);
    assert!(snapshot.get(b"b").unwrap().is_none());

    // Truncated vlog: same verdict (group atomicity).
    common::write_file(&vlog_path, &bytes[..bytes.len() / 2]);
    let fresh = Database::open_with(&t.0, small_options()).unwrap();
    assert_eq!(fresh.snapshot().unwrap().unwrap().version, 1);

    // Restored: v2 valid again.
    common::write_file(&vlog_path, &bytes);
    let fresh = Database::open_with(&t.0, small_options()).unwrap();
    assert_eq!(fresh.snapshot().unwrap().unwrap().version, 2);

    // Bit-flip inside the data region: opens, but reads report Corrupt.
    let mut flipped = bytes;
    flipped[20] ^= 0x01;
    common::write_file(&vlog_path, &flipped);
    let fresh = Database::open_with(&t.0, small_options()).unwrap();
    let record = fresh.get(b"b").unwrap().unwrap();
    assert!(matches!(record.value.to_vec(), Err(Error::Corrupt(_))));
}

#[test]
fn consolidation_bounds_vlog_population() {
    // §10e: small/sparse vlogs are rewritten during merges, so the vlog
    // population stays proportional to live external data instead of
    // growing with the number of commits.
    let t = TestDir::new("external-consolidate");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 3,
            ..small_options()
        },
    )
    .unwrap();

    // Many commits, each with one externalized value; each starts its own
    // staging vlog cycle, so naive behavior would leave ~one vlog per
    // commit forever.
    for i in 0..40u32 {
        let mut batch = WriteBatch::new();
        batch.put(
            format!("key{i:03}").into_bytes(),
            pseudo_random_bytes(100 + u64::from(i), 6 << 10),
            u64::from(i),
        );
        database.commit(&batch).unwrap();
    }

    let snapshot = database.snapshot().unwrap().unwrap();
    let referenced = snapshot.referenced_vlog_count() as u64;
    let live_bytes = snapshot.external_live_bytes();
    let cap = small_options().vlog_cap_bytes;
    let floor = live_bytes.div_ceil(cap).max(1);
    // The design's invariant: referenced vlogs stay within a small constant
    // of the mathematical floor (live bytes / cap), instead of growing with
    // the commit count (40 here).
    assert!(
        referenced <= floor * 4,
        "referenced vlogs {referenced} exceed 4x the floor {floor} \
         (live {live_bytes} bytes, cap {cap})"
    );
    drop(snapshot);

    // All values still readable and correct.
    for i in 0..40u32 {
        let expected = pseudo_random_bytes(100 + u64::from(i), 6 << 10);
        let record = database
            .get(format!("key{i:03}").as_bytes())
            .unwrap()
            .unwrap();
        assert_eq!(record.value.to_vec().unwrap(), expected, "key{i:03}");
    }
}

#[test]
fn expired_staged_value_fails_terminally() {
    // Round-1 impl review: a staged value whose vlog was gc'd must fail with
    // the terminal StagedValueExpired — never a Conflict, which would retry
    // a dead descriptor up to max_commit_retries, publishing an invalid
    // version each time.
    let t = TestDir::new("external-expired");
    let database = Database::open_with(
        &t.0,
        Options {
            garbage_collection_grace: Duration::from_secs(0),
            ..small_options()
        },
    )
    .unwrap();
    // A committed value first, so gc has a valid version to work against.
    let mut batch = WriteBatch::new();
    batch.put(&b"anchor"[..], vec![b'a'; 32], 0);
    database.commit(&batch).unwrap();

    let staged = database
        .stage_value(&mut Cursor::new(pseudo_random_bytes(51, 8 << 10)))
        .unwrap();
    // gc reaps the sealed-but-unreferenced staging vlog (grace 0).
    database.garbage_collect().unwrap();

    let mut batch = WriteBatch::new();
    batch.put_staged(&b"doomed"[..], staged, 0);
    let outcome = database.commit(&batch);
    assert!(
        matches!(outcome, Err(Error::StagedValueExpired)),
        "expected StagedValueExpired, got {outcome:?}"
    );
    // The database is untouched and still usable.
    assert_eq!(
        database
            .get(b"anchor")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        vec![b'a'; 32]
    );
    assert!(database.get(b"doomed").unwrap().is_none());
}

#[test]
fn compaction_reclaims_dead_vlog_space() {
    // Round-1 impl review: full compaction must rewrite live external values
    // into fresh vlogs, so bytes of overwritten values are actually
    // reclaimed instead of living forever inside a referenced vlog.
    let t = TestDir::new("external-reclaim");
    let database = Database::open_with(
        &t.0,
        Options {
            keep_versions: 1,
            garbage_collection_grace: Duration::from_secs(0),
            ..small_options()
        },
    )
    .unwrap();

    // Overwrite the same key many times: each version's bytes land in vlogs.
    for round in 0..8u64 {
        let mut batch = WriteBatch::new();
        batch.put(
            &b"key"[..],
            pseudo_random_bytes(60 + round, 20 << 10),
            round,
        );
        database.commit(&batch).unwrap();
    }
    let final_value = pseudo_random_bytes(60 + 7, 20 << 10);

    database.compact().unwrap();
    database.garbage_collect().unwrap();

    // Only the live value's bytes remain on disk (plus format overhead).
    let vlog_bytes: u64 = fs::read_dir(t.0.join("vlog"))
        .unwrap()
        .map(|entry| entry.unwrap().metadata().unwrap().len())
        .sum();
    assert!(
        vlog_bytes < 3 * (20 << 10),
        "dead vlog space not reclaimed: {vlog_bytes} bytes for one 20KB value"
    );
    assert_eq!(
        database
            .get(b"key")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        final_value
    );
}

#[test]
fn file_names_are_never_reused_after_collection() {
    // Round-2 impl review [critical]: a gc'd staging vlog's NAME must never
    // be handed out again — a long-lived descriptor still records it, and a
    // new file at that path would serve different bytes under an acked
    // commit. Existence checks cannot distinguish identity; unique naming
    // must.
    let t = TestDir::new("external-name-reuse");
    let options = Options {
        garbage_collection_grace: Duration::from_secs(0),
        ..small_options()
    };
    let first_handle = Database::open_with(&t.0, options.clone()).unwrap();
    let mut batch = WriteBatch::new();
    batch.put(&b"anchor"[..], vec![b'a'; 32], 0);
    first_handle.commit(&batch).unwrap();

    let doomed_content = pseudo_random_bytes(71, 8 << 10);
    let staged = first_handle
        .stage_value(&mut Cursor::new(doomed_content))
        .unwrap();
    first_handle.garbage_collect().unwrap(); // reaps the staging vlog

    // A second handle in the SAME process writes its own value; its file
    // names must not collide with the reaped one.
    let second_handle = Database::open_with(&t.0, options).unwrap();
    let other_content = pseudo_random_bytes(72, 8 << 10);
    let mut batch = WriteBatch::new();
    batch.put(&b"other"[..], other_content.clone(), 0);
    second_handle.commit(&batch).unwrap();

    // The stale staged value must be rejected, NOT silently resolved to the
    // second handle's bytes.
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"stale"[..], staged, 0);
    assert!(
        matches!(first_handle.commit(&batch), Err(Error::StagedValueExpired)),
        "stale staged value must expire, never alias another value"
    );
    assert_eq!(
        second_handle
            .get(b"other")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        other_content
    );
}

#[test]
fn aliased_staged_value_commits_cleanly() {
    // Round-2 impl review: one StagedValue used for two keys must commit —
    // live_bytes is a consolidation hint, not an invariant, so double
    // counting must not invalidate the version.
    let t = TestDir::new("external-alias");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let content = pseudo_random_bytes(81, 12 << 10);
    let staged = database
        .stage_value(&mut Cursor::new(content.clone()))
        .unwrap();
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"first"[..], staged.clone(), 0);
    batch.put_staged(&b"second"[..], staged, 0);
    database.commit(&batch).unwrap();

    for key in [&b"first"[..], &b"second"[..]] {
        assert_eq!(
            database.get(key).unwrap().unwrap().value.to_vec().unwrap(),
            content
        );
    }
    // And it survives a full compaction (which rewrites both copies).
    database.compact().unwrap();
    for key in [&b"first"[..], &b"second"[..]] {
        assert_eq!(
            database.get(key).unwrap().unwrap().value.to_vec().unwrap(),
            content
        );
    }
}

#[test]
fn consolidation_coalesces_spans_across_copy_chunks() {
    // Round-3 impl review: the copy loop moves 256KB at a time, so a value
    // whose span exceeds that MUST still be recorded as one span — this is
    // the shape the earlier test could not reach (its vlog cap was smaller
    // than one copy chunk, so multi-chunk copies never happened).
    let t = TestDir::new("external-coalesce");
    let database = Database::open_with(
        &t.0,
        Options {
            // Cap far above the 256KB copy buffer: one span spans many chunks.
            extent_threshold_bytes: 4 << 10,
            vlog_cap_bytes: 8 << 20,
            vlog_block_bytes: 64 << 10,
            ..Options::default()
        },
    )
    .unwrap();
    let content = pseudo_random_bytes(91, 3 << 20); // 3MB = 12 copy chunks
    let mut batch = WriteBatch::new();
    batch.put(&b"k"[..], content.clone(), 0);
    database.commit(&batch).unwrap();
    let before = database.snapshot().unwrap().unwrap().total_bytes();

    // Compaction rewrites the value through the consolidation path twice.
    database.compact().unwrap();
    let after_first = database.snapshot().unwrap().unwrap().total_bytes();
    database.compact().unwrap();
    let after_second = database.snapshot().unwrap().unwrap().total_bytes();

    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        content
    );
    // One span in, one span out: the descriptor (and thus the segment) must
    // not grow with total_len / copy_buffer.
    assert!(
        after_first <= before + 64 && after_second <= before + 64,
        "descriptor fragmented across consolidation: {before} -> {after_first} -> {after_second}"
    );
}

#[test]
fn unsealed_staged_vlog_is_rejected_not_published() {
    // Round-5 impl review: a StagedValue whose vlog was never sealed (its
    // writer was dropped after a failed append) must fail terminally at the
    // pre-publish check — a manifest must never name an unopenable vlog.
    // Simulated by truncating the sealed vlog's footer away, which is what
    // an unsealed file looks like.
    let t = TestDir::new("external-unsealed");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let mut batch = WriteBatch::new();
    batch.put(&b"anchor"[..], vec![b'a'; 32], 0);
    database.commit(&batch).unwrap();

    let staged = database
        .stage_value(&mut Cursor::new(pseudo_random_bytes(101, 8 << 10)))
        .unwrap();
    // A second staged value in the same vlog, committed first, seals it.
    let sealing_value = database
        .stage_value(&mut Cursor::new(pseudo_random_bytes(102, 8 << 10)))
        .unwrap();
    let mut sealer = WriteBatch::new();
    sealer.put_staged(&b"sealer"[..], sealing_value, 0);
    database.commit(&sealer).unwrap();
    // Now damage it so it can no longer be opened (what an unsealed or
    // half-written vlog looks like to a reader).
    let vlog_path = fs::read_dir(t.0.join("vlog"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .next()
        .unwrap();
    let bytes = fs::read(&vlog_path).unwrap();
    common::write_file(&vlog_path, &bytes[..bytes.len() / 2]);

    let mut batch = WriteBatch::new();
    batch.put_staged(&b"doomed"[..], staged, 0);
    assert!(
        matches!(database.commit(&batch), Err(Error::StagedValueExpired)),
        "an unopenable staged vlog must fail terminally, never publish"
    );
    // The database is intact and the doomed key was never written.
    assert!(database.get(b"doomed").unwrap().is_none());
    assert_eq!(
        database
            .get(b"anchor")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        vec![b'a'; 32]
    );
}

/// A vlog whose footer claims a huge `n_blocks` must be rejected at open by the
/// tiling / footer-size checks — never drive a resident allocation. The B4
/// rework validates the crc list by streaming it, and reads per-block CRCs on
/// demand, so open is O(1) memory regardless of the claimed block count (F23).
#[test]
fn hostile_vlog_footer_rejected() {
    let t = TestDir::new("adv-vlog");
    let database = Database::open_with(
        &t.0,
        Options {
            extent_threshold_bytes: 4 << 10,
            vlog_cap_bytes: 64 << 10,
            vlog_block_bytes: 4 << 10,
            ..Options::default()
        },
    )
    .unwrap();
    let mut batch = WriteBatch::new();
    batch.put(&b"k"[..], vec![b'v'; 20 << 10], 0);
    database.commit(&batch).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    let manifest_path = snapshot.path.clone();
    let version = snapshot.version;
    drop(snapshot);

    let vlog_path = fs::read_dir(t.0.join("vlog"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .next()
        .unwrap();
    // Overwrite n_blocks (footer tail, first 4 bytes of the 24-byte tail) with
    // u32::MAX: the file length no longer tiles, so open must reject cheaply.
    let mut bytes = fs::read(&vlog_path).unwrap();
    let tail = bytes.len() - 24;
    bytes[tail..tail + 4].copy_from_slice(&u32::MAX.to_le_bytes());
    common::write_file(&vlog_path, &bytes);

    // The version referencing this vlog is now invalid; recovery skips it.
    let fresh = Database::open_with(
        &t.0,
        Options {
            extent_threshold_bytes: 4 << 10,
            ..Options::default()
        },
    )
    .unwrap();
    match ashdb::Snapshot::open_version(&t.0, &manifest_path, version) {
        Err(Error::Corrupt(_)) => {}
        Err(other) => panic!("hostile vlog footer not rejected as Corrupt: {other:?}"),
        Ok(_) => panic!("hostile vlog footer was accepted"),
    }
    assert!(fresh.snapshot().unwrap().is_none());
}
