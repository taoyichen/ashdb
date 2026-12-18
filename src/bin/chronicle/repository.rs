//! Chronicle's data model on top of ashdb — content-addressed version
//! control. The storage layer owns ALL data handling: chronicle stores
//! whole files as single values and lets the engine decide inline vs
//! externalized, chunking, streaming and reclamation (DESIGN.md §10g).
//! Content addressing survives here as chronicle's IDENTITY semantics
//! (git-style), never as a storage mechanism.
//!
//! Key schema (all under one ashdb database):
//!
//! ```text
//! blob/<sha256-hex>  -> the file's bytes, whole (engine externalizes)
//! tree/<sha256-hex>  -> the serialized directory listing, whole
//! commit/<seq:020>   -> commit record
//! ref/<name>         -> decimal commit sequence
//! ```
//!
//! Tree object format: `{0x01 entry}* 0x00 varint(count)`, entry =
//! `varint(path_len) path 0/1-executable varint(content_length) hash[32]`.
//! Entries appear in component-wise path order ([`compare_tree_paths`]).

use std::collections::BTreeSet;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use ashdb::{varint, Database, Error, WriteBatch};

use crate::sha256::{self, Sha256};

pub const MAIN_REF: &str = "ref/main";
const TREE_ENTRY_MARKER: u8 = 1;
const TREE_END_MARKER: u8 = 0;
/// Sanity bound for a single path inside a tree object.
const MAX_PATH_LENGTH: usize = 1 << 16;

pub type DynError = Box<dyn std::error::Error>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TreeEntry {
    pub path: String,
    pub executable: bool,
    pub content_length: u64,
    pub content_hash: [u8; 32],
}

#[derive(Debug, Clone)]
pub struct CommitRecord {
    pub sequence: u64,
    pub parent_sequence: u64, // 0 = no parent
    pub timestamp_milliseconds: u64,
    pub tree_hash: [u8; 32],
    pub message: String,
}

/// The canonical order of tree entries: component-wise path comparison.
/// This matches the streaming walk (per-directory name sort + recursion)
/// and differs from plain byte order for cases like "a.txt" vs "a/b".
pub fn compare_tree_paths(a: &str, b: &str) -> std::cmp::Ordering {
    a.split('/').cmp(b.split('/'))
}

fn blob_key(content_hex: &str) -> Vec<u8> {
    format!("blob/{content_hex}").into_bytes()
}

fn tree_key(tree_hex: &str) -> Vec<u8> {
    format!("tree/{tree_hex}").into_bytes()
}

fn commit_key(sequence: u64) -> Vec<u8> {
    format!("commit/{sequence:020}").into_bytes()
}

pub fn encode_commit(record: &CommitRecord) -> Vec<u8> {
    let mut out = Vec::new();
    varint::encode_u64(record.parent_sequence, &mut out);
    varint::encode_u64(record.timestamp_milliseconds, &mut out);
    out.extend_from_slice(&record.tree_hash);
    varint::encode_u64(record.message.len() as u64, &mut out);
    out.extend_from_slice(record.message.as_bytes());
    out
}

pub fn decode_commit(sequence: u64, bytes: &[u8]) -> Result<CommitRecord, DynError> {
    let mut position = 0usize;
    let parent_sequence = varint::decode_u64(bytes, &mut position)?;
    let timestamp_milliseconds = varint::decode_u64(bytes, &mut position)?;
    let hash_bytes = bytes
        .get(position..position + 32)
        .ok_or("commit record truncated")?;
    position += 32;
    let mut tree_hash = [0u8; 32];
    tree_hash.copy_from_slice(hash_bytes);
    let message_length = varint::decode_u64(bytes, &mut position)? as usize;
    let message_bytes = bytes
        .get(position..position + message_length)
        .ok_or("commit record truncated")?;
    let message = String::from_utf8(message_bytes.to_vec())?;
    Ok(CommitRecord {
        sequence,
        parent_sequence,
        timestamp_milliseconds,
        tree_hash,
        message,
    })
}

// ---------------------------------------------------------------- walking

/// Stream the regular files under `root` in canonical (component-wise)
/// order without materializing a global listing: each directory's entries
/// are sorted by name, then visited depth-first. A path is excluded when
/// any of its components is in `excluded_names`. Symlinks and other
/// non-regular files are skipped with a note on stderr.
pub fn walk_sorted(
    root: &Path,
    excluded_names: &BTreeSet<String>,
    visit: &mut dyn FnMut(String, &Path) -> Result<(), DynError>,
) -> Result<(), DynError> {
    fn recurse(
        directory: &Path,
        relative_prefix: &str,
        excluded_names: &BTreeSet<String>,
        visit: &mut dyn FnMut(String, &Path) -> Result<(), DynError>,
    ) -> Result<(), DynError> {
        let mut children: Vec<(String, PathBuf, bool)> = Vec::new();
        for entry in fs::read_dir(directory)? {
            let entry = entry?;
            let file_type = entry.file_type()?;
            let name_os = entry.file_name();
            let Some(name) = name_os.to_str() else {
                // Real trees contain these; failing the whole snapshot for
                // one undecodable name would make backup impossible. Skip
                // loudly instead.
                eprintln!(
                    "chronicle: skipping non-UTF-8 name in {}",
                    directory.display()
                );
                continue;
            };
            if excluded_names.contains(name) {
                continue;
            }
            if file_type.is_dir() || file_type.is_file() {
                children.push((name.to_string(), entry.path(), file_type.is_dir()));
            } else {
                eprintln!(
                    "chronicle: skipping non-regular file {}",
                    entry.path().display()
                );
            }
        }
        children.sort_by(|a, b| a.0.cmp(&b.0));
        for (name, path, is_directory) in children {
            let relative = if relative_prefix.is_empty() {
                name
            } else {
                format!("{relative_prefix}/{name}")
            };
            if is_directory {
                recurse(&path, &relative, excluded_names, visit)?;
            } else {
                visit(relative, &path)?;
            }
        }
        Ok(())
    }
    recurse(root, "", excluded_names, visit)
}

// ----------------------------------------------------------- tree readers

/// Streaming decoder over a tree object: yields entries one at a time,
/// validating markers, order, the trailing count, AND the content address —
/// every byte streamed is hashed and compared against the tree's key at the
/// end, so a tampered tree object cannot serve a wrong listing (round-3
/// review finding). Never holds more than one entry in memory.
pub struct TreeReader<'a> {
    reader: Box<dyn Read + 'a>,
    produced: u64,
    previous_path: Option<String>,
    /// Taken at the end marker to compare against the tree's key.
    hasher: Option<Sha256>,
    expected_hash: [u8; 32],
    finished: bool,
}

impl<'a> TreeReader<'a> {
    /// Open the tree object `tree_hash` inside `snapshot`. The engine
    /// hands back a Value; the reader streams it and verifies the content
    /// address as it goes.
    pub fn open(
        snapshot: &'a ashdb::Snapshot,
        tree_hash: &[u8; 32],
    ) -> Result<TreeReader<'a>, DynError> {
        let tree_hex = sha256::to_hex(tree_hash);
        let record = snapshot
            .get(&tree_key(&tree_hex))?
            .ok_or_else(|| format!("tree object {tree_hex} not found"))?;
        Ok(TreeReader {
            reader: Box::new(record.value.reader()),
            produced: 0,
            previous_path: None,
            hasher: Some(Sha256::new()),
            expected_hash: *tree_hash,
            finished: false,
        })
    }

    fn read_exact_hashed(&mut self, buffer: &mut [u8]) -> Result<(), DynError> {
        self.reader.read_exact(buffer)?;
        if let Some(hasher) = &mut self.hasher {
            hasher.update(buffer);
        }
        Ok(())
    }

    fn read_varint_hashed(&mut self) -> Result<u64, DynError> {
        let mut value = 0u64;
        let mut shift = 0u32;
        loop {
            let mut byte = [0u8; 1];
            self.read_exact_hashed(&mut byte)?;
            let byte = byte[0];
            if shift > 63 || (shift == 63 && (byte & 0x7f) > 1) {
                return Err("varint overflows u64".into());
            }
            value |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Ok(value);
            }
            shift += 7;
        }
    }

    pub fn next_entry(&mut self) -> Result<Option<TreeEntry>, DynError> {
        if self.finished {
            return Ok(None);
        }
        let mut marker = [0u8; 1];
        self.read_exact_hashed(&mut marker)?;
        match marker[0] {
            TREE_END_MARKER => {
                let count = self.read_varint_hashed()?;
                if count != self.produced {
                    return Err(format!(
                        "tree count mismatch: trailer says {count}, decoded {}",
                        self.produced
                    )
                    .into());
                }
                let mut extra = [0u8; 1];
                if self.reader.read(&mut extra)? != 0 {
                    return Err("trailing bytes after tree object".into());
                }
                if let Some(hasher) = self.hasher.take() {
                    if hasher.finalize() != self.expected_hash {
                        return Err("tree object content hash mismatch".into());
                    }
                }
                self.finished = true;
                Ok(None)
            }
            TREE_ENTRY_MARKER => {
                let path_length = self.read_varint_hashed()? as usize;
                if path_length > MAX_PATH_LENGTH {
                    return Err("tree entry path exceeds length bound".into());
                }
                let mut path_bytes = vec![0u8; path_length];
                self.read_exact_hashed(&mut path_bytes)?;
                let path = String::from_utf8(path_bytes)?;
                let mut executable = [0u8; 1];
                self.read_exact_hashed(&mut executable)?;
                if executable[0] > 1 {
                    return Err("bad executable flag in tree entry".into());
                }
                let content_length = self.read_varint_hashed()?;
                let mut content_hash = [0u8; 32];
                self.read_exact_hashed(&mut content_hash)?;
                if let Some(previous) = &self.previous_path {
                    if compare_tree_paths(previous, &path) != std::cmp::Ordering::Less {
                        return Err("tree entries out of canonical order".into());
                    }
                }
                self.previous_path = Some(path.clone());
                self.produced += 1;
                Ok(Some(TreeEntry {
                    path,
                    executable: executable[0] == 1,
                    content_length,
                    content_hash,
                }))
            }
            other => Err(format!("bad tree entry marker {other:#x}").into()),
        }
    }
}

// ------------------------------------------------------------- snapshots

pub struct SnapshotOutcome {
    pub sequence: u64,
    pub file_count: u64,
    pub total_bytes: u64,
    pub new_blob_count: usize,
    pub unchanged: bool,
}

pub fn snapshot_directory(
    database: &Database,
    root: &Path,
    message: &str,
    timestamp_milliseconds: u64,
    excluded_names: &BTreeSet<String>,
) -> Result<SnapshotOutcome, DynError> {
    // The tree object is spooled through a local file while its hash
    // accumulates (its key needs the final hash). Spool BESIDE the database,
    // NOT in env::temp_dir(): /tmp is very often tmpfs in a container, whose
    // pages are charged to the memory cgroup as unreclaimable shmem — an
    // off-heap allocation proportional to tree size, invisible to VmHWM, that
    // silently breaks the 16MB envelope the whole design targets (F15).
    let spool_dir = database.directory().join("chronicle-spool");
    crate::fsops::create_dir_all(&spool_dir, "chronicle spool directory")?;
    let pid = std::process::id();
    // Reap orphan spool files from a PRIOR run that reused this pid (killed
    // before its happy-path cleanup — no engine gc reaps this app-owned dir,
    // B4 review). Scoped to our own pid so a CONCURRENT snapshotter's
    // in-progress spool (a different pid) is never deleted. Residual: a
    // SIGKILLed run whose pid is never reused leaves one dead file — bounded
    // and harmless, reclaimed if that pid recurs.
    let mine = format!("spool-{pid}-");
    if let Ok(entries) = fs::read_dir(&spool_dir) {
        for entry in entries.flatten() {
            if entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with(&mine))
            {
                // error-tripwire: orphan reap is best-effort; a survivor is reaped next run
                let _ = crate::fsops::remove_file(
                    &entry.path(),
                    "own-pid orphan spool reap, app-level temp",
                );
            }
        }
    }
    let spool_path = spool_dir.join(format!("spool-{pid}-{timestamp_milliseconds}.tmp"));
    let result = snapshot_directory_inner(
        database,
        root,
        message,
        timestamp_milliseconds,
        excluded_names,
        &spool_path,
    );
    // error-tripwire: cleanup is best-effort; the own-pid reap catches a survivor
    let _ = crate::fsops::remove_file(
        &spool_path,
        "chronicle spool cleanup, app-level temp, not engine data",
    );
    result
}

fn snapshot_directory_inner(
    database: &Database,
    root: &Path,
    message: &str,
    timestamp_milliseconds: u64,
    excluded_names: &BTreeSet<String>,
    spool_path: &Path,
) -> Result<SnapshotOutcome, DynError> {
    // O_EXCL per the project's tmp discipline: never follow or truncate a
    // pre-existing (possibly attacker-planted) path.
    let mut spool = std::io::BufWriter::new(crate::fsops::create_new_write(
        spool_path,
        "chronicle spool O_EXCL, app-level file, not engine data",
    )?);
    let mut tree_hasher = Sha256::new();
    let mut file_count = 0u64;
    let mut total_bytes = 0u64;
    let mut new_blob_count = 0usize;
    let mut entry_bytes: Vec<u8> = Vec::new();
    let mut blob_batch = WriteBatch::new();
    let mut pending_blobs = 0usize;
    // Blobs staged in this walk but not yet visible to database.get.
    let mut session_blobs: BTreeSet<[u8; 32]> = BTreeSet::new();

    walk_sorted(root, excluded_names, &mut |relative_path, path| {
        // A file can be unlinked, renamed or made unreadable between the
        // read_dir listing and this visit. Skip it loudly — exactly as the
        // walk already skips non-UTF-8 names and non-regular files — instead
        // of aborting the whole snapshot (F16). Engine errors below still
        // propagate; only the source file's own metadata/open is tolerated.
        let metadata = match fs::metadata(path) {
            Ok(m) => m,
            Err(error) => {
                eprintln!(
                    "chronicle: skipping {} (vanished or unreadable: {error})",
                    path.display()
                );
                return Ok(());
            }
        };
        let executable = {
            use std::os::unix::fs::PermissionsExt;
            metadata.permissions().mode() & 0o111 != 0
        };
        // One pass: stream the file into the engine while hashing exactly
        // the bytes stored. The key IS that hash, so there is no TOCTOU
        // window — a file modified mid-read simply yields a different
        // (still self-consistent) blob.
        let source = match fs::File::open(path) {
            Ok(f) => f,
            Err(error) => {
                eprintln!(
                    "chronicle: skipping {} (vanished or unreadable: {error})",
                    path.display()
                );
                return Ok(());
            }
        };
        let mut hashing = HashingReader {
            inner: source,
            hasher: Sha256::new(),
            length: 0,
        };
        let staged = database.stage_value(&mut hashing)?;
        let content_length = hashing.length;
        let content_hash = hashing.hasher.finalize();
        total_bytes += content_length;
        let content_hex = sha256::to_hex(&content_hash);

        // Dedup by identity: an already-stored blob makes the staged copy
        // dead space (reclaimed by consolidation) — nothing to delete.
        if !session_blobs.contains(&content_hash)
            && database.get(&blob_key(&content_hex))?.is_none()
        {
            blob_batch.put_staged(blob_key(&content_hex), staged, timestamp_milliseconds);
            session_blobs.insert(content_hash);
            new_blob_count += 1;
            pending_blobs += 1;
            if pending_blobs >= 64 {
                database.commit(&blob_batch)?;
                blob_batch = WriteBatch::new();
                pending_blobs = 0;
                // Once committed, database.get sees these blobs, so the set
                // only needs the CURRENT uncommitted batch — clearing it here
                // keeps peak memory O(64), not O(#new blobs) (F03 envelope).
                session_blobs.clear();
            }
        }

        entry_bytes.clear();
        entry_bytes.push(TREE_ENTRY_MARKER);
        varint::encode_u64(relative_path.len() as u64, &mut entry_bytes);
        entry_bytes.extend_from_slice(relative_path.as_bytes());
        entry_bytes.push(u8::from(executable));
        varint::encode_u64(content_length, &mut entry_bytes);
        entry_bytes.extend_from_slice(&content_hash);
        tree_hasher.update(&entry_bytes);
        spool.write_all(&entry_bytes)?;
        file_count += 1;
        Ok(())
    })?;

    entry_bytes.clear();
    entry_bytes.push(TREE_END_MARKER);
    varint::encode_u64(file_count, &mut entry_bytes);
    tree_hasher.update(&entry_bytes);
    spool.write_all(&entry_bytes)?;
    spool.flush()?;
    drop(spool);
    if !blob_batch.is_empty() {
        database.commit(&blob_batch)?;
    }
    let tree_hash = tree_hasher.finalize();
    let tree_hex = sha256::to_hex(&tree_hash);

    // Store the tree object as one value; the engine streams it in.
    if database.get(&tree_key(&tree_hex))?.is_none() {
        let mut spool_file = fs::File::open(spool_path)?;
        let staged = database.stage_value(&mut spool_file)?;
        let mut tree_batch = WriteBatch::new();
        tree_batch.put_staged(tree_key(&tree_hex), staged, timestamp_milliseconds);
        database.commit(&tree_batch)?;
    }

    // The atomic step: commit record + ref move together, protected by
    // optimistic concurrency against racing snapshotters. (Blobs and the
    // tree object are already durable and invisible-until-referenced.)
    loop {
        let snapshot = database.snapshot()?;
        let base_version = snapshot.as_ref().map(|s| s.version);
        let parent_sequence = match &snapshot {
            Some(s) => read_ref(s, MAIN_REF)?,
            None => 0,
        };
        let unchanged = match (&snapshot, parent_sequence) {
            (Some(s), parent) if parent > 0 => {
                let parent_commit = load_commit_from(s, parent)?;
                parent_commit.tree_hash == tree_hash
            }
            _ => false,
        };
        let sequence = parent_sequence + 1;
        let record = CommitRecord {
            sequence,
            parent_sequence,
            timestamp_milliseconds,
            tree_hash,
            message: message.to_string(),
        };
        let mut final_batch = WriteBatch::new();
        final_batch.put(
            commit_key(sequence),
            encode_commit(&record),
            timestamp_milliseconds,
        );
        final_batch.put(
            MAIN_REF.as_bytes().to_vec(),
            format!("{sequence:020}").into_bytes(),
            timestamp_milliseconds,
        );
        match database.commit_at(&final_batch, base_version) {
            Ok(_) => {
                return Ok(SnapshotOutcome {
                    sequence,
                    file_count,
                    total_bytes,
                    new_blob_count,
                    unchanged,
                });
            }
            Err(Error::Conflict { .. }) => {
                // A racing snapshotter usually; but the engine's ABA window
                // can also incorporate our batch while reporting Conflict —
                // if the ref already points at exactly our commit, done.
                if let Some(s) = database.snapshot()? {
                    let head = read_ref(&s, MAIN_REF)?;
                    if head > 0 {
                        if let Ok(existing) = load_commit_from(&s, head) {
                            if existing.tree_hash == tree_hash
                                && existing.timestamp_milliseconds == timestamp_milliseconds
                                && existing.message == message
                            {
                                return Ok(SnapshotOutcome {
                                    sequence: head,
                                    file_count,
                                    total_bytes,
                                    new_blob_count,
                                    unchanged,
                                });
                            }
                        }
                    }
                }
                continue;
            }
            Err(error) => return Err(error.into()),
        }
    }
}

/// Wraps a reader, hashing and counting exactly the bytes handed onward.
struct HashingReader<R: Read> {
    inner: R,
    hasher: Sha256,
    length: u64,
}

impl<R: Read> Read for HashingReader<R> {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let read = self.inner.read(buffer)?;
        self.hasher.update(&buffer[..read]);
        self.length += read as u64;
        Ok(read)
    }
}

// ---------------------------------------------------------------- queries

fn read_ref(snapshot: &ashdb::Snapshot, name: &str) -> Result<u64, DynError> {
    match snapshot.get(name.as_bytes())? {
        Some(record) => Ok(String::from_utf8(record.value.to_vec()?)?.parse::<u64>()?),
        None => Ok(0),
    }
}

fn load_commit_from(snapshot: &ashdb::Snapshot, sequence: u64) -> Result<CommitRecord, DynError> {
    let record = snapshot
        .get(&commit_key(sequence))?
        .ok_or_else(|| format!("commit {sequence} not found"))?;
    decode_commit(sequence, &record.value.to_vec()?)
}

pub fn resolve_sequence(database: &Database, spec: &str) -> Result<u64, DynError> {
    let snapshot = database.snapshot()?.ok_or("empty repository")?;
    if spec == "latest" {
        let sequence = read_ref(&snapshot, MAIN_REF)?;
        if sequence == 0 {
            return Err("empty repository".into());
        }
        return Ok(sequence);
    }
    Ok(spec.parse::<u64>()?)
}

pub fn load_commit(database: &Database, sequence: u64) -> Result<CommitRecord, DynError> {
    let snapshot = database.snapshot()?.ok_or("empty repository")?;
    load_commit_from(&snapshot, sequence)
}

/// Stream commits newest-first by following the parent chain from the ref,
/// one loaded at a time (F32: materializing every CommitRecord — each with
/// its message String — was O(#commits) memory, breaking the 16MB envelope).
/// The callback returns false to stop early.
pub fn for_each_commit_newest_first(
    database: &Database,
    mut visit: impl FnMut(&CommitRecord) -> Result<bool, DynError>,
) -> Result<(), DynError> {
    let Some(snapshot) = database.snapshot()? else {
        return Ok(());
    };
    let mut sequence = read_ref(&snapshot, MAIN_REF)?;
    while sequence != 0 {
        let commit = load_commit_from(&snapshot, sequence)?;
        let parent = commit.parent_sequence;
        // Parent must be strictly lower — the chain is monotonically
        // decreasing by construction. A tampered record whose parent points
        // at itself or forward would otherwise loop forever (B4 review); a
        // hard guard turns it into a loud error, not a hang.
        if parent >= sequence {
            return Err(format!(
                "commit {sequence} has non-decreasing parent {parent}: chain corrupt"
            )
            .into());
        }
        if !visit(&commit)? {
            break;
        }
        sequence = parent;
    }
    Ok(())
}

/// Stream a blob into `writer`, verifying the whole stream against its
/// content address (the key). The engine handles chunking and CRCs.
pub fn read_blob_into(
    snapshot: &ashdb::Snapshot,
    entry: &TreeEntry,
    writer: &mut dyn Write,
) -> Result<(), DynError> {
    let content_hex = sha256::to_hex(&entry.content_hash);
    let record = snapshot
        .get(&blob_key(&content_hex))?
        .ok_or_else(|| format!("blob {content_hex} missing"))?;
    if record.value.len() != entry.content_length {
        return Err(format!(
            "blob {content_hex}: {} bytes stored, {} expected",
            record.value.len(),
            entry.content_length
        )
        .into());
    }
    let mut hasher = Sha256::new();
    let mut reader = record.value.reader();
    let mut buffer = vec![0u8; 256 << 10];
    loop {
        let read = reader.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
        writer.write_all(&buffer[..read])?;
    }
    if hasher.finalize() != entry.content_hash {
        return Err(format!("blob {content_hex}: content hash mismatch").into());
    }
    Ok(())
}

/// Tree entry paths come from our own snapshots, but a tampered database
/// must never be able to write outside the output directory: reject
/// absolute paths and any special component.
fn validate_entry_path(path: &str) -> Result<(), DynError> {
    if path.is_empty() || path.starts_with('/') {
        return Err(format!("tree entry path {path:?} is empty or absolute").into());
    }
    if path
        .split('/')
        .any(|component| component == ".." || component == "." || component.is_empty())
    {
        return Err(format!("tree entry path {path:?} escapes the output directory").into());
    }
    Ok(())
}

/// Recursively remove orphan `.chronicle-restore-*.tmp` files left by a
/// crashed prior restore (B5 review). Only touches files with that reserved
/// prefix; never follows symlinks (uses read_dir + file_type, no traversal
/// into symlinked dirs).
fn reap_restore_temps(dir: &Path) -> Result<(), DynError> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        // error-tripwire: best-effort reap; absent/unreadable = nothing to do
        Err(_) => return Ok(()), // absent/unreadable: nothing to reap
    };
    for entry in entries.flatten() {
        let file_type = match entry.file_type() {
            Ok(t) => t,
            // error-tripwire: skip unstattable entry; reap is best-effort
            Err(_) => continue,
        };
        if file_type.is_dir() {
            reap_restore_temps(&entry.path())?;
        } else if entry
            .file_name()
            .to_str()
            .is_some_and(|name| name.starts_with(".chronicle-restore-") && name.ends_with(".tmp"))
        {
            // error-tripwire: orphan reap is best-effort; a survivor is reaped next run
            let _ = crate::fsops::remove_file(
                &entry.path(),
                "chronicle restore orphan temp reap, app-level file",
            );
        }
    }
    Ok(())
}

pub fn restore(
    database: &Database,
    sequence: u64,
    output_directory: &Path,
) -> Result<u64, DynError> {
    let commit = load_commit(database, sequence)?;
    let snapshot = database.snapshot()?.ok_or("empty repository")?;
    crate::fsops::create_dir_all(output_directory, "restore: output root")?;
    // Reap orphan restore temps from a PRIOR run killed mid-rename (B5
    // review): they carry the crashed run's pid, so this run's per-file
    // cleanup would never match them, and a later `snapshot` would otherwise
    // capture the junk. A restore owns its output tree, so any
    // `.chronicle-restore-*.tmp` present is dead litter — sweep it before we
    // write, keeping the crash contract (only reap-able garbage remains).
    reap_restore_temps(output_directory)?;
    let canonical_root = output_directory.canonicalize()?;
    let mut tree = TreeReader::open(&snapshot, &commit.tree_hash)?;
    let mut restored = 0u64;
    while let Some(entry) = tree.next_entry()? {
        validate_entry_path(&entry.path)?;
        let target = output_directory.join(&entry.path);
        if let Some(parent) = target.parent() {
            crate::fsops::create_dir_all(parent, "restore: parent directories of an entry")?;
            // A pre-existing symlink among the parent components would turn
            // a validated relative path into an escape; resolving the
            // parent pins every write inside the output directory.
            let canonical_parent = parent.canonicalize()?;
            if !canonical_parent.starts_with(&canonical_root) {
                return Err(format!(
                    "restore path {:?} escapes the output directory (symlinked parent?)",
                    entry.path
                )
                .into());
            }
        }
        // Write to a temp name, then atomically rename into place (F11): a
        // SIGKILL mid-stream otherwise leaves a truncated file at the final
        // name, byte-for-byte indistinguishable from a small complete one,
        // and a re-run's create_new then fails with a pathless EEXIST and no
        // resume. temp+rename also PRESERVES the symlink fence: create_new on
        // the temp refuses a planted temp, and rename REPLACES the target name
        // without following it, so a planted symlink at the leaf can never
        // redirect the write (a crash re-run cleanly overwrites the partial).
        let temp = target.with_file_name(format!(
            ".chronicle-restore-{}.{}.tmp",
            std::process::id(),
            restored
        ));
        // error-tripwire: stale temp is reaped by reap_restore_temps next run
        let _ = crate::fsops::remove_file(&temp, "chronicle restore own-pid temp cleanup");
        let mut file = crate::fsops::create_new_write(
            &temp,
            "chronicle restore temp O_EXCL, app-level file, not engine data",
        )?;
        read_blob_into(&snapshot, &entry, &mut file)?;
        if entry.executable {
            crate::fsops::set_mode(&temp, 0o755, "restore: preserve the executable bit")?;
        }
        crate::fsops::rename(&temp, &target, "chronicle restore publish, app-level file")?;
        restored += 1;
    }
    Ok(restored)
}

pub struct VerifyOutcome {
    pub commit_count: usize,
    pub entry_count: u64,
    pub blob_count: usize,
    pub total_bytes: u64,
}

fn hex_to_hash(hex: &str) -> Result<[u8; 32], DynError> {
    if hex.len() != 64 {
        return Err(format!("bad content hash length: {}", hex.len()).into());
    }
    let mut out = [0u8; 32];
    for (i, byte) in out.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16)?;
    }
    Ok(out)
}

/// Full integrity audit of the repository, streaming throughout and in O(1)
/// memory — each object is scanned ONCE from its keyspace and every set that
/// once grew with the repository is gone (F03: verified_blobs / list_commits
/// were O(#blobs) / O(#commits), which could not fit the 16MB envelope on a
/// large repo). Three keyspace passes:
///   1. every `blob/<hash>` — stream and re-hash, must equal its key (content
///      address); this is the byte-level integrity check.
///   2. every `tree/<hash>` — TreeReader verifies the tree's own content
///      address as it streams, and each entry's blob must exist.
///   3. every `commit/<seq>` — its tree must exist.
pub fn verify(database: &Database) -> Result<VerifyOutcome, DynError> {
    let snapshot = database.snapshot()?.ok_or("empty repository")?;
    let mut buffer = vec![0u8; 64 << 10];

    // Pass 1: blob byte integrity, each blob exactly once.
    let mut blob_count = 0usize;
    let mut total_bytes = 0u64;
    for record in snapshot.range(Some(b"blob/"), Some(b"blob0")) {
        let record = record?;
        let key = String::from_utf8(record.key)?;
        let hex = key.strip_prefix("blob/").ok_or("bad blob key")?;
        let mut hasher = Sha256::new();
        let mut reader = record.value.reader();
        let mut length = 0u64;
        loop {
            let read = reader.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            hasher.update(&buffer[..read]);
            length += read as u64;
        }
        if sha256::to_hex(&hasher.finalize()) != hex {
            return Err(format!("blob {hex} content hash mismatch").into());
        }
        blob_count += 1;
        total_bytes += length;
    }

    // Pass 2: tree integrity + referenced blobs exist.
    let mut entry_count = 0u64;
    for record in snapshot.range(Some(b"tree/"), Some(b"tree0")) {
        let record = record?;
        let key = String::from_utf8(record.key)?;
        let tree_hash = hex_to_hash(key.strip_prefix("tree/").ok_or("bad tree key")?)?;
        let mut tree = TreeReader::open(&snapshot, &tree_hash)?;
        while let Some(entry) = tree.next_entry()? {
            entry_count += 1;
            let blob_hex = sha256::to_hex(&entry.content_hash);
            if database.get(&blob_key(&blob_hex))?.is_none() {
                return Err(format!("tree {} references missing blob {blob_hex}", key).into());
            }
        }
    }

    // Pass 3: commit trees exist.
    let mut commit_count = 0usize;
    for record in snapshot.range(Some(b"commit/"), Some(b"commit0")) {
        let record = record?;
        let key = String::from_utf8(record.key)?;
        let sequence: u64 = key
            .strip_prefix("commit/")
            .ok_or("bad commit key")?
            .parse()?;
        let commit = decode_commit(sequence, &record.value.to_vec()?)?;
        let tree_hex = sha256::to_hex(&commit.tree_hash);
        if database.get(&tree_key(&tree_hex))?.is_none() {
            return Err(format!("commit {sequence} references missing tree {tree_hex}").into());
        }
        commit_count += 1;
    }

    Ok(VerifyOutcome {
        commit_count,
        entry_count,
        blob_count,
        total_bytes,
    })
}

pub enum DiffLine {
    Added(String),
    Removed(String),
    Modified(String),
}

/// Streaming diff between two tree objects: a merge walk over two
/// TreeReaders in canonical order. O(one entry per side) memory.
pub fn diff_tree_readers(
    older: &mut TreeReader<'_>,
    newer: &mut TreeReader<'_>,
    emit: &mut dyn FnMut(DiffLine),
) -> Result<(), DynError> {
    let mut older_entry = older.next_entry()?;
    let mut newer_entry = newer.next_entry()?;
    loop {
        match (&older_entry, &newer_entry) {
            (Some(o), Some(n)) => match compare_tree_paths(&o.path, &n.path) {
                std::cmp::Ordering::Less => {
                    emit(DiffLine::Removed(o.path.clone()));
                    older_entry = older.next_entry()?;
                }
                std::cmp::Ordering::Greater => {
                    emit(DiffLine::Added(n.path.clone()));
                    newer_entry = newer.next_entry()?;
                }
                std::cmp::Ordering::Equal => {
                    if o.content_hash != n.content_hash || o.executable != n.executable {
                        emit(DiffLine::Modified(n.path.clone()));
                    }
                    older_entry = older.next_entry()?;
                    newer_entry = newer.next_entry()?;
                }
            },
            (Some(o), None) => {
                emit(DiffLine::Removed(o.path.clone()));
                older_entry = older.next_entry()?;
            }
            (None, Some(n)) => {
                emit(DiffLine::Added(n.path.clone()));
                newer_entry = newer.next_entry()?;
            }
            (None, None) => return Ok(()),
        }
    }
}
