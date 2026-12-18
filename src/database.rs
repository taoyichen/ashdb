//! The database handle. Stateless besides its path and options: every
//! operation re-derives state from the directory, so a process killed at any
//! point leaves nothing to repair — only garbage for gc().

use std::collections::{BTreeMap, HashSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use crate::batch::{Op, WriteBatch};
use crate::directory::{
    self, SEGMENT_DIRECTORY_NAME, TEMPORARY_DIRECTORY_NAME, VLOG_DIRECTORY_NAME,
};
use crate::error::{Error, Result};
use crate::format::{self, ExternalDescriptor, RawRecord, Span};
use crate::fsops;
use crate::manifest::{self, RunMetadata};
use crate::segment::Segment;
use crate::view::Record;
use crate::view::{KWayMerge, Snapshot};
use crate::vlog::{VlogFile, VlogWriter};
use crate::writer::SnapshotWriter;

/// Pick the adjacent run pair to merge (DESIGN.md §4b). Size-tiered: the
/// newest adjacent pair whose sizes are within `ratio` of each other —
/// similar-size runs merging is what produces the geometric run ladder and
/// O(ratio × log db) amortized rewrites per byte. (A round-3 review
/// simulation proved the previous "globally cheapest pair" policy degraded
/// to O(db) amortized: the tiny L0 was always cheapest to fold into its
/// neighbor, rewriting that neighbor every commit.) Fallback when no pair
/// is similar (a strict ladder that still exceeds the budget): the
/// smallest combined pair. Caller guarantees at least two runs.
fn select_merge_pair(runs: &[RunMetadata], ratio: u64) -> usize {
    for index in 0..runs.len() - 1 {
        let smaller = runs[index].file_len.min(runs[index + 1].file_len);
        let larger = runs[index].file_len.max(runs[index + 1].file_len);
        if larger <= smaller.saturating_mul(ratio) {
            return index;
        }
    }
    let mut best_index = 0;
    let mut best_bytes = u64::MAX;
    for index in 0..runs.len() - 1 {
        let combined = runs[index]
            .file_len
            .saturating_add(runs[index + 1].file_len);
        if combined < best_bytes {
            best_bytes = combined;
            best_index = index;
        }
    }
    best_index
}

/// Vlogs to rewrite during a merge (DESIGN.md §10e): small ones (below
/// cap/ratio) and sparse ones (live fraction below 1/ratio). Copying their
/// live bytes into a fresh vlog is what keeps the vlog population
/// proportional to external data — small/sparse logs climb the geometric
/// ladder, full-and-dense ones are never touched again.
fn select_vlogs_to_consolidate(
    inputs: &[&RunMetadata],
    directory: &Path,
    vlog_cap_bytes: u64,
    ratio: u64,
) -> std::collections::BTreeSet<String> {
    let mut live_by_vlog: BTreeMap<String, u64> = BTreeMap::new();
    for run in inputs {
        for (path, live_bytes) in &run.vlog_references {
            *live_by_vlog.entry(path.clone()).or_default() += live_bytes;
        }
    }
    let mut marked = std::collections::BTreeSet::new();
    for (path, live_bytes) in live_by_vlog {
        let Ok(metadata) = fs::metadata(directory.join(&path)) else {
            continue; // vanished: the merge will fail loudly on read
        };
        let file_len = metadata.len();
        // live_bytes is a heuristic hint: two keys may alias one staged
        // value, so the recorded sum can exceed the vlog's data. Clamp.
        let live_bytes = live_bytes.min(file_len);
        let small = file_len < vlog_cap_bytes / ratio;
        let sparse = live_bytes.saturating_mul(ratio) < file_len;
        if small || sparse {
            marked.insert(path);
        }
    }
    marked
}

#[derive(Debug, Clone)]
pub struct Options {
    /// Target uncompressed block size; a block is cut once it reaches this.
    pub block_target_bytes: usize,
    /// Newest valid versions kept by gc(); older ones are deleted.
    /// Clamped to at least 1 by open_with — 0 would let gc delete the
    /// latest valid version.
    pub keep_versions: usize,
    /// Age before gc() deletes tmp files, invalid visible files, old valid
    /// versions and unreferenced segments. Guards files another live writer,
    /// reader or migration may still be using. NOT lower-clamped: small
    /// values are the necessary lever for tests and torture storms, and
    /// grace = 0 deliberately disables liveness protection entirely (§6c).
    /// The production default is 1h; a tiny grace in production is an operator
    /// error, not something the engine second-guesses (P02).
    pub garbage_collection_grace: Duration,
    /// Commit retry attempts before giving up under contention.
    pub max_commit_retries: u32,
    /// Maximum number of runs; an over-budget commit merges adjacent run
    /// pairs (size-tiered, DESIGN.md §4b) until back within budget. Read
    /// amplification is capped by this. Clamped to at least 1; 1 degenerates
    /// to a full rewrite per commit (the phase-one behavior).
    pub max_runs: usize,
    /// Two adjacent runs merge when the larger is at most this multiple of
    /// the smaller. Higher ratio = fewer, larger merges (lower write
    /// amplification, more short-term space). Clamped to at least 2.
    pub merge_size_ratio: u64,
    /// Values at or above this size are externalized into vlog files
    /// (DESIGN.md §10a); smaller values stay inline in segment blocks.
    pub extent_threshold_bytes: usize,
    /// A vlog file is sealed and rolled when its data reaches this size.
    pub vlog_cap_bytes: u64,
    /// CRC-verification block size inside vlog files.
    pub vlog_block_bytes: u32,
}

impl Options {
    /// Clamp every field to a safe range (M2/T5). The exhaustive destructure
    /// WITHOUT `..` is the mechanical hook: adding a field to Options fails to
    /// compile until a validation decision is made here, so the clamp list can
    /// never silently fall behind the struct (four historical clamp-gap bugs).
    /// grace has NO lower clamp — small values are a necessary test/storm tool
    /// (grace = 0 disables liveness protection by design, §6c); production
    /// misuse is an operator error, documented on the field (P02).
    fn validated(self) -> Options {
        let Options {
            block_target_bytes,
            keep_versions,
            garbage_collection_grace,
            max_commit_retries,
            max_runs,
            merge_size_ratio,
            extent_threshold_bytes,
            vlog_cap_bytes,
            vlog_block_bytes,
        } = self;
        // keep_versions = 0 would let gc delete the latest valid version.
        let keep_versions = keep_versions.max(1);
        // max_runs = 0 would make the merge loop index out of bounds.
        let max_runs = max_runs.max(1);
        // ratio < 2 merges nothing meaningfully (larger <= smaller*ratio).
        let merge_size_ratio = merge_size_ratio.max(2);
        // A vlog must hold several externalized values without one-byte rolls;
        // and the extent threshold must sit well under the cap so a value
        // spans few vlogs. vlog_block_bytes drives per-block CRC granularity.
        let block_target_bytes = block_target_bytes.max(4 << 10);
        let vlog_block_bytes = vlog_block_bytes.clamp(4 << 10, 16 << 20);
        let extent_threshold_bytes = extent_threshold_bytes.max(4 << 10);
        let vlog_cap_bytes = vlog_cap_bytes.max((extent_threshold_bytes as u64).saturating_mul(4));
        Options {
            block_target_bytes,
            keep_versions,
            garbage_collection_grace,
            max_commit_retries,
            max_runs,
            merge_size_ratio,
            extent_threshold_bytes,
            vlog_cap_bytes,
            vlog_block_bytes,
        }
    }
}

impl Default for Options {
    fn default() -> Self {
        Options {
            block_target_bytes: 64 << 10,
            keep_versions: 2,
            garbage_collection_grace: Duration::from_secs(3600),
            max_commit_retries: 1000,
            max_runs: 8,
            merge_size_ratio: 3,
            extent_threshold_bytes: 256 << 10,
            vlog_cap_bytes: 2 << 30,
            vlog_block_bytes: 1 << 20,
        }
    }
}

#[derive(Debug, Default)]
pub struct GarbageCollectionReport {
    /// True when segment collection was skipped because unresolved invalid
    /// version files were present (fail-closed; see garbage_collect).
    pub segment_pass_skipped: bool,
    pub removed_old_versions: usize,
    pub removed_invalid: usize,
    /// Segments/vlogs quarantined into trash/ this round (two-phase reaping
    /// phase 1). They are physically deleted by a later purge_trash.
    pub removed_segments: usize,
    pub removed_vlogs: usize,
    pub removed_tmp: usize,
    /// trash/ entries physically deleted (two-phase reaping phase 2).
    pub purged_from_trash: usize,
    /// trash/ entries healed back because they became referenced again.
    pub healed_from_trash: usize,
    pub latest: Option<u64>,
}

/// Cache of the last opened snapshot, keyed by manifest identity. A version
/// NUMBER alone is not identity — a retracted number can be reused by a
/// later writer — so the manifest file's (inode, length) pins the exact
/// immutable file. Saves a full manifest + per-segment open on every read
/// when the database hasn't moved (the dominant cost of read-heavy
/// workloads; a 65k-file chronicle snapshot performs 65k dedup point-gets).
struct CachedSnapshot {
    version: u64,
    inode: u64,
    file_len: u64,
    snapshot: Arc<Snapshot>,
}

/// A value staged into vlog files ahead of its commit (DESIGN.md §10d).
/// Carries only the descriptor; the bytes already live (sealed or pending
/// seal) in the handle's staging vlogs. Dropping a StagedValue never
/// deletes anything — unreferenced spans are dead space reclaimed by
/// consolidation, unreferenced files by gc.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StagedValue {
    pub(crate) descriptor: ExternalDescriptor,
    /// The handle that staged this value. Staging vlogs are handle-owned and
    /// sealed via that handle's state, so committing a StagedValue through a
    /// different handle is terminal (DESIGN.md §10d T2, F26).
    pub(crate) handle_id: u64,
}

impl StagedValue {
    pub fn len(&self) -> u64 {
        self.descriptor.total_len
    }

    pub fn is_empty(&self) -> bool {
        self.descriptor.total_len == 0
    }
}

/// The handle's current (unsealed) staging vlog. Values staged by this
/// handle pack into it; it seals on cap or on first reference by a commit.
struct StagingState {
    writer: VlogWriter,
    relative_path: String,
    /// When this vlog's mtime was last refreshed. Kept with the vlog, not
    /// per call, so a file that lives across many short stages still gets
    /// its liveness signal (DESIGN.md §10d).
    last_heartbeat: SystemTime,
}

/// In-merge liveness heartbeat (DESIGN.md §4 rule 3; re-audit #2). Carried
/// through the STREAMING merge/copy loops so every file this commit will
/// reference is touched at least every grace/4 — beating only BETWEEN merge
/// pairs lets a single long streaming merge exceed grace, and a concurrent
/// gc then reaps the batch's sealed staged vlog out from under a live
/// writer (terminal StagedValueExpired; the F04-class loss). One beat site,
/// one trigger condition — the mutation fixture for the regression test
/// anchors on the condition below.
struct MergeHeartbeat<'a> {
    database: &'a Database,
    /// The batch's sealed staged vlogs (handle-owned, silent unless beaten).
    staged_vlogs: &'a [PathBuf],
    interval: Duration,
    last_beat: std::time::Instant,
}

impl<'a> MergeHeartbeat<'a> {
    fn new(database: &'a Database, staged_vlogs: &'a [PathBuf]) -> MergeHeartbeat<'a> {
        let interval = database.options.garbage_collection_grace / 4;
        MergeHeartbeat {
            database,
            staged_vlogs,
            interval,
            last_beat: std::time::Instant::now(),
        }
    }

    /// Refresh every to-be-referenced file if grace/4 elapsed since the last
    /// beat. Cheap when idle (one monotonic-clock read per record/chunk).
    /// Best-effort: the pre-publish liveness protocol is the enforcement
    /// point — a file already reaped surfaces there as the terminal error.
    fn beat(&mut self, created_segments: &[PathBuf], created_vlogs: &[PathBuf]) {
        if self.interval.is_zero() || self.last_beat.elapsed() < self.interval {
            return;
        }
        self.beat_now(created_segments, created_vlogs);
    }

    /// Unconditional beat, called right BEFORE an output file's
    /// finish/seal: the fsync tail cannot heartbeat, so enter it with every
    /// referenced file's silence ≈ 0 (§4 rule 3; round-2 re-audit #E — the
    /// silence bound is grace/4 + one record IO + one fsync, and this beat
    /// is what keeps the fsync term from stacking on a nearly-expired
    /// interval).
    fn beat_now(&mut self, created_segments: &[PathBuf], created_vlogs: &[PathBuf]) {
        if self.interval.is_zero() {
            return;
        }
        for path in self
            .staged_vlogs
            .iter()
            .chain(created_segments.iter())
            .chain(created_vlogs.iter())
        {
            // error-tripwire: advisory beat; the publish protocol enforces
            let _ = self.database.refresh_liveness(path);
        }
        self.last_beat = std::time::Instant::now();
    }
}

/// Process-global so two handles in one process can never mint the same
/// file name (see Database::create_unique).
static NAME_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Process-global handle identity: stamped onto every StagedValue so a
/// cross-handle commit is detectable (DESIGN.md §10d T2, F26).
static HANDLE_COUNTER: AtomicU64 = AtomicU64::new(0);

/// The classes of file created through `create_unique` (DESIGN.md §6b — the
/// closed liveness-contract table). The mechanical hook (made real by the
/// 2026-08 re-audit, #3 — it was previously a decorative debug_assert):
/// adding a variant is a compile error until BOTH its directory
/// (`Database::class_location`) and its reap pass (`reap_pass`) are decided,
/// `all()` is the reaper's literal work list so the decision is EXECUTED,
/// and `create_unique` derives the creation directory from the class — a
/// file can no longer be created somewhere its class is not reaped from.
/// spec-conformance additionally diffs these variants against the §6b rows.
/// (Two §6b rows are NOT created here: VersionManifest is published by
/// hard_link and reaped by the version-file passes; a StagingVlog that seals
/// mid-life keeps its identity — sealing is a state change, not a new file —
/// so its liveness while sealed-awaiting-commit is enforced by the
/// pre-publish protocol, not a separate class.)
/// Defines the enum AND the reaper's work list from ONE list of names, so
/// "a variant that is not in the reap plan" is INEXPRESSIBLE (round-3
/// re-audit, cluster K: with a hand-written array, a new variant could
/// satisfy every exhaustive match and still be left out of the plan — the
/// paired test could not turn red for a variant it did not know about).
/// The remaining decisions — which directory, which pass — stay exhaustive
/// matches, so a new name still cannot compile until both are made.
macro_rules! file_classes {
    ($( $(#[$meta:meta])* $variant:ident ),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub(crate) enum FileClass {
            $( $(#[$meta])* $variant, )+
        }

        impl FileClass {
            /// Every variant — the §6b row set and the reaper's literal work
            /// list, generated from the macro's name list.
            fn all() -> &'static [FileClass] {
                &[ $( FileClass::$variant, )+ ]
            }
        }
    };
}

file_classes! {
    TemporaryManifest,
    Segment,
    /// The handle's staging vlog (heartbeats in stage_value; sealed on cap
    /// or first reference, after which it awaits its commit).
    StagingVlog,
    /// Attempt-owned consolidation output (deleted if never published).
    ConsolidationVlog,
}

impl FileClass {
    /// Which gc pass reaps this class (the exhaustive arm demanded by §6b).
    fn reap_pass(self) -> ReapPass {
        match self {
            FileClass::TemporaryManifest => ReapPass::UnconditionalAfterGrace,
            FileClass::Segment | FileClass::StagingVlog | FileClass::ConsolidationVlog => {
                ReapPass::ReferencedSet
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ReapPass {
    /// tmp/ litter: age past grace is the whole rule.
    UnconditionalAfterGrace,
    /// segment/ + vlog/: outside the referenced-set AND past grace.
    ReferencedSet,
}

pub struct Database {
    directory: PathBuf,
    temporary_directory: PathBuf,
    segment_directory: PathBuf,
    vlog_directory: PathBuf,
    trash_directory: PathBuf,
    options: Options,
    /// Nanoseconds since the epoch at open: separates this handle's names
    /// from every other process and every restart.
    name_epoch: u128,
    /// This handle's identity, stamped onto its StagedValues (F26).
    handle_id: u64,
    cached_snapshot: Mutex<Option<CachedSnapshot>>,
    staging: Mutex<Option<StagingState>>,
    /// Vlog paths (relative) this handle lost to an IO failure during append
    /// or seal, with the real cause. A commit referencing one returns the
    /// honest StagingLost, never StagedValueExpired (F19).
    poisoned_vlogs: Mutex<std::collections::HashMap<String, String>>,
}

impl Database {
    pub fn open(directory: impl Into<PathBuf>) -> Result<Database> {
        Self::open_with(directory, Options::default())
    }

    pub fn open_with(directory: impl Into<PathBuf>, options: Options) -> Result<Database> {
        let options = options.validated();
        let directory = directory.into();
        fsops::create_dir_all(
            &directory.join(TEMPORARY_DIRECTORY_NAME),
            "open: tmp/ skeleton",
        )?;
        fsops::create_dir_all(
            &directory.join(SEGMENT_DIRECTORY_NAME),
            "open: segment/ skeleton",
        )?;
        fsops::create_dir_all(&directory.join(VLOG_DIRECTORY_NAME), "open: vlog/ skeleton")?;
        fsops::create_dir_all(
            &directory.join(directory::TRASH_DIRECTORY_NAME),
            "open: trash/ skeleton",
        )?;
        // Persist the (possibly just-created) directory entries themselves:
        // without this, power loss after the first acked commit could drop
        // the whole database directory from its parent.
        let directory = directory.canonicalize()?;
        directory::fsync_directory(&directory)?;
        if let Some(parent) = directory.parent() {
            directory::fsync_directory(parent)?;
        }
        let temporary_directory = directory.join(TEMPORARY_DIRECTORY_NAME);
        let segment_directory = directory.join(SEGMENT_DIRECTORY_NAME);
        let vlog_directory = directory.join(VLOG_DIRECTORY_NAME);
        let trash_directory = directory.join(directory::TRASH_DIRECTORY_NAME);
        Ok(Database {
            directory,
            temporary_directory,
            segment_directory,
            vlog_directory,
            trash_directory,
            options,
            name_epoch: SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0),
            handle_id: HANDLE_COUNTER.fetch_add(1, Ordering::Relaxed),
            cached_snapshot: Mutex::new(None),
            staging: Mutex::new(None),
            poisoned_vlogs: Mutex::new(std::collections::HashMap::new()),
        })
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    /// Newest valid version, or None on an empty database. The returned
    /// Snapshot holds open fds for the manifest's every segment: an immutable
    /// consistent view regardless of concurrent commits or gc.
    pub fn snapshot(&self) -> Result<Option<Arc<Snapshot>>> {
        Ok(self.latest_with_max()?.0)
    }

    fn cache_probe(&self, version: u64, path: &Path) -> Option<Arc<Snapshot>> {
        let metadata = fs::metadata(path).ok()?;
        let (inode, file_len) = {
            use std::os::unix::fs::MetadataExt;
            (metadata.ino(), metadata.len())
        };
        let cache = self.cached_snapshot.lock().ok()?;
        let cached = cache.as_ref()?;
        (cached.version == version && cached.inode == inode && cached.file_len == file_len)
            .then(|| Arc::clone(&cached.snapshot))
    }

    fn cache_store(&self, version: u64, path: &Path, snapshot: &Arc<Snapshot>) {
        let Ok(metadata) = fs::metadata(path) else {
            return;
        };
        let (inode, file_len) = {
            use std::os::unix::fs::MetadataExt;
            (metadata.ino(), metadata.len())
        };
        if let Ok(mut cache) = self.cached_snapshot.lock() {
            *cache = Some(CachedSnapshot {
                version,
                inode,
                file_len,
                snapshot: Arc::clone(snapshot),
            });
        }
    }

    /// Recovery with the snapshot cache in front: newest valid version (or
    /// None) plus max_version_seen. Same skip/rescan semantics as the
    /// uncached recovery scan (DESIGN.md §5).
    fn latest_with_max(&self) -> Result<(Option<Arc<Snapshot>>, u64)> {
        'rescan: for _ in 0..8 {
            let scan = directory::scan_directory(&self.directory)?;
            for (version, path) in &scan.versions {
                if let Some(hit) = self.cache_probe(*version, path) {
                    return Ok((Some(hit), scan.max_version_seen));
                }
                match Snapshot::open_version(&self.directory, path, *version) {
                    Ok(snapshot) => {
                        let snapshot = Arc::new(snapshot);
                        self.cache_store(*version, path, &snapshot);
                        return Ok((Some(snapshot), scan.max_version_seen));
                    }
                    Err(Error::Corrupt(_)) => continue,
                    Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                        if path.exists() {
                            // Torn group: a referenced file is missing. It may
                            // be in trash/ mid-reap (heal it back), OR this
                            // NotFound raced a concurrent heal/GC that already
                            // restored it. Attempt the heal, then ALWAYS retry
                            // the open once — skipping to an older version only
                            // when the retry ALSO fails means a genuinely torn
                            // group; skipping on a transient NotFound would
                            // drop a valid newer version's records under a
                            // blind commit (review finding).
                            self.heal_referenced_from_trash(path);
                            // The retry MUST mirror the initial arm's
                            // fail-closed discipline: only NotFound/Corrupt is
                            // a genuinely torn group (skip to older); any other
                            // IO error (EMFILE under fd pressure, EIO on the
                            // remote medium) must propagate, or a transient
                            // failure here would skip a VALID newer version and
                            // a blind commit would drop its records (round-2
                            // review — the round-1 fix's own regression).
                            match Snapshot::open_version(&self.directory, path, *version) {
                                Ok(snapshot) => {
                                    let snapshot = Arc::new(snapshot);
                                    self.cache_store(*version, path, &snapshot);
                                    return Ok((Some(snapshot), scan.max_version_seen));
                                }
                                Err(Error::Corrupt(_)) => continue,
                                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                                    continue
                                }
                                Err(e) => return Err(e),
                            }
                        }
                        // The version file itself vanished (concurrent gc):
                        // the listing is stale. Rescan from scratch — never
                        // walk DOWN a stale list to an older version, which
                        // would serve a superseded snapshot (F25).
                        continue 'rescan;
                    }
                    Err(e) => return Err(e),
                }
            }
            return Ok((None, scan.max_version_seen));
        }
        Err(Error::Io(std::io::Error::other(
            "directory churning faster than it can be scanned",
        )))
    }

    pub fn get(&self, key: &[u8]) -> Result<Option<Record>> {
        match self.snapshot()? {
            Some(s) => s.get(key),
            None => Ok(None),
        }
    }

    /// Stream a value into the handle's staging vlogs (DESIGN.md §10d).
    /// The bytes are written immediately (packing with other staged values);
    /// the returned StagedValue carries only the descriptor for a later
    /// `WriteBatch::put_staged`. A periodic mtime touch marks the staging
    /// vlog as live for gc; a staged value should still be committed within
    /// the grace period, and a commit referencing a reaped vlog fails
    /// terminally with StagedValueExpired — never silently, never as a
    /// Conflict that would retry a dead descriptor.
    pub fn stage_value(&self, reader: &mut dyn std::io::Read) -> Result<StagedValue> {
        let mut staging = self.lock_staging();
        let mut spans: Vec<Span> = Vec::new();
        let mut total_len = 0u64;
        let mut buffer = vec![0u8; 256 << 10];
        let mut span_start: Option<u64> = None;
        // Vlogs this single value has already sealed by rolling at the cap:
        // still referenced by the descriptor being built, so they get the
        // same heartbeat as the open writer (§6b StagingVlog row).
        let mut rolled: Vec<PathBuf> = Vec::new();
        // Liveness heartbeat (DESIGN.md §10d): gc distinguishes a live
        // stager from a crashed one only by mtime, and appends buffer for a
        // whole block before touching the file — so refresh it explicitly.
        let heartbeat_interval = self.options.garbage_collection_grace / 4;
        loop {
            let read = reader.read(&mut buffer).map_err(Error::Io)?;
            if read == 0 {
                break;
            }
            if let Some(state) = staging.as_mut() {
                if !heartbeat_interval.is_zero()
                    && state.last_heartbeat.elapsed().unwrap_or_default() >= heartbeat_interval
                {
                    // A failed refresh: NotFound means gc reaped our
                    // still-open staging vlog (the bytes go to an unlinked
                    // inode) — drop it and surface StagedValueExpired (F29).
                    // Any other kind (EMFILE/EIO) is transient and the vlog is
                    // fine: propagate as Io, keeping the classification narrow
                    // (F35), and do NOT drop the healthy writer.
                    let writer_path = state.writer.path.clone();
                    match self.refresh_liveness(&writer_path) {
                        Ok(()) => {}
                        Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                            *staging = None;
                            return Err(Error::StagedValueExpired);
                        }
                        Err(other) => return Err(other),
                    }
                    for path in &rolled {
                        // error-tripwire: advisory beat; publish open enforces
                        let _ = self.refresh_liveness(path);
                    }
                    state.last_heartbeat = SystemTime::now();
                }
            }
            let state = self.staging_writer(&mut staging)?;
            if span_start.is_none() {
                span_start = Some(state.writer.data_len());
            }
            let append_result = state.writer.append(&buffer[..read]);
            if let Err(error) = append_result {
                // Append failed part-way (ENOSPC/EIO). Recover-seal the
                // flushed prefix so StagedValues fully within it stay
                // committable; if recovery fails, poison the vlog so any
                // commit referencing it gets the HONEST StagingLost, never
                // StagedValueExpired ("gc reaped it") — the F19 misdiagnosis.
                let cause = error.to_string();
                let taken = staging.take().expect("staging present at append failure");
                let relative = taken.relative_path.clone();
                // error-tripwire: cause kept; failed recovery poisons the vlog
                if taken.writer.recover_seal().is_err() {
                    self.poison_vlog(&relative, &cause);
                }
                return Err(Error::StagingLost(cause));
            }
            total_len += read as u64;
            if state.writer.data_len() >= self.options.vlog_cap_bytes {
                // Roll: close the open span, seal the full vlog, start anew.
                let start = span_start.take().expect("open span at roll");
                let relative_path = state.relative_path.clone();
                let end = state.writer.data_len();
                spans.push(Span {
                    vlog_path: relative_path.clone(),
                    offset: start,
                    len: end - start,
                });
                let state = staging.take().expect("staging present at roll");
                let sealed_path = state.writer.path.clone();
                if let Err(error) = state.writer.seal() {
                    // The rolled vlog never became durable: poison it so the
                    // commit referencing this span fails honestly (F19).
                    self.poison_vlog(&relative_path, &error.to_string());
                    return Err(Error::StagingLost(error.to_string()));
                }
                rolled.push(sealed_path);
            }
        }
        if let Some(start) = span_start {
            let state = staging.as_ref().expect("staging present at close");
            spans.push(Span {
                vlog_path: state.relative_path.clone(),
                offset: start,
                len: state.writer.data_len() - start,
            });
        }
        Ok(StagedValue {
            descriptor: ExternalDescriptor { total_len, spans },
            handle_id: self.handle_id,
        })
    }

    fn staging_writer<'a>(
        &self,
        staging: &'a mut Option<StagingState>,
    ) -> Result<&'a mut StagingState> {
        if staging.is_none() {
            let (file, path, name) = self.create_unique(FileClass::StagingVlog, "vlog")?;
            let writer = VlogWriter::create(file, path, self.options.vlog_block_bytes)?;
            *staging = Some(StagingState {
                writer,
                relative_path: format!("{VLOG_DIRECTORY_NAME}/{name}"),
                last_heartbeat: SystemTime::now(),
            });
        }
        Ok(staging.as_mut().expect("staging just ensured"))
    }

    /// Resolve a batch for commit: oversized inline puts are staged (the
    /// bytes are already in memory; they spool out once, and CAS retries
    /// reuse the descriptors), then any staging vlog the batch references
    /// is sealed — seal-on-first-reference (DESIGN.md §10d).
    fn resolve_batch(&self, batch: &WriteBatch) -> Result<Option<WriteBatch>> {
        // Terminal ownership + loss checks BEFORE any work (runs once per
        // commit, not per retry): a StagedValue from another handle can never
        // be sealed here (F26), and a vlog this handle already lost to IO
        // must fail as the honest StagingLost, never as a reaped-vlog
        // StagedValueExpired (F19).
        for op in batch.ops.values() {
            if let Op::PutStaged { staged, .. } = op {
                if staged.handle_id != self.handle_id {
                    return Err(Error::StagedValueForeignHandle);
                }
                if let Ok(poisoned) = self.poisoned_vlogs.lock() {
                    for span in &staged.descriptor.spans {
                        if let Some(cause) = poisoned.get(&span.vlog_path) {
                            return Err(Error::StagingLost(cause.clone()));
                        }
                    }
                }
            }
        }
        // Only rebuild the batch when something actually needs staging, and
        // then stage straight from the caller's bytes — a blanket clone
        // would double peak memory for exactly the large values vlogs
        // exist to stream (round-4 review).
        let needs_staging = batch.ops.values().any(|op| {
            matches!(op, Op::Put { value, .. } if value.len() >= self.options.extent_threshold_bytes)
        });
        let resolved = if needs_staging {
            let mut rebuilt = WriteBatch::new();
            for (key, op) in batch.ops.iter() {
                let replacement = match op {
                    Op::Put { value, ts } if value.len() >= self.options.extent_threshold_bytes => {
                        let staged =
                            self.stage_value(&mut std::io::Cursor::new(value.as_slice()))?;
                        Op::PutStaged { staged, ts: *ts }
                    }
                    other => other.clone(),
                };
                rebuilt.ops.insert(key.clone(), replacement);
            }
            rebuilt
        } else {
            // Nothing to stage: the caller's batch is used as-is.
            let mut staging = self.lock_staging();
            self.seal_if_referenced(batch, &mut staging)?;
            return Ok(None);
        };
        let mut staging = self.lock_staging();
        self.seal_if_referenced(&resolved, &mut staging)?;
        Ok(Some(resolved))
    }

    /// Seal the current staging vlog if `batch` references it: a vlog must
    /// be immutable before any manifest can name it (DESIGN.md §10d).
    fn seal_if_referenced(
        &self,
        batch: &WriteBatch,
        staging: &mut Option<StagingState>,
    ) -> Result<()> {
        let Some(state) = staging.as_ref() else {
            return Ok(());
        };
        let referenced = batch.ops.values().any(|op| {
            matches!(op, Op::PutStaged { staged, .. }
                if staged.descriptor.spans.iter().any(|s| s.vlog_path == state.relative_path))
        });
        if referenced {
            let state = staging.take().expect("staging present at seal");
            let relative = state.relative_path.clone();
            if let Err(error) = state.writer.seal() {
                // The vlog this batch references never became durable: poison
                // it so the commit fails honestly as StagingLost, not as a
                // reaped-vlog StagedValueExpired (F19).
                self.poison_vlog(&relative, &error.to_string());
                return Err(Error::StagingLost(error.to_string()));
            }
        }
        Ok(())
    }

    /// Blind-write commit (upsert semantics): publish the batch as a new L0
    /// run on top of whatever the newest version is (or compact if the run
    /// budget is exhausted), retrying on races. Returns the new version.
    pub fn commit(&self, batch: &WriteBatch) -> Result<u64> {
        self.commit_loop(batch, false)
    }

    /// Merge all runs into one segment (dropping tombstones) and publish.
    /// Just a large commit: same protocol, same crash-safety, safe to run
    /// from a cron job or any process at any time.
    pub fn compact(&self) -> Result<u64> {
        self.commit_loop(&WriteBatch::new(), true)
    }

    fn commit_loop(&self, batch: &WriteBatch, force_compact: bool) -> Result<u64> {
        let resolved = self.resolve_batch(batch)?;
        let batch = resolved.as_ref().unwrap_or(batch);
        let mut attempts = 0u32;
        loop {
            let (latest, max_version_seen) = self.latest_with_max()?;
            match self.attempt(
                batch,
                latest.as_deref(),
                max_version_seen + 1,
                force_compact,
            ) {
                Ok(v) => return Ok(v),
                Err(Error::Conflict { .. }) => {
                    attempts += 1;
                    if attempts >= self.options.max_commit_retries {
                        return Err(Error::Conflict {
                            attempted: max_version_seen + 1,
                        });
                    }
                }
                Err(e) => return Err(e),
            }
        }
    }

    /// OCC commit: succeeds only if the newest valid version still equals
    /// `expected_base` (None = empty database). On Conflict the caller
    /// re-runs its read-modify-write logic. Snapshot read + commit_at gives
    /// serializable transactions.
    pub fn commit_at(&self, batch: &WriteBatch, expected_base: Option<u64>) -> Result<u64> {
        let resolved = self.resolve_batch(batch)?;
        let batch = resolved.as_ref().unwrap_or(batch);
        let (latest, max_version_seen) = self.latest_with_max()?;
        let base_v = latest.as_deref().map(|s| s.version);
        if base_v != expected_base {
            return Err(Error::Conflict {
                attempted: max_version_seen + 1,
            });
        }
        self.attempt(batch, latest.as_deref(), max_version_seen + 1, false)
    }

    /// Where files of `class` live: (absolute directory, relative prefix).
    /// Exhaustive — a new FileClass variant fails to compile here until its
    /// directory is decided. This is half of the §6b hook (WHERE a class
    /// lives); `reap_pass` is the other half (HOW it is reaped); `all()`
    /// makes `garbage_collect` execute both.
    fn class_location(&self, class: FileClass) -> (&Path, &'static str) {
        match class {
            FileClass::TemporaryManifest => (&self.temporary_directory, TEMPORARY_DIRECTORY_NAME),
            FileClass::Segment => (&self.segment_directory, SEGMENT_DIRECTORY_NAME),
            FileClass::StagingVlog | FileClass::ConsolidationVlog => {
                (&self.vlog_directory, VLOG_DIRECTORY_NAME)
            }
        }
    }

    /// O_EXCL with a fresh name per try: never opens an existing inode, so a
    /// leftover from a SIGKILLed writer with our (reused) pid — which may
    /// still be hard-linked to a published version file — can never be
    /// truncated through this path. Also arbitrates two Database handles sharing
    /// a pid.
    ///
    /// The directory is DERIVED from the class (§6b): a file is always
    /// created in the directory its class is reaped from, so creation and
    /// reaping cannot disagree (re-audit #3 — previously the caller passed
    /// both and nothing tied them together).
    fn create_unique(&self, class: FileClass, ext: &str) -> Result<(File, PathBuf, String)> {
        let (in_directory, _) = self.class_location(class);
        loop {
            // Names must never be REUSED, not merely unique among live
            // files: gc can unlink a file whose name a long-lived
            // descriptor still records, and a later file with the same name
            // would silently serve different bytes (round-2 review). The
            // epoch stamp separates processes and restarts, the global
            // counter separates handles and threads within a process.
            let name = format!(
                "{}.{}.{}.{ext}",
                std::process::id(),
                self.name_epoch,
                NAME_COUNTER.fetch_add(1, Ordering::Relaxed)
            );
            let path = in_directory.join(&name);
            match fsops::create_new_write(
                &path,
                "create_unique: sole engine file-creation site (§6b class fixes the reap rule)",
            ) {
                Ok(f) => return Ok((f, path, name)),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(Error::Io(e)),
            }
        }
    }

    /// Lock the staging state, recovering from a poisoned mutex — a panic
    /// while staging (e.g. a caller-supplied reader that unwinds) must never
    /// permanently wedge every commit on the handle (F13). Recovery SEALS the
    /// surviving staging vlog rather than dropping it: an already-returned
    /// StagedValue may reference that still-open unsealed vlog, and dropping
    /// it would make its commit fail as StagedValueExpired (B3 review). A seal
    /// makes its durable bytes committable; if the seal fails, the vlog is
    /// poisoned so those commits fail honestly as StagingLost, never Expired.
    fn lock_staging(&self) -> std::sync::MutexGuard<'_, Option<StagingState>> {
        match self.staging.lock() {
            Ok(guard) => guard,
            Err(poisoned) => {
                let mut guard = poisoned.into_inner();
                if let Some(state) = guard.take() {
                    let relative = state.relative_path.clone();
                    if let Err(error) = state.writer.seal() {
                        self.poison_vlog(&relative, &error.to_string());
                    }
                }
                guard
            }
        }
    }

    /// Record a staging vlog lost to an IO failure, with its real cause (F19).
    fn poison_vlog(&self, relative_path: &str, cause: &str) {
        if let Ok(mut poisoned) = self.poisoned_vlogs.lock() {
            poisoned
                .entry(relative_path.to_string())
                .or_insert_with(|| cause.to_string());
        }
    }

    /// The ONLY site that refreshes a file's liveness signal (§6b, R5).
    /// Touching a file we own and are about to reference must not fail
    /// silently — a failed touch is direct evidence the file was reaped.
    fn refresh_liveness(&self, path: &Path) -> Result<()> {
        let file = File::open(path)?;
        fsops::set_modified(
            &file,
            SystemTime::now(),
            "refresh_liveness: the §6b liveness signal",
        )?;
        Ok(())
    }

    /// Atomic quarantine (§6 two-phase reaping, phase 1): rename into
    /// trash/ and restart the grace clock — rename preserves mtime, and an
    /// un-touched trash entry would be instantly purge-eligible.
    fn quarantine(&self, path: &Path) -> Result<()> {
        let name = path
            .file_name()
            .ok_or_else(|| Error::Corrupt("quarantine of a nameless path".into()))?;
        let target = self.trash_directory.join(name);
        fsops::rename(path, &target, "quarantine: §6 two-phase reaping phase 1")?;
        // Best-effort clock restart: if the trash entry vanished already
        // (concurrent purge), there is nothing left to protect.
        // error-tripwire: vanished trash entry has nothing left to protect
        let _ = File::open(&target).and_then(|f| {
            fsops::set_modified(
                &f,
                SystemTime::now(),
                "quarantine: restart the trash grace clock",
            )
        });
        Ok(())
    }

    /// A version file opened NotFound because a segment/vlog it references is
    /// missing: try to heal each referenced file back from trash/. Returns
    /// true if anything was healed, so the caller retries the open once.
    fn heal_referenced_from_trash(&self, version_path: &Path) -> bool {
        let Ok(Some(references)) = Self::manifest_refs(version_path) else {
            return false;
        };
        let mut healed = false;
        for relative in references {
            if !self.directory.join(&relative).exists()
                && Self::heal_from_trash(&self.directory, &relative)
            {
                healed = true;
            }
        }
        healed
    }

    /// Heal a quarantined file back to its original location (§5/§6): the
    /// self-repair half of two-phase reaping. Idempotent under races — the
    /// loser of two concurrent heals sees NotFound and re-stats the origin.
    pub(crate) fn heal_from_trash(directory: &Path, relative: &str) -> bool {
        let Some(name) = Path::new(relative).file_name().and_then(|n| n.to_str()) else {
            return false;
        };
        let Some(_origin) = directory::trash_origin(name) else {
            return false;
        };
        let from = directory.join(directory::TRASH_DIRECTORY_NAME).join(name);
        let to = directory.join(relative);
        // error-tripwire: the loser of two concurrent heals re-stats the origin
        fsops::rename(
            &from,
            &to,
            "heal_from_trash: §5/§6 self-repair out of trash",
        )
        .is_ok()
            || to.exists()
    }

    /// Delete files an unpublished attempt owns (attempt() cleanup — not a
    /// reaping path; ownership rules in DESIGN.md §4/§10d).
    fn discard_unpublished(&self, paths: &[PathBuf]) {
        for path in paths {
            // error-tripwire: leftovers of a failed attempt are gc's job if this fails
            let _ = fsops::remove_file(
                path,
                "discard_unpublished: attempt-owned, never published (§4)",
            );
        }
    }

    /// Pre-publish liveness protocol (DESIGN.md §4). For every file the
    /// about-to-be-published manifest references — this batch's staged vlogs
    /// (handle-owned) and the attempt's FINAL created files (surviving
    /// segments + consolidation vlogs a final descriptor still points to;
    /// chain intermediates are excluded by the caller, re-audit #11) — stat
    /// the old mtime, refresh liveness, then read `now` AFTER the touch. A
    /// touch that fails means the file was already reaped: terminal
    /// `StagedValueExpired` for a staged vlog, `Conflict` for an
    /// attempt-owned file (§4 rule 1 — never a harmless skip: every file
    /// here IS in the final manifest). If any file had been silent for >=
    /// grace/2 (so a gc pass may have armed its grace/4 rename window), wait
    /// grace/4 on the MONOTONIC clock and re-stat ALL of them: if a file
    /// vanished or moved to trash the reaper won the race and we abort;
    /// otherwise our refreshed mtime beat its recheck and it will not reap.
    /// Healthy files (silent < grace/2 — heartbeated or freshly written)
    /// pay nothing.
    fn publish_liveness_protocol(
        &self,
        staged_vlogs: &[PathBuf],
        final_created: &[PathBuf],
        target: u64,
    ) -> Result<()> {
        let grace = self.options.garbage_collection_grace;
        let now_silence = |old: std::io::Result<SystemTime>| -> Duration {
            old.ok()
                .and_then(|old| SystemTime::now().duration_since(old).ok())
                .unwrap_or_default()
        };

        // Staged vlogs must OPEN (footer valid): covers reaped, never-sealed
        // and truncated in one check (F01). They are handle-owned and may be
        // old (staged long before this commit), so they drive the wait.
        let mut max_silence = Duration::ZERO;
        for path in staged_vlogs {
            match VlogFile::open(path) {
                Ok(_) => {}
                Err(Error::Corrupt(_)) => return Err(Error::StagedValueExpired),
                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                    return Err(Error::StagedValueExpired)
                }
                Err(other) => return Err(other),
            }
            let before = fs::metadata(path).and_then(|m| m.modified());
            match self.refresh_liveness(path) {
                Ok(()) => {}
                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                    return Err(Error::StagedValueExpired)
                }
                Err(other) => return Err(other),
            }
            max_silence = max_silence.max(now_silence(before));
        }
        // Attempt-owned FINAL files were created in this attempt with
        // in-merge heartbeats, so their silence is ~0 and they never drive
        // the wait. ANY touch failure — including NotFound — loses the
        // commit as a Conflict retry: each of these files is in the final
        // manifest, so a missing one is reap evidence, and publishing over
        // it would ship a manifest with a hole (re-audit #11 — the old
        // `continue` did exactly that, caught only by the post-publish
        // self-validation at the cost of invalid-version litter).
        for path in final_created {
            let before = fs::metadata(path).and_then(|m| m.modified());
            match self.refresh_liveness(path) {
                Ok(()) => max_silence = max_silence.max(now_silence(before)),
                // error-tripwire: §4 rule 1 — any touch failure = Conflict
                Err(_) => return Err(Error::Conflict { attempted: target }),
            }
        }

        // grace = 0 disables liveness protection entirely (test/storm mode,
        // DESIGN.md §6c). Otherwise, a referenced file silent >= grace/2 may
        // have armed a gc reaper: close its grace/4 window on the MONOTONIC
        // clock (jump-immune), then re-verify the staged vlogs still exist
        // and were not quarantined.
        if grace.is_zero() || max_silence < grace / 2 {
            return Ok(());
        }
        // Monotonic sleep, NOT a busy-spin: thread::sleep is monotonic-clock
        // based (jump-immune) and yields the core. This path is rare (a
        // staged value committed in the (grace/2, grace) window) but at
        // production grace the wait is minutes — spinning would peg the
        // single-vCPU pod (review finding).
        std::thread::sleep(grace / 4);
        for path in staged_vlogs {
            match VlogFile::open(path) {
                Ok(_) => {}
                Err(Error::Corrupt(_)) => return Err(Error::StagedValueExpired),
                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                    return Err(Error::StagedValueExpired)
                }
                Err(other) => return Err(other),
            }
        }
        // §4 rule 2 re-stats ALL files after the wait, not only the staged
        // vlogs (re-audit — the created files were previously skipped): a
        // final-referenced attempt file the reaper won is a Conflict.
        for path in final_created {
            match fs::metadata(path) {
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    return Err(Error::Conflict { attempted: target })
                }
                Err(e) => return Err(Error::Io(e)),
            }
        }
        Ok(())
    }

    /// One publication attempt implementing DESIGN.md §4:
    /// [segment] → fsync(segment file) → fsync(segment/) → manifest tmp → fsync →
    /// link(tmp, db.vN) → fsync(directory) → ABA check.
    fn attempt(
        &self,
        batch: &WriteBatch,
        base: Option<&Snapshot>,
        target: u64,
        force_compact: bool,
    ) -> Result<u64> {
        let mut created_segments: Vec<PathBuf> = Vec::new();
        let mut created_vlogs: Vec<PathBuf> = Vec::new();
        let mut created_tmp: Option<PathBuf> = None;
        let mut published = false;
        let result = self.attempt_inner(
            batch,
            base,
            target,
            force_compact,
            &mut created_segments,
            &mut created_vlogs,
            &mut created_tmp,
            &mut published,
        );
        // The tmp manifest entry is garbage either way once we return. The
        // segments are garbage ONLY if the manifest was never published: once
        // link() succeeded a segment is reachable from a version file and
        // a concurrent writer may already have cloned it into a descendant
        // commit — deleting it here would invalidate their acked commit
        // (review finding). Post-publish leftovers are gc's job, guarded by
        // the referenced-set.
        if let Some(t) = &created_tmp {
            self.discard_unpublished(std::slice::from_ref(t));
        }
        // error-tripwire: gates cleanup only; the error propagates unchanged
        if result.is_err() && !published {
            // Consolidation vlogs are attempt-owned exactly like segments
            // (staging vlogs are NOT — they belong to the handle).
            let owned: Vec<PathBuf> = created_segments
                .iter()
                .chain(created_vlogs.iter())
                .cloned()
                .collect();
            self.discard_unpublished(&owned);
        }
        result
    }

    /// Write the batch as an L0 segment. Returns its RunMetadata.
    fn write_l0_segment(
        &self,
        batch: &WriteBatch,
        created_segments: &mut Vec<PathBuf>,
    ) -> Result<RunMetadata> {
        let (file, segment_path, segment_name) =
            self.create_unique(FileClass::Segment, "segment")?;
        created_segments.push(segment_path);
        let mut writer = SnapshotWriter::new(file, self.options.block_target_bytes)?;
        // By reference: a batch may carry multi-MB values, and cloning each
        // record would double the peak memory of every large commit.
        for (key, operation) in batch.iter_operations() {
            match operation {
                Op::Put { value, ts } => writer.add_raw(key, value, *ts, false, false)?,
                Op::PutStaged { staged, ts } => {
                    let descriptor = format::encode_descriptor(&staged.descriptor);
                    writer.add_raw(key, &descriptor, *ts, false, true)?;
                }
                Op::Delete => writer.add_raw(key, &[], 0, true, false)?,
            }
        }
        let metadata = writer.finish()?;
        Ok(RunMetadata {
            path: format!("{SEGMENT_DIRECTORY_NAME}/{segment_name}"),
            file_len: metadata.file_len,
            record_count: metadata.record_count,
            bounds: metadata.bounds,
            vlog_references: metadata.vlog_references,
        })
    }

    /// k+1-way merge of batch + all runs into one segment, tombstones
    /// dropped. Returns None when the merged result is empty.
    fn write_compacted_segment(
        &self,
        batch: &WriteBatch,
        base: Option<&Snapshot>,
        created_segments: &mut Vec<PathBuf>,
        created_vlogs: &mut Vec<PathBuf>,
        heartbeat: &mut MergeHeartbeat<'_>,
    ) -> Result<Option<RunMetadata>> {
        let (file, segment_path, segment_name) =
            self.create_unique(FileClass::Segment, "segment")?;
        created_segments.push(segment_path.clone());
        let mut consolidation: Option<(VlogWriter, String)> = None;
        let mut writer = SnapshotWriter::new(file, self.options.block_target_bytes)?;
        {
            let mut inputs: Vec<Box<dyn Iterator<Item = Result<RawRecord>> + '_>> =
                vec![Box::new(batch.iter_raw())];
            if let Some(s) = base {
                for segment in s.segments() {
                    inputs.push(Box::new(segment.range_raw(None, None)));
                }
            }
            // Full compaction rewrites EVERY external value into fresh
            // vlogs (DESIGN.md §10e): that is the only way intra-vlog dead
            // space — bytes of overwritten/deleted values — is reclaimed,
            // and it leaves the run referencing a minimal vlog set.
            let consolidate_everything: std::collections::BTreeSet<String> = base
                .map(|s| {
                    s.run_metadata()
                        .iter()
                        .flat_map(|m| m.vlog_references.iter().map(|(path, _)| path.clone()))
                        .collect()
                })
                .unwrap_or_default();
            let merge = KWayMerge::new(inputs);
            for record in merge {
                // In-stream heartbeat (§4 rule 3): per-record checkpoint so
                // one long compaction cannot silence the batch's files.
                heartbeat.beat(created_segments, created_vlogs);
                let record = record?;
                // Full merge = bottom of the tree: tombstones die here.
                if !record.tombstone {
                    let value = if record.external {
                        self.rewrite_marked_spans(
                            &record.value,
                            &consolidate_everything,
                            &mut consolidation,
                            created_segments,
                            created_vlogs,
                            base,
                            heartbeat,
                        )?
                    } else {
                        record.value
                    };
                    writer.add_raw(&record.key, &value, record.ts, false, record.external)?;
                }
            }
        }
        // Pre-fsync beat (§4 rule 3): the finish/seal tail cannot heartbeat.
        heartbeat.beat_now(created_segments, created_vlogs);
        let metadata = writer.finish()?;
        if let Some((consolidation_writer, _)) = consolidation.take() {
            consolidation_writer.seal()?;
        }
        if metadata.record_count == 0 {
            // error-tripwire: unpublished attempt-owned file; gc reaps it if this fails
            let _ = fsops::remove_file(
                &segment_path,
                "empty merge result: attempt-owned segment, never published (§4)",
            );
            created_segments.pop();
            return Ok(None);
        }
        Ok(Some(RunMetadata {
            path: format!("{SEGMENT_DIRECTORY_NAME}/{segment_name}"),
            file_len: metadata.file_len,
            record_count: metadata.record_count,
            bounds: metadata.bounds,
            vlog_references: metadata.vlog_references,
        }))
    }

    /// Two-way merge of adjacent runs (newer shadows older) into one
    /// segment. Tombstones are preserved unless the pair includes the oldest
    /// run — dropping them earlier would resurrect values in older runs
    /// (DESIGN.md §4b). Returns None when the merged result is empty.
    #[allow(clippy::too_many_arguments)] // merge context; a struct would obscure the flow
    fn merge_run_pair(
        &self,
        newer: &RunMetadata,
        older: &RunMetadata,
        drop_tombstones: bool,
        consolidate: &std::collections::BTreeSet<String>,
        created_segments: &mut Vec<PathBuf>,
        created_vlogs: &mut Vec<PathBuf>,
        pinned: Option<&Snapshot>,
        heartbeat: &mut MergeHeartbeat<'_>,
    ) -> Result<Option<RunMetadata>> {
        let newer_segment = Segment::open(&self.directory.join(&newer.path))?;
        let older_segment = Segment::open(&self.directory.join(&older.path))?;
        let mut consolidation: Option<(VlogWriter, String)> = None;
        let (file, segment_path, segment_name) =
            self.create_unique(FileClass::Segment, "segment")?;
        created_segments.push(segment_path.clone());
        let mut writer = SnapshotWriter::new(file, self.options.block_target_bytes)?;
        {
            let inputs: Vec<Box<dyn Iterator<Item = Result<RawRecord>> + '_>> = vec![
                Box::new(newer_segment.range_raw(None, None)),
                Box::new(older_segment.range_raw(None, None)),
            ];
            for record in KWayMerge::new(inputs) {
                // In-stream heartbeat (§4 rule 3): per-record checkpoint so
                // one long pair-merge cannot silence the batch's files —
                // beating only between pairs was the re-audit #2 loss.
                heartbeat.beat(created_segments, created_vlogs);
                let record = record?;
                if drop_tombstones && record.tombstone {
                    continue;
                }
                // External descriptors normally move as-is (free); spans in
                // marked vlogs are rewritten into a consolidation vlog so
                // the vlog population stays proportional to live bytes.
                let value = if record.external {
                    self.rewrite_marked_spans(
                        &record.value,
                        consolidate,
                        &mut consolidation,
                        created_segments,
                        created_vlogs,
                        pinned,
                        heartbeat,
                    )?
                } else {
                    record.value
                };
                writer.add_raw(
                    &record.key,
                    &value,
                    record.ts,
                    record.tombstone,
                    record.external,
                )?;
            }
        }
        // Pre-fsync beat (§4 rule 3): the finish/seal tail cannot heartbeat.
        heartbeat.beat_now(created_segments, created_vlogs);
        let metadata = writer.finish()?;
        if let Some((consolidation_writer, _)) = consolidation.take() {
            consolidation_writer.seal()?;
        }
        if metadata.record_count == 0 {
            // error-tripwire: unpublished attempt-owned file; gc reaps it if this fails
            let _ = fsops::remove_file(
                &segment_path,
                "empty merge result: attempt-owned segment, never published (§4)",
            );
            created_segments.pop();
            return Ok(None);
        }
        Ok(Some(RunMetadata {
            path: format!("{SEGMENT_DIRECTORY_NAME}/{segment_name}"),
            file_len: metadata.file_len,
            record_count: metadata.record_count,
            bounds: metadata.bounds,
            vlog_references: metadata.vlog_references,
        }))
    }

    /// Copy the live bytes of marked spans into a fresh consolidation vlog,
    /// returning the rewritten descriptor. Unmarked spans keep pointing at
    /// their existing vlogs (descriptor moves stay free).
    #[allow(clippy::too_many_arguments)]
    fn rewrite_marked_spans(
        &self,
        descriptor_bytes: &[u8],
        consolidate: &std::collections::BTreeSet<String>,
        consolidation: &mut Option<(VlogWriter, String)>,
        created_segments: &[PathBuf],
        created_vlogs: &mut Vec<PathBuf>,
        pinned: Option<&Snapshot>,
        heartbeat: &mut MergeHeartbeat<'_>,
    ) -> Result<Vec<u8>> {
        let descriptor = format::decode_descriptor(descriptor_bytes)?;
        if !descriptor
            .spans
            .iter()
            .any(|span| consolidate.contains(&span.vlog_path))
        {
            return Ok(descriptor_bytes.to_vec());
        }
        let mut spans = Vec::with_capacity(descriptor.spans.len());
        let mut buffer = vec![0u8; 256 << 10];
        for span in &descriptor.spans {
            if !consolidate.contains(&span.vlog_path) {
                spans.push(span.clone());
                continue;
            }
            // Read through the base snapshot's already-open, validated
            // handle: those fds are what make a merge immune to concurrent
            // gc (DESIGN.md §10c). Opening by path would turn the designed
            // race into a hard error.
            let source = match pinned.and_then(|s| s.pinned_vlog(&span.vlog_path)) {
                Some(vlog) => vlog,
                None => Arc::new(VlogFile::open(&self.directory.join(&span.vlog_path))?),
            };
            // Copy the live bytes, rolling at the cap exactly like staging
            // so a consolidation vlog never exceeds vlog_cap_bytes.
            let mut copied = 0u64;
            let mut open_span: Option<(String, u64, u64)> = None; // (path, offset, len)
            while copied < span.len {
                // In-stream heartbeat (§4 rule 3): per-chunk checkpoint —
                // a single huge external value can stream past grace.
                heartbeat.beat(created_segments, created_vlogs);
                if consolidation.is_none() {
                    let (file, path, name) =
                        self.create_unique(FileClass::ConsolidationVlog, "vlog")?;
                    created_vlogs.push(path.clone());
                    let writer = VlogWriter::create(file, path, self.options.vlog_block_bytes)?;
                    *consolidation = Some((writer, format!("{VLOG_DIRECTORY_NAME}/{name}")));
                }
                let (writer, relative_path) = consolidation.as_mut().expect("consolidation vlog");
                let room = self
                    .options
                    .vlog_cap_bytes
                    .saturating_sub(writer.data_len());
                let take = buffer
                    .len()
                    .min((span.len - copied) as usize)
                    .min(room.max(1) as usize);
                let offset = writer.data_len();
                source.read_at(&mut buffer[..take], span.offset + copied)?;
                writer.append(&buffer[..take])?;
                // Chunking is an IO detail: record ONE span per contiguous
                // stretch in a consolidation vlog. A span per copy chunk
                // would inflate descriptors by len/buffer and fragment
                // sequential reads (round-2/3 review).
                match &mut open_span {
                    Some((path, _, length)) if path == relative_path => *length += take as u64,
                    slot => {
                        if let Some((path, offset, length)) = slot.take() {
                            spans.push(Span {
                                vlog_path: path,
                                offset,
                                len: length,
                            });
                        }
                        *slot = Some((relative_path.clone(), offset, take as u64));
                    }
                }
                copied += take as u64;
                if writer.data_len() >= self.options.vlog_cap_bytes {
                    // Pre-fsync beat (§4 rule 3): a cap roll seals (fsyncs)
                    // a FULL vlog — enter that stall with silence ≈ 0.
                    heartbeat.beat_now(created_segments, created_vlogs);
                    let (writer, _) = consolidation.take().expect("consolidation vlog at roll");
                    writer.seal()?;
                }
            }
            if let Some((path, offset, length)) = open_span.take() {
                spans.push(Span {
                    vlog_path: path,
                    offset,
                    len: length,
                });
            }
        }
        Ok(format::encode_descriptor(&ExternalDescriptor {
            total_len: descriptor.total_len,
            spans,
        }))
    }

    #[allow(clippy::too_many_arguments)] // commit context; a struct would obscure the protocol steps
    fn attempt_inner(
        &self,
        batch: &WriteBatch,
        base: Option<&Snapshot>,
        target: u64,
        force_compact: bool,
        created_segments: &mut Vec<PathBuf>,
        created_vlogs: &mut Vec<PathBuf>,
        created_tmp: &mut Option<PathBuf>,
        published: &mut bool,
    ) -> Result<u64> {
        let base_run_metadata: &[RunMetadata] = base.map(|s| s.run_metadata()).unwrap_or(&[]);

        // Every vlog this batch's staged values name, absolute. These files
        // are handle-owned and were sealed before this attempt; during a
        // long merge below they get the same grace/4 heartbeat as the
        // attempt-owned files so a slow merge cannot let gc reap a vlog this
        // commit is about to reference (§6b StagingVlog row, F04).
        let staged_vlogs: Vec<PathBuf> = {
            let mut set: Vec<PathBuf> = Vec::new();
            for op in batch.ops.values() {
                if let Op::PutStaged { staged, .. } = op {
                    for span in &staged.descriptor.spans {
                        let p = self.directory.join(&span.vlog_path);
                        if !set.contains(&p) {
                            set.push(p);
                        }
                    }
                }
            }
            set
        };

        // In-merge heartbeat (F04, re-audit #2): threaded through the
        // STREAMING loops of the merge/compaction functions below, so every
        // to-be-referenced file's max silence stays ≤ grace/4 even inside
        // one long merge (§4 rule 3 — beating only between merge pairs let
        // a single long pair-merge exceed grace and lose the staged vlog to
        // a concurrent gc).
        let mut heartbeat = MergeHeartbeat::new(self, &staged_vlogs);

        let mut metas: Vec<RunMetadata> = Vec::new();
        if force_compact {
            // None = empty database: manifest with no runs.
            if let Some(meta) = self.write_compacted_segment(
                batch,
                base,
                created_segments,
                created_vlogs,
                &mut heartbeat,
            )? {
                metas.push(meta);
            }
        } else {
            if !batch.is_empty() {
                metas.push(self.write_l0_segment(batch, created_segments)?);
            }
            metas.extend(base_run_metadata.iter().cloned());
            // Tiered partial compaction (DESIGN.md §4b): merge the newest
            // size-similar adjacent pair until back within the run budget. Small runs
            // merge with each other and grow geometrically before ever
            // touching a large base run — the base is NOT rewritten per
            // over-budget commit.
            while metas.len() > self.options.max_runs {
                let pair_index = select_merge_pair(&metas, self.options.merge_size_ratio);
                let includes_oldest = pair_index + 2 == metas.len();
                let consolidate = select_vlogs_to_consolidate(
                    &[&metas[pair_index], &metas[pair_index + 1]],
                    &self.directory,
                    self.options.vlog_cap_bytes,
                    self.options.merge_size_ratio,
                );
                match self.merge_run_pair(
                    &metas[pair_index],
                    &metas[pair_index + 1],
                    includes_oldest,
                    &consolidate,
                    created_segments,
                    created_vlogs,
                    base,
                    &mut heartbeat,
                ) {
                    Ok(Some(merged)) => {
                        metas[pair_index] = merged;
                        metas.remove(pair_index + 1);
                    }
                    Ok(None) => {
                        metas.remove(pair_index + 1);
                        metas.remove(pair_index);
                    }
                    Err(Error::Corrupt(_)) => {
                        // Degraded mode (DESIGN.md §4b): a corrupt block in
                        // some run blocks the merge. Publish over budget so
                        // writes stay available; reads of the damaged range
                        // and explicit compact() still fail loudly.
                        break;
                    }
                    Err(Error::Io(error)) if error.kind() == std::io::ErrorKind::NotFound => {
                        // A base run's segment vanished: gc harvested it
                        // while we were stalled on a stale base. The same
                        // race elsewhere in the protocol resolves as
                        // Conflict-and-retry from a fresh listing — a hard
                        // error here would wedge callers on a self-healing
                        // condition (review finding).
                        return Err(Error::Conflict { attempted: target });
                    }
                    Err(error) => return Err(error),
                }
            }
        }

        // The vlog/ and segment/ dirents must be durable before a manifest
        // can reference any file in them (DESIGN.md §4 step 2). A shared
        // "dirty" flag cannot express that safely — one thread's claim
        // starves another about to publish (round-3 review) — so simply
        // fsync each directory whenever the version references it. One extra
        // fsync on commits carrying external values; none on purely inline.
        if metas.iter().any(|meta| !meta.vlog_references.is_empty()) {
            directory::fsync_directory(&self.vlog_directory)?;
        }
        if !created_segments.is_empty() {
            directory::fsync_directory(&self.segment_directory)?;
        }

        // The "will be referenced" set (§4 rule 1, re-audit #11): only files
        // the FINAL manifest names — surviving segments plus vlogs a final
        // descriptor still points to. Chain intermediates (created, then
        // merged away) are excluded by construction, so the protocol can
        // treat NotFound on ANY of its files as what it is — evidence of a
        // reap — instead of guessing "superseded intermediate" and
        // publishing a manifest with a hole.
        let final_relative: HashSet<&str> = metas
            .iter()
            .map(|meta| meta.path.as_str())
            .chain(
                metas
                    .iter()
                    .flat_map(|meta| meta.vlog_references.iter().map(|(path, _)| path.as_str())),
            )
            .collect();
        let final_created: Vec<PathBuf> = created_segments
            .iter()
            .chain(created_vlogs.iter())
            .filter(|path| {
                path.strip_prefix(&self.directory)
                    .ok()
                    .and_then(|relative| relative.to_str())
                    .is_some_and(|relative| final_relative.contains(relative))
            })
            .cloned()
            .collect();

        // Pre-publish liveness protocol (DESIGN.md §4): every file this
        // manifest will reference must be provably alive and openable at the
        // publish instant, and must remain so through gc's reaping window.
        self.publish_liveness_protocol(&staged_vlogs, &final_created, target)?;

        let bytes = manifest::encode(&metas);
        let (mut temporary_file, tmp_path, _) =
            self.create_unique(FileClass::TemporaryManifest, "tmp")?;
        *created_tmp = Some(tmp_path.clone());
        temporary_file.write_all(&bytes)?;
        temporary_file.sync_all()?; // durable, still invisible

        // Pre-link staleness check: if a valid version >= target already
        // exists, our base is stale — bail as a Conflict BEFORE publishing.
        // This shrinks the post-link ABA window to the gap between this
        // check and the link.
        if target > 0 && self.shadowed_by_higher_valid(target - 1)? {
            return Err(Error::Conflict { attempted: target });
        }

        let created_relative: Vec<String> = created_segments
            .iter()
            .filter_map(|path| {
                path.strip_prefix(&self.directory)
                    .ok()
                    .and_then(|p| p.to_str())
                    .map(String::from)
            })
            .collect();

        let target_path = self.directory.join(directory::version_file_name(target));
        match fsops::hard_link(
            &tmp_path,
            &target_path,
            "version publish = the link-CAS commit point (§4 step 5)",
        ) {
            Ok(()) => {
                *published = true;
                directory::fsync_directory(&self.directory)?; // publication itself durable
                                                              // Version-number-reuse (ABA) guard: gc may have freed our
                                                              // target number while we were stalled, letting the link
                                                              // succeed *below* newer valid versions. Such a commit would
                                                              // be acked yet permanently shadowed — UNLESS the higher
                                                              // version descends from ours (a fast writer stacked on us
                                                              // inside this window): then our data is incorporated and
                                                              // the commit genuinely succeeded; reporting Conflict would
                                                              // make the caller apply it twice (round-3 review finding).
                                                              // Retraction stays manifest-only; the segments may be
                                                              // referenced by that descendant (see attempt()).
                if self.shadowed_by_higher_valid(target)? {
                    if self.incorporated_by_descendant(target, &created_relative)? {
                        return Ok(target);
                    }
                    // error-tripwire: a failed retraction leaves an invalid version gc reaps
                    let _ = fsops::remove_file(
                        &target_path,
                        "ABA retraction: unlink our own just-published manifest (§4 step 6)",
                    );
                    return Err(Error::Conflict { attempted: target });
                }
                // Post-publish self-validation: the group must actually
                // open. Catches a gc that harvested our segment while we
                // were stalled in the publish window. The invalid manifest
                // is left in place — deleting it would regress max_version_seen
                // (round-1 invariant); it is skipped by readers and cleaned
                // by gc once commits grow past it.
                match Snapshot::open_version(&self.directory, &target_path, target) {
                    Ok(snapshot) => {
                        // The next read will want exactly this version:
                        // cache the validated open instead of repeating it.
                        self.cache_store(target, &target_path, &Arc::new(snapshot));
                        Ok(target)
                    }
                    Err(Error::Corrupt(_)) => Err(Error::Conflict { attempted: target }),
                    Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                        Err(Error::Conflict { attempted: target })
                    }
                    Err(e) => Err(e),
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                Err(Error::Conflict { attempted: target })
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                // Our tmp manifest was reaped: we stalled past the gc grace
                // between writing it and linking. Every analogous stall
                // resolves as Conflict-and-retry; this one must too.
                Err(Error::Conflict { attempted: target })
            }
            Err(e) => Err(Error::Io(e)),
        }
    }

    /// True if any version file above `target` references one of the
    /// segments this commit just created — i.e. a descendant writer based
    /// itself on our published version before our ABA check ran. (A
    /// descendant that already compacted our segment away in the same
    /// window would evade this test; the pre-link staleness check makes
    /// that double-narrow window all but unreachable, and blind upserts
    /// re-applied by a retry are idempotent.)
    fn incorporated_by_descendant(&self, target: u64, created_relative: &[String]) -> Result<bool> {
        if created_relative.is_empty() {
            return Ok(false);
        }
        let scan = directory::scan_directory(&self.directory)?;
        for (version, path) in &scan.versions {
            if *version <= target {
                break; // descending order
            }
            if let Some(references) = Self::manifest_refs(path)? {
                if references
                    .iter()
                    .any(|reference| created_relative.iter().any(|c| c == reference))
                {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }

    /// True if a valid version with number > target exists right now.
    fn shadowed_by_higher_valid(&self, target: u64) -> Result<bool> {
        let scan = directory::scan_directory(&self.directory)?;
        for (v, path) in &scan.versions {
            if *v <= target {
                break; // descending order
            }
            match Snapshot::open_version(&self.directory, path, *v) {
                Ok(_) => return Ok(true),
                Err(Error::Corrupt(_)) => continue,
                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(false)
    }

    /// If the file is a manifest (possibly one whose segments are damaged),
    /// return the run paths it references. Used for gc's referenced-set.
    ///
    /// FAIL CLOSED: Ok(None) means "definitely not a parseable manifest —
    /// contributes no references"; a real IO error propagates and aborts the
    /// gc pass. Treating EIO/EMFILE as "no references" would let gc delete
    /// segments of live versions (review finding). Also reads at most 8
    /// bytes before deciding, so multi-MB legacy snapshots are never pulled
    /// into memory.
    fn manifest_refs(path: &Path) -> Result<Option<Vec<String>>> {
        use std::io::Read;
        use std::os::unix::fs::FileExt;
        let file = match File::open(path) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(Error::Io(e)),
        };
        let len = file.metadata()?.len();
        if !(8..=manifest::MAX_MANIFEST_LEN).contains(&len) {
            return Ok(None); // too small / oversized: not a valid manifest
        }
        let mut first8 = [0u8; 8];
        file.read_exact_at(&mut first8, 0)?;
        if !manifest::is_manifest(&first8) {
            return Ok(None); // legacy segment-format version file
        }
        let mut buf = Vec::with_capacity(len as usize);
        let mut file = file;
        std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(0))?;
        file.read_to_end(&mut buf)?;
        Ok(manifest::try_run_paths(&buf))
    }

    /// Delete garbage per DESIGN.md §6: expired tmp files; old valid versions
    /// beyond keep_versions (unless still referenced as a legacy run);
    /// invalid versions strictly below latest valid; segments referenced by
    /// no surviving manifest. Whole-file deletion only — friendly to large
    /// erase blocks; run it lazily and in batches.
    pub fn garbage_collect(&self) -> Result<GarbageCollectionReport> {
        let mut report = GarbageCollectionReport::default();

        // The reap plan, DERIVED from the closed FileClass enum (§6b hook,
        // re-audit #3): every variant contributes its (directory, pass)
        // through the exhaustive matches in class_location/reap_pass, so a
        // new file class cannot compile without deciding where and how it is
        // reaped — and that decision is EXECUTED by the passes below, not
        // merely recorded (the pre-audit shape dispatched by hardcoded
        // directory and consumed reap_pass only in a tautological
        // debug_assert). Version files (db.vN, published by hard_link, not
        // create_unique) and trash/ are reaped by their own passes.
        let mut unconditional_directories: Vec<&Path> = Vec::new();
        let mut referenced_set_directories: Vec<(&Path, &'static str)> = Vec::new();
        for &class in FileClass::all() {
            let (directory, prefix) = self.class_location(class);
            match class.reap_pass() {
                ReapPass::UnconditionalAfterGrace => {
                    if !unconditional_directories.contains(&directory) {
                        unconditional_directories.push(directory);
                    }
                }
                ReapPass::ReferencedSet => {
                    if !referenced_set_directories.iter().any(|(_, p)| *p == prefix) {
                        referenced_set_directories.push((directory, prefix));
                    }
                }
            }
        }

        // Purge trash quarantined by PRIOR gc rounds first (two-phase, second
        // grace), healing anything that became referenced again.
        self.purge_trash(&mut report)?;

        // Pass 1: classify version files. A NotFound is ambiguous: the
        // version file itself vanished (concurrent gc — skip) or a segment
        // it references is missing (torn group — the version is invalid).
        let scan = directory::scan_directory(&self.directory)?;
        let mut valid: Vec<&PathBuf> = Vec::new();
        let mut invalid: Vec<(u64, &PathBuf)> = Vec::new();
        for (v, path) in &scan.versions {
            match Snapshot::open_version(&self.directory, path, *v) {
                Ok(s) => {
                    if report.latest.is_none() {
                        report.latest = Some(*v);
                    }
                    drop(s);
                    valid.push(path);
                }
                Err(Error::Corrupt(_)) => invalid.push((*v, path)),
                Err(Error::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                    if path.exists() {
                        invalid.push((*v, path)); // missing segment: torn group
                    }
                }
                Err(e) => return Err(e),
            }
        }
        let latest_valid = report.latest;

        // Pass 2a: invalid files. One at or above latest_valid must never be
        // deleted: it holds max_version_seen up, and max_version_seen regressing would let
        // two writers commit at different numbers — the CAS's one fatal
        // case. Once real commits grow past it, it becomes deletable.
        let mut removed: HashSet<PathBuf> = HashSet::new();
        for (v, path) in &invalid {
            let below_latest = latest_valid.is_some_and(|lv| *v < lv);
            // error-tripwire: a failed unlink just leaves the file for the next round
            if below_latest
                && self.expired(path)
                && fsops::remove_file(
                    path,
                    "gc pass 2a: invalid version below latest, guarded + grace",
                )
                .is_ok()
            {
                report.removed_invalid += 1;
                removed.insert((*path).clone());
            }
        }

        // Pass 2b: old valid versions beyond keep_versions. The grace period
        // also applies — it protects the target number of a stalled writer
        // (double insurance with the commit protocol's ABA check).
        let candidates: Vec<&PathBuf> = valid
            .iter()
            .skip(self.options.keep_versions)
            .copied()
            .filter(|p| self.expired(p))
            .collect();
        for path in candidates {
            // error-tripwire: a failed unlink just leaves the file for the next round
            if fsops::remove_file(
                path,
                "gc pass 2b: old valid version beyond keep_versions, guarded + grace",
            )
            .is_ok()
            {
                report.removed_old_versions += 1;
                removed.insert(path.clone());
            }
        }

        // Pass 3: segments referenced by no surviving version file. The
        // referenced-set is recomputed from a FRESH listing, and re-checked
        // before every unlink if the version listing changed — a writer may
        // publish a manifest referencing an old-looking segment at any
        // moment (review finding).
        //
        // FAIL CLOSED against damaged manifests (foundation-audit finding):
        // a bytes-corrupt manifest contributes zero references, so deleting
        // "unreferenced" segments while ANY invalid version file remains
        // could destroy the intact segments of a repairable manifest.
        // Skip segment collection until pass 2a has cleared them (or
        // commits grow past an above-latest one and it becomes deletable).
        let unresolved_invalid = invalid.iter().any(|(_, path)| !removed.contains(*path));
        if unresolved_invalid {
            report.segment_pass_skipped = true;
            for directory in &unconditional_directories {
                for entry in fs::read_dir(directory)? {
                    let entry = entry?;
                    let path = entry.path();
                    // error-tripwire: a failed unlink leaves litter for the next round
                    if self.expired(&path)
                        && fsops::remove_file(
                            &path,
                            "gc: unconditional-after-grace litter (plan-derived)",
                        )
                        .is_ok()
                    {
                        report.removed_tmp += 1;
                    }
                }
            }
            return Ok(report);
        }
        // Pass 3: every ReferencedSet directory of the plan — files
        // referenced by no surviving version file are QUARANTINED into
        // trash/ (two-phase reaping, DESIGN.md §6): fresh listing, four-way
        // last-instant recheck (re-list + rebuild refs + re-stat mtime), and
        // grace. Staging vlogs of a live writer survive because their mtime
        // stays fresh. A quarantined file is deleted only later by
        // purge_trash, after a second grace and another reference recheck.
        let mut refs_cache = self.reference_set()?;
        for (directory, prefix) in &referenced_set_directories {
            let count = self.quarantine_unreferenced(directory, prefix, &mut refs_cache)?;
            // Per-directory attribution is reporting only; the plan above
            // decides WHAT gets swept.
            if *prefix == SEGMENT_DIRECTORY_NAME {
                report.removed_segments += count;
            } else {
                report.removed_vlogs += count;
            }
        }

        // Pass 4: every UnconditionalAfterGrace directory of the plan —
        // expired litter, pure garbage with no reference to protect.
        for directory in &unconditional_directories {
            for entry in fs::read_dir(directory)? {
                let entry = entry?;
                let path = entry.path();
                // error-tripwire: a failed unlink leaves litter for the next round
                if self.expired(&path)
                    && fsops::remove_file(
                        &path,
                        "gc pass 4: unconditional-after-grace litter (plan-derived)",
                    )
                    .is_ok()
                {
                    report.removed_tmp += 1;
                }
            }
        }

        // Second purge in the same call so grace = 0 (tests, storms) collapses
        // two-phase reaping back to immediate deletion. With a real grace the
        // just-quarantined files are too fresh and survive to a later round.
        self.purge_trash(&mut report)?;
        Ok(report)
    }

    /// The full referenced-set: every segment and vlog any current version
    /// file names, plus the version listing it was computed from (so a caller
    /// can cheaply detect the listing changing under it). FAIL CLOSED — an IO
    /// error reading a version file aborts gc rather than treating it as
    /// "no references" and reaping a live file (§6c).
    fn reference_set(&self) -> Result<ReferenceSet> {
        let scan = directory::scan_directory(&self.directory)?;
        let names: Vec<PathBuf> = scan.versions.iter().map(|(_, p)| p.clone()).collect();
        let mut references = HashSet::new();
        for (_, path) in &scan.versions {
            if let Some(runs) = Self::manifest_refs(path)? {
                references.extend(runs);
            }
        }
        Ok(ReferenceSet { names, references })
    }

    /// Quarantine every file in `dir` that no version file references and
    /// whose mtime is past grace. Two-phase: the file is renamed into trash/,
    /// not deleted. Before each rename the referenced-set is rebuilt if the
    /// version listing changed, and the candidate's mtime is re-stat'd (a
    /// writer's pre-publish touch may have refreshed it) — the four-way
    /// recheck of DESIGN.md §6. A self-timed monotonic budget (grace/4)
    /// bounds a single candidate's recheck->rename window so it matches the
    /// writer's publish wait.
    fn quarantine_unreferenced(
        &self,
        dir: &Path,
        prefix: &str,
        refs: &mut ReferenceSet,
    ) -> Result<usize> {
        let grace = self.options.garbage_collection_grace;
        let mut count = 0;
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let Some(name) = entry.file_name().to_str().map(String::from) else {
                continue;
            };
            let relative = format!("{prefix}/{name}");
            let path = entry.path();
            let recheck_start = std::time::Instant::now();
            if refs.references.contains(&relative) || !self.expired(&path) {
                continue;
            }
            // Four-way recheck: re-list; if the listing moved, rebuild refs.
            let fresh = directory::scan_directory(&self.directory)?;
            let fresh_names: Vec<PathBuf> = fresh.versions.iter().map(|(_, p)| p.clone()).collect();
            if fresh_names != refs.names {
                *refs = self.reference_set()?;
                if refs.references.contains(&relative) {
                    continue;
                }
            }
            // Re-stat mtime: a concurrent writer's pre-publish touch may have
            // just refreshed it (F02 — re-listing alone missed this). Bounded
            // by the same monotonic grace/4 window gc gives itself (skipped
            // when grace = 0: liveness protection is off, §6c).
            if !self.expired(&path) {
                continue;
            }
            if !grace.is_zero() && recheck_start.elapsed() > grace / 4 {
                continue;
            }
            if self.quarantine(&path).is_ok() {
                count += 1;
            }
        }
        Ok(count)
    }

    /// Purge phase (two-phase reaping, second grace): delete trash/ entries
    /// that are still unreferenced and past grace; HEAL any that became
    /// referenced again back to their original location (fail-closed — the
    /// only deletion point that could lose acked data, so it re-verifies).
    fn purge_trash(&self, report: &mut GarbageCollectionReport) -> Result<()> {
        let refs = self.reference_set()?;
        for entry in fs::read_dir(&self.trash_directory)? {
            let entry = entry?;
            let Some(name) = entry.file_name().to_str().map(String::from) else {
                continue;
            };
            let Some(origin) = directory::trash_origin(&name) else {
                continue; // unknown file in trash/: leave it
            };
            let relative = if origin.is_empty() {
                name.clone()
            } else {
                format!("{origin}/{name}")
            };
            // Still referenced? A writer published a manifest naming it while
            // it sat in trash. Heal it back rather than destroy acked data.
            if refs.references.contains(&relative) {
                if Self::heal_from_trash(&self.directory, &relative) {
                    report.healed_from_trash += 1;
                }
                continue;
            }
            let path = entry.path();
            // error-tripwire: a failed unlink leaves the entry for the next round
            if self.expired(&path)
                && fsops::remove_file(
                    &path,
                    "purge_trash: two-phase phase 2, re-verified unreferenced",
                )
                .is_ok()
            {
                report.purged_from_trash += 1;
            }
        }
        Ok(())
    }

    /// mtime past grace? Re-stats every call, so callers get a fresh reading.
    fn expired(&self, p: &Path) -> bool {
        match fs::metadata(p).and_then(|m| m.modified()) {
            Ok(mtime) => SystemTime::now()
                .duration_since(mtime)
                .is_ok_and(|age| age >= self.options.garbage_collection_grace),
            // error-tripwire: fail-closed — unreadable mtime never expires
            Err(_) => false, // vanished or unreadable: leave it
        }
    }
}

/// A referenced-set snapshot: the version listing it came from and the set of
/// segment+vlog relative paths those versions name.
struct ReferenceSet {
    names: Vec<PathBuf>,
    references: HashSet<String>,
}

#[cfg(test)]
mod tests {
    // Test code is outside the §6b liveness contract (see the note in
    // src/fsops.rs); the forced call-site scan treats this region as
    // sanctioned, and that classification is itself gated.
    #![allow(clippy::disallowed_methods)]

    use super::*;

    fn temp_database(tag: &str, grace: Duration) -> (Database, PathBuf) {
        let directory = std::env::temp_dir().join(format!(
            "ashdb-unit-{tag}-{}-{}",
            std::process::id(),
            NAME_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&directory);
        let database = Database::open_with(
            &directory,
            Options {
                garbage_collection_grace: grace,
                ..Options::default()
            },
        )
        .unwrap();
        let directory = database.directory().to_path_buf();
        (database, directory)
    }

    /// §6b plan consistency. Membership of every variant in the reap plan is
    /// guaranteed by CONSTRUCTION since round 3 (the `file_classes!` macro
    /// generates the enum and `all()` from one list), so this test no longer
    /// pins membership. It pins exactly one thing the macro cannot: every
    /// class's creation directory lies inside the store and matches the
    /// prefix its reap pass sweeps. The class-to-pass MAPPING is pinned
    /// elsewhere — by `reap_pass`'s exhaustive match (a new class cannot
    /// compile without a decision) and by spec-conformance diffing the
    /// variants against the §6b rows — not here.
    #[test]
    fn fileclass_reap_plan_is_consistent() {
        // Non-emptiness and uniqueness are compile-time facts of the macro
        // (it needs >=1 name, and a repeated name is a duplicate enum
        // variant), so asserting them here would be decoration — the very
        // pattern round 1 deleted. What IS assertable: the directory each
        // class is created in is the directory its pass reaps from.
        let (database, directory) = temp_database("plan", Duration::from_secs(3600));
        for &class in FileClass::all() {
            let (absolute, prefix) = database.class_location(class);
            assert!(absolute.ends_with(prefix), "{class:?} location mismatch");
            assert!(absolute.starts_with(&directory));
        }
        let _ = fs::remove_dir_all(&directory);
    }

    /// §4 rule 1 (re-audit #11): a missing STAGED vlog at publish is the
    /// terminal StagedValueExpired.
    #[test]
    fn publish_protocol_missing_staged_vlog_is_expired() {
        let (database, directory) = temp_database("staged-gone", Duration::from_secs(3600));
        let missing = directory.join(VLOG_DIRECTORY_NAME).join("none.vlog");
        match database.publish_liveness_protocol(&[missing], &[], 7) {
            Err(Error::StagedValueExpired) => {}
            other => panic!("expected StagedValueExpired, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&directory);
    }

    /// §4 rule 1 (re-audit #11): a missing FINAL-referenced created file at
    /// publish is a Conflict (retry), never a silent skip — the old code's
    /// `continue` published a manifest with a hole.
    #[test]
    fn publish_protocol_missing_final_created_is_conflict() {
        let (database, directory) = temp_database("final-gone", Duration::from_secs(3600));
        let missing = directory.join(SEGMENT_DIRECTORY_NAME).join("none.segment");
        match database.publish_liveness_protocol(&[], &[missing], 7) {
            Err(Error::Conflict { attempted: 7 }) => {}
            other => panic!("expected Conflict, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&directory);
    }

    /// §4 rule 2 (re-audit r1b): after the grace/4 wait the protocol must
    /// re-stat the FINAL created files too — one that vanished during the
    /// wait (the reaper won) is a Conflict, not a publish-over-a-hole.
    #[test]
    fn publish_protocol_post_wait_restat_catches_vanished_final_file() {
        let grace = Duration::from_millis(400);
        let (database, directory) = temp_database("post-wait", grace);
        let target = directory
            .join(SEGMENT_DIRECTORY_NAME)
            .join("victim.segment");
        fs::write(&target, b"segment bytes").unwrap();
        // Backdate far past grace/2 so the wait branch arms (silence is
        // computed from the PRE-touch mtime).
        File::open(&target)
            .unwrap()
            .set_modified(SystemTime::now() - Duration::from_secs(60))
            .unwrap();
        let deleter = {
            let target = target.clone();
            std::thread::spawn(move || {
                // The file must vanish INSIDE the grace/4 wait, i.e. AFTER
                // the pre-wait touch. A fixed sleep cannot guarantee that —
                // a slow start would delete first and the PRE-wait branch
                // would return the same Conflict, so the test would pass
                // without ever reaching the branch it names (round-5
                // re-audit). Wait for the touch itself: the protocol sets
                // mtime to now, so poll until the backdated stamp is gone.
                let deadline = std::time::Instant::now() + Duration::from_secs(5);
                let mut observed = false;
                while std::time::Instant::now() < deadline {
                    observed = fs::metadata(&target)
                        .and_then(|m| m.modified())
                        .map(|mtime| {
                            SystemTime::now().duration_since(mtime).unwrap_or_default()
                                < Duration::from_secs(5)
                        })
                        .unwrap_or(false);
                    if observed {
                        break;
                    }
                    std::thread::yield_now();
                }
                fs::remove_file(&target).unwrap();
                observed
            })
        };
        let result = database.publish_liveness_protocol(&[], &[target], 9);
        let observed_touch = deleter.join().unwrap();
        assert!(
            observed_touch,
            "deleter never observed the pre-wait touch — the test did not reach \
             the post-wait branch it claims to pin"
        );
        match result {
            Err(Error::Conflict { attempted: 9 }) => {}
            other => panic!("expected post-wait Conflict, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&directory);
    }

    /// Healthy path: fresh files pass the protocol with no wait and no error.
    #[test]
    fn publish_protocol_fresh_final_file_passes() {
        let (database, directory) = temp_database("fresh", Duration::from_secs(3600));
        let target = directory.join(SEGMENT_DIRECTORY_NAME).join("fresh.segment");
        fs::write(&target, b"segment bytes").unwrap();
        database
            .publish_liveness_protocol(&[], &[target], 11)
            .unwrap();
        let _ = fs::remove_dir_all(&directory);
    }
}
