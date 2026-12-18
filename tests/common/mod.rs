//! Shared harness for the integration tests, and their filesystem CHOKE POINT.
//!
//! clippy.toml bans the primitives listed in `scripts/choke-primitives.txt`
//! crate-wide.  The engine routes them through `src/fsops.rs`; the tests
//! route them through here.  The tests cannot borrow the engine's choke:
//! that one exists to enforce the DESIGN.md §6b liveness rules, and what
//! these tests do is VIOLATE those rules on purpose -- torn manifests,
//! orphaned segments, bit-flipped vlogs.  Two chokes, separate by
//! necessity rather than by convenience.
//!
//! What this buys: the six functions below are every namespace mutation the
//! suite performs, so enumerating them means reading one screen here rather
//! than twelve test binaries each carrying a crate-wide exemption.
#![allow(clippy::disallowed_methods)]

use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static SEQ: AtomicU64 = AtomicU64::new(0);

/// Truncating whole-file write; creates the file when absent.
pub fn write_file(path: impl AsRef<Path>, bytes: impl AsRef<[u8]>) {
    let path = path.as_ref();
    std::fs::write(path, bytes).unwrap_or_else(|e| panic!("cannot write {}: {e}", path.display()));
}

/// Truncating create, returning the handle for streamed writes.
pub fn create_file(path: impl AsRef<Path>) -> File {
    let path = path.as_ref();
    File::create(path).unwrap_or_else(|e| panic!("cannot create {}: {e}", path.display()))
}

/// Delete one file; the file must exist.
pub fn remove_file(path: impl AsRef<Path>) {
    let path = path.as_ref();
    std::fs::remove_file(path).unwrap_or_else(|e| panic!("cannot remove {}: {e}", path.display()));
}

/// Create a directory and every missing parent.
pub fn create_directories(path: impl AsRef<Path>) {
    let path = path.as_ref();
    std::fs::create_dir_all(path)
        .unwrap_or_else(|e| panic!("cannot create directory {}: {e}", path.display()));
}

/// Delete a directory tree; absence is success, so it is safe on cleanup paths.
pub fn remove_directory_tree(path: impl AsRef<Path>) {
    let path = path.as_ref();
    match std::fs::remove_dir_all(path) {
        Ok(()) => (),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        Err(e) => panic!("cannot remove tree {}: {e}", path.display()),
    }
}

/// Rename within one filesystem.
pub fn rename(from: impl AsRef<Path>, to: impl AsRef<Path>) {
    let (from, to) = (from.as_ref(), to.as_ref());
    std::fs::rename(from, to)
        .unwrap_or_else(|e| panic!("cannot rename {} to {}: {e}", from.display(), to.display()));
}

/// Unique test directory, removed on drop.
pub struct TestDir(pub PathBuf);

impl TestDir {
    pub fn new(tag: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "ashdb-test-{}-{}-{}",
            tag,
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        remove_directory_tree(&path);
        create_directories(&path);
        Self(path)
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        remove_directory_tree(&self.0);
    }
}

/// Deterministic LCG for reproducible pseudo-random test data.
pub struct Lcg(pub u64);

impl Lcg {
    pub const fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        self.0
    }

    pub fn bytes(&mut self, max_len: usize) -> Vec<u8> {
        let len = usize::try_from(self.next() % (max_len as u64 + 1)).unwrap();
        (0..len)
            .map(|_| u8::try_from((self.next() >> 32) & 0xff).unwrap())
            .collect()
    }
}

// WHY THIS MODULE CARRIES ITS OWN TESTS.  Cargo compiles this file
// separately into every integration-test binary that names it, so an item
// only some of those binaries use is dead code in the rest -- which is what
// the two `#[allow(dead_code)]` attributes deleted on 2026-08-21 were
// hiding.  The tests below exercise every item, which is at once a real
// check of the harness and the reason no binary needs an exemption.
// Deleting one of them resurrects the warning it was covering, and that is
// the right coupling: an untested helper is exactly the one whose
// disappearance nobody would notice.

#[test]
fn every_filesystem_helper_does_what_it_says() {
    use std::io::Write;

    let directory = TestDir::new("common-choke");
    let nested = directory.0.join("nested/deeper");
    create_directories(&nested);
    assert!(nested.is_dir(), "create_directories made no directory");

    let payload = nested.join("payload");
    write_file(&payload, b"first");
    assert_eq!(std::fs::read(&payload).unwrap(), b"first");
    write_file(&payload, b"second");
    assert_eq!(
        std::fs::read(&payload).unwrap(),
        b"second",
        "write_file must truncate, not append"
    );

    let moved = nested.join("moved");
    rename(&payload, &moved);
    assert!(!payload.exists() && moved.is_file(), "rename moved nothing");

    let mut streamed = create_file(&payload);
    streamed.write_all(b"third").unwrap();
    drop(streamed);
    assert_eq!(std::fs::read(&payload).unwrap(), b"third");

    remove_file(&moved);
    assert!(!moved.exists(), "remove_file removed nothing");

    remove_directory_tree(&nested);
    assert!(!nested.exists(), "remove_directory_tree removed nothing");
    remove_directory_tree(&nested); // absence is success
}

#[test]
fn the_generator_is_reproducible() {
    let (mut once, mut again) = (Lcg(2026), Lcg(2026));
    assert_eq!(once.next(), again.next(), "same seed, different draw");
    assert_eq!(
        once.bytes(16),
        again.bytes(16),
        "same seed, different bytes"
    );
    assert!(once.bytes(0).is_empty(), "a zero bound must draw no bytes");
    assert_ne!(Lcg(2026).next(), Lcg(2027).next(), "seeds are ignored");
}
