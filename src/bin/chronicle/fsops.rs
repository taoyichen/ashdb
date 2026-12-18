//! chronicle's file-mutation choke point (constitution R5).
//!
//! Same contract as the engine's `ashdb::fsops`, separate module because
//! chronicle is its own crate — and because the semantics differ: these are
//! APP-LEVEL files (spool, restore temps, restored working-tree files), NOT
//! engine data under the §6b liveness table. `clippy.toml` (derived from
//! scripts/choke-primitives.txt) bans the enumerated primitives crate-wide;
//! the exemptions are this module, the engine's `ashdb::fsops`, and test
//! code. A new mutation site anywhere else in chronicle is a build failure
//! regardless of how it is spelled — and suppressing the lint does not
//! help: liveness-choke-check.sh re-runs clippy with `--force-warn`, which
//! overrides every attribute and level, and requires each call site to be
//! in a sanctioned file.
//!
//! `reason` is a required argument, not a comment (see ashdb::fsops).

#![allow(clippy::disallowed_methods)]

use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// O_EXCL create + open for write.
pub fn create_new_write(path: &Path, _reason: &'static str) -> io::Result<File> {
    OpenOptions::new().write(true).create_new(true).open(path)
}

pub fn rename(from: &Path, to: &Path, _reason: &'static str) -> io::Result<()> {
    fs::rename(from, to)
}

pub fn remove_file(path: &Path, _reason: &'static str) -> io::Result<()> {
    fs::remove_file(path)
}

pub fn create_dir_all(path: &Path, _reason: &'static str) -> io::Result<()> {
    fs::create_dir_all(path)
}

pub fn set_mode(path: &Path, mode: u32, _reason: &'static str) -> io::Result<()> {
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
}
