//! Adversarial-input tests: hostile manifest and segment bytes must be rejected.
//!
//! PAIRING CONTRACT (gate-selftest, R3): every `#[test]` in a
//! `tests/adversarial_*.rs` file must have a one-line anti-patch in
//! `tests/fixtures/mutations/<this-file>__<test-fn>.patch` that disables the
//! guard it exercises; gate-selftest applies each patch and asserts the test
//! goes RED. Every rejection assertion below therefore checks the SPECIFIC
//! error message, so a format evolution that moves the rejection point turns
//! the test red instead of vacuous (the fate of the v1-byte predecessors of
//! these tests, audit findings F05/F06).

mod common;

use std::fs;
use std::io::Cursor;

use ashdb::{Database, Error, Options, WriteBatch};
use common::{Lcg, TestDir};

/// A complete manifest file around `payload`, current (v2) header/tail.
fn manifest_file(payload: &[u8]) -> Vec<u8> {
    let mut f = Vec::new();
    f.extend_from_slice(b"ASHDBMF1");
    f.extend_from_slice(&2u32.to_le_bytes()); // MANIFEST_VERSION = 2
    f.extend_from_slice(&0u32.to_le_bytes());
    f.extend_from_slice(payload);
    f.extend_from_slice(&ashdb::checksum::crc32_ieee(payload).to_le_bytes());
    f.extend_from_slice(b"ASHDBMFE");
    f
}

/// One v2 run entry (short paths only: single-byte varints).
fn run_entry(path: &[u8], vlog_entries: &[(&[u8], u64)]) -> Vec<u8> {
    let mut e = Vec::new();
    e.push(u8::try_from(path.len()).unwrap());
    e.extend_from_slice(path);
    e.extend_from_slice(&100u64.to_le_bytes()); // file_len
    e.extend_from_slice(&1u64.to_le_bytes()); // record_count
    e.push(0); // no bounds
    ashdb::varint::encode_u64(vlog_entries.len() as u64, &mut e);
    for (vlog_path, live) in vlog_entries {
        ashdb::varint::encode_u64(vlog_path.len() as u64, &mut e);
        e.extend_from_slice(vlog_path);
        ashdb::varint::encode_u64(*live, &mut e);
    }
    e
}

fn payload_of(entries: &[Vec<u8>]) -> Vec<u8> {
    let mut p = Vec::new();
    p.extend_from_slice(&u32::try_from(entries.len()).unwrap().to_le_bytes());
    for e in entries {
        p.extend_from_slice(e);
    }
    p
}

/// Expect Corrupt whose message contains `needle` — the anti-vacuity rule.
fn assert_corrupt_containing(result: ashdb::Result<ashdb::Snapshot>, needle: &str, what: &str) {
    match result {
        Err(Error::Corrupt(message)) => assert!(
            message.contains(needle),
            "{what}: rejected for the wrong reason: {message:?} (wanted {needle:?})"
        ),
        Err(other) => panic!("{what}: not rejected as Corrupt: {other:?}"),
        Ok(_) => panic!("{what}: hostile bytes were accepted"),
    }
}

fn write_version(dir: &std::path::Path, n: u64, bytes: &[u8]) -> std::path::PathBuf {
    let path = dir.join(format!("db.v{n:012}"));
    common::write_file(&path, bytes);
    path
}

/// Escaping run/vlog paths in a CRC-valid current-format manifest are
/// rejected at path validation, by name.
#[test]
fn hostile_manifest_paths_rejected() {
    let t = TestDir::new("adv-paths");
    let cases: &[(&str, Vec<u8>, &str)] = &[
        (
            "run path traversal",
            payload_of(&[run_entry(b"../../etc/passwd", &[])]),
            "escapes directory",
        ),
        (
            "absolute run path",
            payload_of(&[run_entry(b"/etc/passwd", &[])]),
            "empty or absolute",
        ),
        (
            "vlog path traversal",
            payload_of(&[run_entry(
                b"segment/8.0.segment",
                &[(b"../../etc/shadow", 1)],
            )]),
            "escapes directory",
        ),
    ];
    for (i, (what, payload, needle)) in cases.iter().enumerate() {
        let path = write_version(&t.0, (i + 1) as u64, &manifest_file(payload));
        assert_corrupt_containing(
            ashdb::Snapshot::open_version(&t.0, &path, (i + 1) as u64),
            needle,
            what,
        );
    }
}

/// Hostile run/vlog counts must fail the size-derived bound before any
/// count-driven preallocation.
#[test]
fn hostile_manifest_counts_rejected() {
    let t = TestDir::new("adv-counts");
    let mut huge_runs = Vec::new();
    huge_runs.extend_from_slice(&u32::MAX.to_le_bytes());
    huge_runs.extend_from_slice(&[0u8; 8]);
    let path = write_version(&t.0, 1, &manifest_file(&huge_runs));
    assert_corrupt_containing(
        ashdb::Snapshot::open_version(&t.0, &path, 1),
        "n_runs exceeds manifest size",
        "hostile n_runs",
    );

    let mut entry = Vec::new();
    entry.push(1u8); // path len
    entry.push(b'x');
    entry.extend_from_slice(&100u64.to_le_bytes());
    entry.extend_from_slice(&1u64.to_le_bytes());
    entry.push(0); // no bounds
    ashdb::varint::encode_u64(u64::MAX, &mut entry); // hostile vlog_count
    let path = write_version(&t.0, 2, &manifest_file(&payload_of(&[entry])));
    assert_corrupt_containing(
        ashdb::Snapshot::open_version(&t.0, &path, 2),
        "vlog reference count exceeds manifest",
        "hostile vlog_count",
    );
}

/// Every payload byte must be accounted for: trailing garbage is corruption.
#[test]
fn hostile_manifest_trailing_rejected() {
    let t = TestDir::new("adv-trailing");
    let mut payload = payload_of(&[run_entry(b"segment/1.0.segment", &[])]);
    payload.extend_from_slice(b"EXTRA");
    let path = write_version(&t.0, 1, &manifest_file(&payload));
    assert_corrupt_containing(
        ashdb::Snapshot::open_version(&t.0, &path, 1),
        "trailing bytes in manifest",
        "trailing garbage",
    );
}

/// Stale format versions are rejected at the version field, by name
/// (no compatibility layers: a v1 manifest is corruption, DESIGN.md §8).
#[test]
fn hostile_manifest_version_rejected() {
    let t = TestDir::new("adv-version");
    let mut f = Vec::new();
    f.extend_from_slice(b"ASHDBMF1");
    f.extend_from_slice(&1u32.to_le_bytes()); // stale version
    f.extend_from_slice(&0u32.to_le_bytes());
    let payload = payload_of(&[run_entry(b"segment/1.0.segment", &[])]);
    f.extend_from_slice(&payload);
    f.extend_from_slice(&ashdb::checksum::crc32_ieee(&payload).to_le_bytes());
    f.extend_from_slice(b"ASHDBMFE");
    let path = write_version(&t.0, 1, &f);
    assert_corrupt_containing(
        ashdb::Snapshot::open_version(&t.0, &path, 1),
        "unsupported manifest version",
        "stale manifest version",
    );
}

/// A real segment whose index region claims `n_blocks` = `u32::MAX` (index CRC
/// recomputed, file length unchanged, so the group check and index CRC both
/// pass) must be rejected by the count bound BEFORE preallocation — this is
/// the reachable-through-`Segment::open` replacement for the phase-one
/// crafted file that the manifest magic check had silently orphaned (F06).
#[test]
fn hostile_segment_index_count_rejected() {
    let t = TestDir::new("adv-segment");
    let database = Database::open(&t.0).unwrap();
    let mut batch = WriteBatch::new();
    for i in 0..50u32 {
        batch.put(format!("k{i:03}").into_bytes(), vec![b'v'; 100], 0);
    }
    database.commit(&batch).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    let manifest_path = snapshot.path.clone();
    let version = snapshot.version;
    let segment_path = snapshot.run_paths(database.directory()).remove(0);
    drop(snapshot);

    let mut bytes = fs::read(&segment_path).unwrap();
    let len = bytes.len();
    let tail = len - 24;
    let index_offset = usize::try_from(u64::from_le_bytes(
        bytes[tail..tail + 8].try_into().unwrap(),
    ))
    .unwrap();
    let index_len = u32::from_le_bytes(bytes[tail + 8..tail + 12].try_into().unwrap()) as usize;
    bytes[index_offset..index_offset + 4].copy_from_slice(&u32::MAX.to_le_bytes());
    let new_crc = ashdb::checksum::crc32_ieee(&bytes[index_offset..index_offset + index_len]);
    bytes[tail + 12..tail + 16].copy_from_slice(&new_crc.to_le_bytes());
    common::write_file(&segment_path, &bytes);

    match ashdb::Snapshot::open_version(&t.0, &manifest_path, version) {
        Err(Error::Corrupt(message)) => assert!(
            message.contains("n_blocks exceeds index size"),
            "rejected for the wrong reason: {message:?}"
        ),
        Err(other) => panic!("hostile segment index not rejected as Corrupt: {other:?}"),
        Ok(_) => panic!("hostile segment index was accepted"),
    }
    // Recovery on a fresh handle skips the poisoned version without OOM.
    let fresh = Database::open(&t.0).unwrap();
    assert!(fresh.snapshot().unwrap().is_none());
}

/// `stage_value` across a vlog-cap boundary that falls BETWEEN 256KB copy
/// chunks: the roll-and-continue path (seal mid-value, reset span offsets,
/// keep streaming into a fresh vlog) must produce a descriptor whose spans
/// stitch back to the exact bytes (F30 — the audited blind spot: no prior
/// test both exceeded one copy chunk and crossed the cap).
#[test]
fn staged_value_crossing_vlog_cap_between_chunks_roundtrips() {
    let t = TestDir::new("adv-multivlog");
    let database = Database::open_with(
        &t.0,
        Options {
            extent_threshold_bytes: 4 << 10,
            vlog_cap_bytes: 384 << 10, // crossed between chunk 2 and 3
            vlog_block_bytes: 4 << 10,
            ..Options::default()
        },
    )
    .unwrap();

    let mut rng = Lcg(7);
    let content: Vec<u8> = (0..700 << 10)
        .map(|_| u8::try_from((rng.next() >> 32) & 0xff).unwrap())
        .collect();
    let staged = database
        .stage_value(&mut Cursor::new(content.clone()))
        .unwrap();
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"spanning"[..], staged, 1);
    database.commit(&batch).unwrap();

    let vlog_files = fs::read_dir(t.0.join("vlog")).unwrap().count();
    assert!(
        vlog_files >= 2,
        "value never crossed into a second vlog (files: {vlog_files}) — cap/chunk \
         geometry no longer exercises the roll path"
    );

    let record = database.get(b"spanning").unwrap().unwrap();
    assert!(record.value.is_external());
    assert_eq!(record.value.len(), content.len() as u64);
    assert_eq!(record.value.to_vec().unwrap(), content);
    // Random access stitching across the roll boundary (512KB).
    let boundary: usize = 512 << 10;
    let mut across = vec![0u8; 200];
    record
        .value
        .read_at(&mut across, (boundary - 100) as u64)
        .unwrap();
    assert_eq!(&across[..], &content[boundary - 100..boundary + 100]);
}

/// The merge-pair policy itself (DESIGN.md §4b): with runs newest-first
/// [2KB, ~190KB, ~220KB] and a budget overrun, size-tiered similar-pair
/// selection merges the two large neighbours (the small newcomer is not
/// within ratio of anything), while the FORBIDDEN cheapest-pair policy would
/// merge [2KB+190KB] and leave the base run untouched — so the assertions
/// below distinguish the policies by observable outcome (F07: the previous
/// test held under both).
#[test]
fn merge_policy_picks_newest_similar_pair_not_cheapest() {
    let t = TestDir::new("adv-policy");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 2,
            ..Options::default()
        },
    )
    .unwrap();

    // Base run A ≈ 220KB (compacted to a single run).
    let mut batch = WriteBatch::new();
    for i in 0..2000u32 {
        batch.put(format!("a{i:05}").into_bytes(), vec![b'x'; 80], 0);
    }
    database.commit(&batch).unwrap();
    database.compact().unwrap();
    let base_path = database
        .snapshot()
        .unwrap()
        .unwrap()
        .run_paths(database.directory())
        .remove(0);

    // Run B ≈ 190KB: similar to A (within ratio 3), dissimilar to a tiny L0.
    let mut batch = WriteBatch::new();
    for i in 0..1750u32 {
        batch.put(format!("b{i:05}").into_bytes(), vec![b'y'; 80], 0);
    }
    database.commit(&batch).unwrap();

    // Tiny commit C overruns the budget: the merge must pick (B, A) — the
    // newest similar pair — absorbing the base run into a fresh larger run.
    let mut batch = WriteBatch::new();
    batch.put(&b"c"[..], &b"v"[..], 0);
    database.commit(&batch).unwrap();

    let snapshot = database.snapshot().unwrap().unwrap();
    assert!(snapshot.runs() <= 2, "run budget violated");
    assert!(
        !snapshot
            .run_paths(database.directory())
            .contains(&base_path),
        "base run survived: the merge picked the cheapest pair (forbidden \
         policy, proven O(db) write amplification) instead of the newest \
         size-similar pair"
    );
    assert_eq!(snapshot.iter_all().count(), 2000 + 1750 + 1);
}
