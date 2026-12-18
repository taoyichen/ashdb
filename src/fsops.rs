//! The engine's file-mutation choke point (constitution R5, DESIGN.md §6b).
//!
//! Within this crate's non-test code, this module is the only place allowed
//! to call the filesystem primitives listed in
//! `scripts/choke-primitives.txt` (test modules are exempt, and chronicle
//! has its own choke module).
//! Everywhere else those calls are a build failure: `clippy.toml` (derived
//! from that list) bans them by RESOLVED PATH, so no spelling, import form
//! or alias can slip past. The list's scope and its residual are stated
//! there — it is an enumeration reviewed by hand, NOT a proof that std has
//! no other mutating entry point. What IS proven mechanically, on every
//! check.sh run, is that each listed ban still fires and still fails the
//! build (scripts/choke-selftest.sh, the positive control).
//!
//! Every function takes a `reason`: the §6b justification for the mutation.
//! It is a REQUIRED ARGUMENT, not a comment, so a new call site cannot exist
//! without stating why it is allowed to mutate the store. The parameter is
//! deliberately unused at runtime (`_reason`) — the mechanism is the
//! compiler demanding it, and inventing a runtime check for it would be the
//! decorative-assert pattern this campaign removed elsewhere.

#![allow(clippy::disallowed_methods)]

use std::fs::{self, File, OpenOptions};
use std::io;
use std::path::Path;
use std::time::SystemTime;

/// O_EXCL create + open for write. The engine's sole file-creation
/// primitive (`Database::create_unique` wraps it with the FileClass rules).
pub(crate) fn create_new_write(path: &Path, _reason: &'static str) -> io::Result<File> {
    OpenOptions::new().write(true).create_new(true).open(path)
}

/// Refresh a file's liveness signal (§6b: mtime IS the signal).
pub(crate) fn set_modified(file: &File, when: SystemTime, _reason: &'static str) -> io::Result<()> {
    file.set_modified(when)
}

/// Atomic rename. §6 permits exactly two directions: into `trash/`
/// (quarantine) and back out of it (heal).
pub(crate) fn rename(from: &Path, to: &Path, _reason: &'static str) -> io::Result<()> {
    fs::rename(from, to)
}

/// Unlink. Every caller must be on a §6 reap path or own the file and never
/// have published it (§4 post-publish deletion ban).
pub(crate) fn remove_file(path: &Path, _reason: &'static str) -> io::Result<()> {
    fs::remove_file(path)
}

/// Truncate an UNSEALED file back to a flushed boundary — the only legal
/// truncation in the design (DESIGN.md §4, "唯一合法的截断"): immutability
/// starts at seal, so a staging vlog that no manifest can reference yet may
/// be cut back by its owning handle on the recover-seal path.
pub(crate) fn set_len(file: &File, len: u64, _reason: &'static str) -> io::Result<()> {
    file.set_len(len)
}

/// Create the store's directory skeleton. Directories carry no FileClass
/// row (§6b governs files), but creation is a mutation and routing it here
/// keeps the ban list free of exceptions (round-4 re-audit).
pub(crate) fn create_dir_all(path: &Path, _reason: &'static str) -> io::Result<()> {
    fs::create_dir_all(path)
}

/// The publish primitive: link(tmp, db.vN) IS the commit point (§4 step 5).
pub(crate) fn hard_link(from: &Path, to: &Path, _reason: &'static str) -> io::Result<()> {
    fs::hard_link(from, to)
}
