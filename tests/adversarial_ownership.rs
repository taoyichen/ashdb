//! Adversarial staging-ownership and error-taxonomy tests.
//! Pairing contract: see `tests/adversarial_format.rs` header.

mod common;

use std::fs;
use std::io::{Cursor, Read};
use std::panic::{catch_unwind, AssertUnwindSafe};

use ashdb::{Database, Error, Options, WriteBatch};
use common::{Lcg, TestDir};

/// A reader that panics on first read — poisons the staging mutex when
/// `stage_value` unwinds while holding the guard.
struct PanicReader;
impl Read for PanicReader {
    fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
        panic!("reader panic mid-stage");
    }
}

fn small_options() -> Options {
    Options {
        extent_threshold_bytes: 4 << 10,
        vlog_cap_bytes: 64 << 10,
        vlog_block_bytes: 4 << 10,
        ..Options::default()
    }
}

fn random_bytes(seed: u64, len: usize) -> Vec<u8> {
    let mut rng = Lcg(seed);
    (0..len)
        .map(|_| u8::try_from((rng.next() >> 32) & 0xff).unwrap())
        .collect()
}

/// A `StagedValue` is bound to the handle that produced it: committing it
/// through a DIFFERENT handle is terminal with a precise error, never a
/// misleading `StagedValueExpired` (F26). Staging vlogs are sealed via the
/// producing handle's state, so a foreign handle could not seal it anyway.
#[test]
fn cross_handle_staged_value_is_rejected_precisely() {
    let t = TestDir::new("cross-handle");
    let producer = Database::open_with(&t.0, small_options()).unwrap();
    let other = Database::open_with(&t.0, small_options()).unwrap();

    let content = random_bytes(1, 8 << 10);
    let staged = producer.stage_value(&mut Cursor::new(content)).unwrap();

    let mut batch = WriteBatch::new();
    batch.put_staged(&b"k"[..], staged, 0);
    // Committed through the WRONG handle.
    match other.commit(&batch) {
        Err(Error::StagedValueForeignHandle) => {}
        other => panic!("cross-handle commit not rejected precisely: {other:?}"),
    }
}

/// The same `StagedValue` commits cleanly through its OWN handle (proves the
/// guard is not simply rejecting everything).
#[test]
fn own_handle_staged_value_commits() {
    let t = TestDir::new("own-handle");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let content = random_bytes(2, 8 << 10);
    let staged = database
        .stage_value(&mut Cursor::new(content.clone()))
        .unwrap();
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"k"[..], staged, 0);
    database.commit(&batch).unwrap();
    assert_eq!(
        database.get(b"k").unwrap().unwrap().value.to_vec().unwrap(),
        content
    );
}

/// A panic mid-stage poisons the staging mutex while an earlier `StagedValue`
/// still references the open, unsealed staging vlog. Poison-recovery must
/// SEAL that vlog (not drop it), so the earlier value still commits — a drop
/// would make its commit fail as a misleading `StagedValueExpired` (B3 review).
#[test]
fn poison_recovery_seals_referenced_staging_vlog() {
    let t = TestDir::new("poison-seal");
    let database = Database::open_with(&t.0, small_options()).unwrap();

    // Stage V1; its bytes sit in the still-open, unsealed staging vlog.
    let v1 = random_bytes(4, 8 << 10);
    let staged1 = database.stage_value(&mut Cursor::new(v1.clone())).unwrap();

    // Poison the staging mutex: a reader that panics mid-stage unwinds while
    // stage_value holds the guard (the staging vlog with V1 survives inside).
    let poisoned = catch_unwind(AssertUnwindSafe(|| {
        let _ = database.stage_value(&mut PanicReader);
    }));
    assert!(poisoned.is_err(), "reader panic should have unwound");

    // Committing V1 recovers the poisoned lock. The vlog must have been
    // sealed, so V1 commits and reads back — not lost as StagedValueExpired.
    let mut batch = WriteBatch::new();
    batch.put_staged(&b"v1"[..], staged1, 0);
    database
        .commit(&batch)
        .expect("V1 must commit after poison recovery seals its vlog");
    assert_eq!(
        database
            .get(b"v1")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        v1
    );
}

/// A corrupt vlog block read through the STREAMING reader surfaces as
/// `io::ErrorKind::InvalidData` — not a generic io error — so a streaming
/// consumer can distinguish corruption from a transient IO fault, exactly as
/// `to_vec()`/`read_at()` report `Error::Corrupt` (P05).
#[test]
fn corrupt_vlog_block_streams_as_invalid_data() {
    let t = TestDir::new("corrupt-stream");
    let database = Database::open_with(&t.0, small_options()).unwrap();
    let value = random_bytes(3, 20 << 10);
    let mut batch = WriteBatch::new();
    batch.put(&b"k"[..], value, 0);
    database.commit(&batch).unwrap();

    let vlog_path = fs::read_dir(t.0.join("vlog"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .next()
        .unwrap();
    let mut bytes = fs::read(&vlog_path).unwrap();
    bytes[20] ^= 0x01; // flip inside the data region: footer still validates
    common::write_file(&vlog_path, &bytes);

    let fresh = Database::open_with(&t.0, small_options()).unwrap();
    let record = fresh.get(b"k").unwrap().unwrap();
    let mut sink = Vec::new();
    let error = record
        .value
        .reader()
        .read_to_end(&mut sink)
        .expect_err("corrupt block must fail the stream");
    assert_eq!(
        error.kind(),
        std::io::ErrorKind::InvalidData,
        "corrupt vlog block did not stream as InvalidData: {:?}",
        error.kind()
    );
}
