//! End-to-end test of chronicle, the version-control application built on
//! ashdb: snapshot a synthetic tree twice, then exercise log/diff/restore/
//! verify through the CLI exactly as a user would.

// Test code is outside the §6b liveness contract: tests construct
// adversarial on-disk states deliberately. The forced call-site scan in
// scripts/liveness-choke-check.sh treats tests/ as sanctioned; everything
// else must route through an fsops module.
#![allow(clippy::disallowed_methods)]

mod common;

use std::fs;
use std::path::Path;
use std::process::Command;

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

fn assert_identical_trees(left: &Path, right: &Path) {
    let status = Command::new("diff")
        .args(["-r", left.to_str().unwrap(), right.to_str().unwrap()])
        .status()
        .expect("diff runs");
    assert!(
        status.success(),
        "trees differ: {} vs {}",
        left.display(),
        right.display()
    );
}

/// Portable recursive copy — BSD and GNU `cp -R` disagree about trailing
/// slashes, so shelling out is a trap.
fn copy_tree(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            fs::copy(entry.path(), &target).unwrap();
        }
    }
}

#[test]
fn snapshot_diff_restore_verify_roundtrip() {
    let workspace = TestDir::new("chronicle");
    let database = workspace.0.join("database");
    let source = workspace.0.join("source");
    let state_one = workspace.0.join("state-one");

    // A tree with the awkward cases: nested directories, an empty file, a
    // binary file with every byte value, a multi-chunk (3MB) file, an
    // executable, and a file that will be deleted.
    fs::create_dir_all(source.join("nested/deeply")).unwrap();
    fs::write(source.join("readme.txt"), "hello chronicle\n").unwrap();
    fs::write(source.join("empty"), "").unwrap();
    let binary: Vec<u8> = (0..=255u8).cycle().take(4096).collect();
    fs::write(source.join("nested/binary.bin"), &binary).unwrap();
    let big: Vec<u8> = (0..3 * 1024 * 1024u32).map(|i| (i % 251) as u8).collect();
    fs::write(source.join("nested/deeply/big.dat"), &big).unwrap();
    fs::write(source.join("doomed.txt"), "will be deleted\n").unwrap();
    fs::write(source.join("script.sh"), "#!/bin/sh\necho hi\n").unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(source.join("script.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    }

    let (ok, out) = chronicle(
        &database,
        &["snapshot", source.to_str().unwrap(), "-m", "first"],
    );
    assert!(ok, "first snapshot failed: {out}");
    assert!(out.contains("committed #1"), "{out}");

    // Preserve state one for later comparison, then mutate the tree.
    copy_tree(&source, &state_one);
    fs::write(source.join("readme.txt"), "hello chronicle, edited\n").unwrap();
    fs::remove_file(source.join("doomed.txt")).unwrap();
    fs::write(source.join("appeared.txt"), "new file\n").unwrap();

    let (ok, out) = chronicle(
        &database,
        &["snapshot", source.to_str().unwrap(), "-m", "second"],
    );
    assert!(ok, "second snapshot failed: {out}");
    assert!(out.contains("committed #2"), "{out}");

    // Log: two commits, newest first.
    let (ok, log) = chronicle(&database, &["log"]);
    assert!(ok);
    let lines: Vec<&str> = log.lines().collect();
    assert_eq!(lines.len(), 2, "{log}");
    assert!(
        lines[0].contains("#2") && lines[0].contains("second"),
        "{log}"
    );
    assert!(
        lines[1].contains("#1") && lines[1].contains("first"),
        "{log}"
    );

    // Diff between the two commits.
    let (ok, diff) = chronicle(&database, &["diff", "1", "2"]);
    assert!(ok);
    let mut diff_lines: Vec<&str> = diff.lines().collect();
    diff_lines.sort_unstable();
    assert_eq!(
        diff_lines,
        vec!["A appeared.txt", "D doomed.txt", "M readme.txt"],
        "{diff}"
    );

    // Restore both commits and compare byte-for-byte with the real trees.
    let restore_one = workspace.0.join("restore-one");
    let restore_two = workspace.0.join("restore-two");
    let (ok, out) = chronicle(&database, &["restore", "1", restore_one.to_str().unwrap()]);
    assert!(ok, "{out}");
    let (ok, out) = chronicle(
        &database,
        &["restore", "latest", restore_two.to_str().unwrap()],
    );
    assert!(ok, "{out}");
    assert_identical_trees(&state_one, &restore_one);
    assert_identical_trees(&source, &restore_two);

    // The executable bit survives the roundtrip.
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(restore_two.join("script.sh"))
            .unwrap()
            .permissions()
            .mode();
        assert!(mode & 0o111 != 0, "executable bit lost");
    }

    // Full integrity audit.
    let (ok, out) = chronicle(&database, &["verify"]);
    assert!(ok, "{out}");
    assert!(out.contains("verified 2 commits"), "{out}");
    assert!(out.contains("all hashes match"), "{out}");

    // Identical re-snapshot dedups everything and reports an unchanged tree.
    let (ok, out) = chronicle(
        &database,
        &["snapshot", source.to_str().unwrap(), "-m", "noop"],
    );
    assert!(ok, "{out}");
    assert!(out.contains("0 new blobs"), "{out}");
    assert!(out.contains("tree unchanged"), "{out}");
}
