//! The headline guarantee, tested for real: SIGKILL a live writer process
//! mid-commit, repeatedly, and verify the database never corrupts, never
//! loses committed data, and keeps accepting commits.

mod common;

use std::process::{Command, Stdio};
use std::time::Duration;

use ashdb::{Database, WriteBatch};
use common::TestDir;

#[test]
fn sigkill_live_writer_never_corrupts() {
    let t = TestDir::new("sigkill");
    let bin = env!("CARGO_BIN_EXE_ashdb");
    let mut last_count = 0u64;
    let mut last_version = 0u64;

    for round in 0u64..12 {
        // A writer that would run for a long time if not killed.
        let mut child = Command::new(bin)
            .args([
                "-d",
                t.0.to_str().unwrap(),
                "bench",
                "--n",
                "1000000",
                "--batch",
                "100",
                "--value-size",
                "64",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        // Kill at a different point each round, spanning first-commit setup
        // through steady-state committing. kill() sends SIGKILL on Unix.
        std::thread::sleep(Duration::from_millis(3 + (round * 9) % 45));
        child.kill().unwrap();
        child.wait().unwrap();

        // Invariants after every crash: the database opens, the newest valid
        // version is internally consistent, and committed data only grows.
        let database = Database::open(&t.0).unwrap();
        if let Some(snapshot) = database.snapshot().unwrap() {
            let mut n = 0u64;
            for record in snapshot.iter_all() {
                record.expect("scan of recovered version must not error");
                n += 1;
            }
            assert!(
                n <= snapshot.raw_record_count(),
                "round {round}: live records exceed raw count"
            );
            assert!(
                n >= last_count,
                "round {round}: committed records went backwards ({last_count} -> {n})"
            );
            assert!(
                snapshot.version >= last_version,
                "round {round}: version regressed"
            );
            last_count = n;
            last_version = snapshot.version;
        }
    }

    // After all the carnage the database still accepts commits.
    let database = Database::open(&t.0).unwrap();
    let mut b = WriteBatch::new();
    b.put(&b"post-carnage"[..], &b"alive"[..], 1);
    database.commit(&b).unwrap();
    assert_eq!(
        database
            .get(b"post-carnage")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        b"alive"
    );
}
