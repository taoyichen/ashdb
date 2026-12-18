//! Chronicle under fire: SIGKILL a live snapshot process repeatedly, then
//! confirm the repository is never corrupted — torn uploads are invisible
//! garbage, a completed re-snapshot heals everything, and the full hash
//! audit passes.

// Test code is outside the §6b liveness contract: tests construct
// adversarial on-disk states deliberately. The forced call-site scan in
// scripts/liveness-choke-check.sh treats tests/ as sanctioned; everything
// else must route through an fsops module.
#![allow(clippy::disallowed_methods)]

mod common;

use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use common::{Lcg, TestDir};

fn chronicle(database: &Path, arguments: &[&str]) -> (bool, String) {
    let output = Command::new(env!("CARGO_BIN_EXE_chronicle"))
        .arg("-d")
        .arg(database)
        .args(arguments)
        .output()
        .expect("chronicle runs");
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    (output.status.success(), text)
}

#[test]
fn sigkill_during_snapshot_never_corrupts_repository() {
    let workspace = TestDir::new("chronicle-kill");
    let database = workspace.0.join("database");
    let source = workspace.0.join("source");

    // A source tree big enough that a snapshot takes real time: ~200 files
    // including several multi-chunk ones.
    let mut rng = Lcg(77);
    fs::create_dir_all(source.join("nested")).unwrap();
    for i in 0..200u32 {
        let length = if i % 40 == 0 { 2 << 20 } else { 4096 };
        let mut content = Vec::with_capacity(length);
        while content.len() < length {
            content.push((rng.next() >> 32).to_le_bytes()[0]);
        }
        let name = if i % 2 == 0 {
            format!("file{i:03}.dat")
        } else {
            format!("nested/file{i:03}.dat")
        };
        fs::write(source.join(name), &content).unwrap();
    }

    // Kill a live snapshotter at a different point each round.
    for round in 0u64..6 {
        let mut child = Command::new(env!("CARGO_BIN_EXE_chronicle"))
            .arg("-d")
            .arg(&database)
            .args(["snapshot", source.to_str().unwrap(), "-m", "doomed"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        std::thread::sleep(Duration::from_millis(30 + round * 60));
        let _ = child.kill();
        let _ = child.wait();

        // The underlying database must still open cleanly after every kill.
        let engine = ashdb::Database::open(&database).unwrap();
        let _ = engine.snapshot().unwrap();
    }

    // A completed snapshot heals whatever the kills left behind.
    let (ok, out) = chronicle(
        &database,
        &["snapshot", source.to_str().unwrap(), "-m", "final"],
    );
    assert!(ok, "final snapshot failed: {out}");

    let (ok, out) = chronicle(&database, &["verify"]);
    assert!(ok, "verify failed after kill storm: {out}");
    assert!(out.contains("all hashes match"), "{out}");

    // And the restored tree is byte-identical to the source.
    let restored = workspace.0.join("restored");
    let (ok, out) = chronicle(
        &database,
        &["restore", "latest", restored.to_str().unwrap()],
    );
    assert!(ok, "{out}");
    let status = Command::new("diff")
        .args(["-r", source.to_str().unwrap(), restored.to_str().unwrap()])
        .status()
        .unwrap();
    assert!(status.success(), "restored tree differs from source");
}
