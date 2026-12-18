//! Regression tests for the round-3 adversarial review findings: tiered
//! merge policy, torn-blob recovery, tree tamper detection, concurrent
//! snapshotters, empty-merge annihilation.

mod common;

use std::path::Path;
use std::process::Command;

use ashdb::{Database, Options, WriteBatch};
use common::TestDir;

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

/// A merge annihilating everything (puts then delete-all) must produce a
/// valid zero-run manifest, not an empty segment (DESIGN.md §4b).
#[test]
fn full_annihilation_yields_zero_run_manifest() {
    let t = TestDir::new("annihilate");
    let database = Database::open_with(
        &t.0,
        Options {
            max_runs: 1,
            ..Options::default()
        },
    )
    .unwrap();
    let mut batch = WriteBatch::new();
    for i in 0..10u32 {
        batch.put(format!("k{i}").into_bytes(), vec![b'v'; 8], 0);
    }
    database.commit(&batch).unwrap();
    let mut batch = WriteBatch::new();
    for i in 0..10u32 {
        batch.delete(format!("k{i}").into_bytes());
    }
    database.commit(&batch).unwrap();

    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.runs(), 0, "annihilated database keeps zero runs");
    assert_eq!(snapshot.iter_all().count(), 0);
    assert!(snapshot.get(b"k3").unwrap().is_none());
    // And it keeps working afterwards.
    let mut batch = WriteBatch::new();
    batch.put(&b"alive"[..], &b"yes"[..], 0);
    database.commit(&batch).unwrap();
    assert_eq!(
        database
            .get(b"alive")
            .unwrap()
            .unwrap()
            .value
            .to_vec()
            .unwrap(),
        b"yes"
    );
}

/// A missing blob value must fail verification loudly, and a completed
/// re-snapshot must heal it (the engine owns chunking; chronicle just
/// re-stores the whole value under its content hash).
#[test]
fn missing_blob_is_loud_and_healed_by_next_snapshot() {
    let workspace = TestDir::new("torn-blob");
    let database_directory = workspace.0.join("database");
    let source = workspace.0.join("source");
    common::create_directories(&source);
    // Multi-megabyte content: the engine externalizes it into vlogs.
    let big: Vec<u8> = (0..3 * 1024 * 1024u32).map(|i| (i % 241) as u8).collect();
    common::write_file(source.join("big.dat"), &big);

    let (ok, out) = chronicle(
        &database_directory,
        &["snapshot", source.to_str().unwrap(), "-m", "one"],
    );
    assert!(ok, "{out}");

    // Delete the blob value outright.
    let database = Database::open(&database_directory).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    let blob_key = snapshot
        .range(Some(b"blob/"), Some(b"blob0"))
        .map(|record| record.unwrap().key)
        .next()
        .expect("blob exists");
    let mut batch = WriteBatch::new();
    batch.delete(blob_key);
    database.commit(&batch).unwrap();
    drop(snapshot);
    drop(database);

    // The repository is now loudly broken...
    let (ok, out) = chronicle(&database_directory, &["verify"]);
    assert!(!ok, "verify must fail on a missing blob: {out}");

    // ...and a fresh snapshot re-stores it.
    let (ok, out) = chronicle(
        &database_directory,
        &["snapshot", source.to_str().unwrap(), "-m", "repair"],
    );
    assert!(ok, "{out}");
    assert!(
        out.contains("1 new blobs"),
        "missing blob must re-store: {out}"
    );
    let (ok, out) = chronicle(&database_directory, &["verify"]);
    assert!(ok, "verify must pass after repair: {out}");
}

/// A tampered tree object must be rejected by its content address on read.
#[test]
fn tampered_tree_object_is_detected() {
    let workspace = TestDir::new("tamper-tree");
    let database_directory = workspace.0.join("database");
    let source = workspace.0.join("source");
    common::create_directories(&source);
    common::write_file(source.join("a.txt"), "hello");
    common::write_file(source.join("b.txt"), "world");

    let (ok, out) = chronicle(
        &database_directory,
        &["snapshot", source.to_str().unwrap(), "-m", "one"],
    );
    assert!(ok, "{out}");

    // Flip one byte inside the tree object's first chunk.
    let database = Database::open(&database_directory).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    let tree_record = snapshot
        .range(Some(b"tree/"), Some(b"tree0"))
        .map(|record| record.unwrap())
        .next()
        .expect("tree object exists");
    let mut tampered = tree_record.value.to_vec().unwrap();
    // Flip a bit inside an entry (not the marker) so markers stay parseable.
    let flip_at = tampered.len() / 2;
    tampered[flip_at] ^= 0x01;
    let mut batch = WriteBatch::new();
    batch.put(tree_record.key, tampered, 0);
    database.commit(&batch).unwrap();
    drop(snapshot);
    drop(database);

    // show/restore/verify walk the tree: all must fail loudly.
    let (ok, out) = chronicle(&database_directory, &["show", "latest"]);
    assert!(!ok, "show must reject tampered tree: {out}");
    let restore_to = workspace.0.join("restore");
    let (ok, out) = chronicle(
        &database_directory,
        &["restore", "latest", restore_to.to_str().unwrap()],
    );
    assert!(!ok, "restore must reject tampered tree: {out}");
    let (ok, out) = chronicle(&database_directory, &["verify"]);
    assert!(!ok, "verify must reject tampered tree: {out}");
}

/// Two snapshotters racing on one repository: both commits land, sequences
/// are distinct, the full audit passes (OCC in anger).
#[test]
fn concurrent_snapshotters_serialize_cleanly() {
    let workspace = TestDir::new("race");
    let database_directory = workspace.0.join("database");
    let source_one = workspace.0.join("one");
    let source_two = workspace.0.join("two");
    for (source, tag) in [(&source_one, "one"), (&source_two, "two")] {
        common::create_directories(source);
        for i in 0..30 {
            common::write_file(source.join(format!("{tag}-{i}.txt")), format!("{tag} {i}"));
        }
    }

    let spawn = |source: &Path, message: &str| {
        Command::new(env!("CARGO_BIN_EXE_chronicle"))
            .args([
                "-d",
                workspace.0.join("database").to_str().unwrap(),
                "snapshot",
                source.to_str().unwrap(),
                "-m",
                message,
            ])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap()
    };
    let mut children = vec![
        spawn(&source_one, "from-one"),
        spawn(&source_two, "from-two"),
    ];
    for child in &mut children {
        assert!(child.wait().unwrap().success());
    }

    let (ok, log) = chronicle(&database_directory, &["log"]);
    assert!(ok, "{log}");
    let lines: Vec<&str> = log.lines().collect();
    assert_eq!(lines.len(), 2, "both racing commits must land: {log}");
    assert!(lines.iter().any(|l| l.contains("#1")), "{log}");
    assert!(lines.iter().any(|l| l.contains("#2")), "{log}");
    let (ok, out) = chronicle(&database_directory, &["verify"]);
    assert!(ok, "{out}");
    assert!(out.contains("verified 2 commits"), "{out}");
}
