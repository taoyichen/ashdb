//! Directory-level state: version file naming, recovery scan, directory fsync.
//! The directory listing IS the database's only global state.

use std::fs::File;
use std::path::{Path, PathBuf};

use crate::error::Result;

pub const TEMPORARY_DIRECTORY_NAME: &str = "tmp";
pub const SEGMENT_DIRECTORY_NAME: &str = "segment";
pub const VLOG_DIRECTORY_NAME: &str = "vlog";
/// Two-phase reaping quarantine (DESIGN.md §6): gc renames expired
/// candidates here; a second grace later purge_trash deletes them —
/// after re-verifying they are still unreferenced. Recovery and purge both
/// heal referenced files back to their original location.
pub const TRASH_DIRECTORY_NAME: &str = "trash";

/// The original location of a quarantined file, derived from its name —
/// names are unique forever (create_unique), so trash/ is flat.
pub fn trash_origin(name: &str) -> Option<&'static str> {
    if name.ends_with(".segment") {
        Some(SEGMENT_DIRECTORY_NAME)
    } else if name.ends_with(".vlog") {
        Some(VLOG_DIRECTORY_NAME)
    } else if name.ends_with(".tmp") {
        Some(TEMPORARY_DIRECTORY_NAME)
    } else if parse_version(name).is_some() {
        Some("") // database root
    } else {
        None
    }
}

pub fn version_file_name(v: u64) -> String {
    format!("db.v{v:012}")
}

pub fn parse_version(name: &str) -> Option<u64> {
    let digits = name.strip_prefix("db.v")?;
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse::<u64>().ok()
}

/// All version files present, sorted descending, plus the highest version
/// number seen (valid or not). Commits must target max_version_seen + 1: a torn
/// higher-numbered file (e.g. a half-migrated copy) would otherwise make
/// latest_valid + 1 collide forever.
pub struct DirectoryScan {
    pub versions: Vec<(u64, PathBuf)>,
    pub max_version_seen: u64,
}

pub fn scan_directory(directory: &Path) -> Result<DirectoryScan> {
    let mut versions = Vec::new();
    for entry in std::fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if let Some(v) = parse_version(name) {
            versions.push((v, entry.path()));
        }
    }
    versions.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    let max_version_seen = versions.first().map(|(v, _)| *v).unwrap_or(0);
    Ok(DirectoryScan {
        versions,
        max_version_seen,
    })
}

/// Make a just-published directory entry durable. Strict: if the filesystem
/// cannot fsync a directory, the error propagates and the commit fails —
/// acking a commit whose publication may not survive power loss would
/// silently void the durability guarantee. (On macOS, File::sync_all issues
/// F_FULLFSYNC, with std falling back to fsync where unsupported.)
pub fn fsync_directory(directory: &Path) -> Result<()> {
    let f = File::open(directory)?;
    f.sync_all()?;
    Ok(())
}
