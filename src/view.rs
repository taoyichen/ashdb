//! The public read view: a pinned version = manifest + all its segments +
//! all referenced vlogs, opened and validated as one atomic group
//! (DESIGN.md §2, §4c, §10c). Reads merge across runs newest-first;
//! tombstones erase; open fds pin every segment and vlog against
//! concurrent gc. Values are handles (DESIGN.md §10f): inline bytes are
//! owned, external bytes stream from vlogs — an external Value pins only
//! the vlogs its spans touch.

use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::error::{Error, Result};
use crate::format::{self, ExternalDescriptor, RawRecord};
use crate::manifest::{self, RunMetadata};
use crate::segment::{Segment, SegmentIterator};
use crate::vlog::{VlogFile, VlogRangeReader};

/// A record as returned by reads: the value is a handle, not bytes.
#[derive(Debug, Clone)]
pub struct Record {
    pub key: Vec<u8>,
    pub ts: u64,
    pub value: Value,
}

/// Value handle (DESIGN.md §10f). Inline values carry their bytes; external
/// values carry spans into sealed vlogs (pinned via Arc while held).
#[derive(Debug, Clone)]
pub struct Value {
    inner: ValueInner,
}

#[derive(Debug, Clone)]
enum ValueInner {
    Inline(Vec<u8>),
    External {
        total_len: u64,
        spans: Vec<(Arc<VlogFile>, u64, u64)>, // (vlog, offset, len)
    },
}

impl Value {
    pub(crate) fn inline(bytes: Vec<u8>) -> Value {
        Value {
            inner: ValueInner::Inline(bytes),
        }
    }

    #[allow(clippy::len_without_is_empty)] // is_empty provided below
    pub fn len(&self) -> u64 {
        match &self.inner {
            ValueInner::Inline(bytes) => bytes.len() as u64,
            ValueInner::External { total_len, .. } => *total_len,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn is_external(&self) -> bool {
        matches!(self.inner, ValueInner::External { .. })
    }

    /// Materialize the whole value. The caller owns the memory decision —
    /// for multi-GB external values prefer `reader()`/`read_at`.
    pub fn to_vec(&self) -> Result<Vec<u8>> {
        match &self.inner {
            ValueInner::Inline(bytes) => Ok(bytes.clone()),
            ValueInner::External { total_len, spans } => {
                // Cap the pre-allocation hint: a hostile descriptor could name
                // a 128TB total_len whose with_capacity would abort the
                // process. Grow the Vec span by span, and validate each span
                // against its vlog's real data before resizing so a crafted
                // huge span len fails as Corrupt, never as an OOM abort (P06).
                let mut out = Vec::with_capacity((*total_len).min(64 << 20) as usize);
                for (vlog, offset, len) in spans {
                    if offset
                        .checked_add(*len)
                        .is_none_or(|end| end > vlog.data_region_len())
                    {
                        return Err(Error::Corrupt("descriptor span past vlog data".into()));
                    }
                    let start = out.len();
                    out.resize(start + *len as usize, 0);
                    vlog.read_at(&mut out[start..], *offset)?;
                }
                Ok(out)
            }
        }
    }

    /// Stream the value from the beginning.
    pub fn reader(&self) -> ValueReader {
        ValueReader {
            value: self.clone(),
            span_index: 0,
            inline_position: 0,
            current: None,
        }
    }

    /// Random access inside the value: fill `buf` starting at `offset`.
    pub fn read_at(&self, buf: &mut [u8], offset: u64) -> Result<()> {
        let end = offset
            .checked_add(buf.len() as u64)
            .ok_or_else(|| Error::InvalidArg("read range overflow".into()))?;
        if end > self.len() {
            return Err(Error::InvalidArg("read past end of value".into()));
        }
        match &self.inner {
            ValueInner::Inline(bytes) => {
                buf.copy_from_slice(&bytes[offset as usize..end as usize]);
                Ok(())
            }
            ValueInner::External { spans, .. } => {
                let mut span_start = 0u64;
                let mut filled = 0usize;
                for (vlog, span_offset, span_len) in spans {
                    let span_end = span_start + span_len;
                    if end > span_start && offset < span_end {
                        let from = offset.max(span_start) - span_start;
                        let to = end.min(span_end) - span_start;
                        let take = (to - from) as usize;
                        vlog.read_at(&mut buf[filled..filled + take], span_offset + from)?;
                        filled += take;
                    }
                    span_start = span_end;
                    if span_start >= end {
                        break;
                    }
                }
                debug_assert_eq!(filled, buf.len());
                Ok(())
            }
        }
    }
}

/// Streaming reader over a Value.
pub struct ValueReader {
    value: Value,
    span_index: usize,
    inline_position: usize,
    current: Option<VlogRangeReader>,
}

impl Read for ValueReader {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        match &self.value.inner {
            ValueInner::Inline(bytes) => {
                let remaining = &bytes[self.inline_position..];
                let take = remaining.len().min(buf.len());
                buf[..take].copy_from_slice(&remaining[..take]);
                self.inline_position += take;
                Ok(take)
            }
            ValueInner::External { spans, .. } => loop {
                if let Some(reader) = &mut self.current {
                    let read = reader.read(buf)?;
                    if read > 0 {
                        return Ok(read);
                    }
                    self.current = None;
                }
                let Some((vlog, offset, len)) = spans.get(self.span_index) else {
                    return Ok(0);
                };
                self.span_index += 1;
                self.current = Some(VlogRangeReader::new(Arc::clone(vlog), *offset, *len));
            },
        }
    }
}

pub struct Snapshot {
    pub version: u64,
    /// The manifest file this version was opened from.
    pub path: PathBuf,
    runs: Vec<Segment>, // newest first
    metas: Vec<RunMetadata>,
    vlogs: HashMap<String, Arc<VlogFile>>,
}

impl Snapshot {
    /// Open a version file: a manifest, validating every referenced segment
    /// AND vlog — the group is atomically valid or the version is invalid
    /// (DESIGN.md §2, §10c).
    pub fn open_version(directory: &Path, path: &Path, version: u64) -> Result<Snapshot> {
        let file = std::fs::File::open(path)?;
        let len = file.metadata()?.len();
        let mut first8 = [0u8; 8];
        {
            use std::os::unix::fs::FileExt;
            file.read_exact_at(&mut first8, 0).map_err(|e| {
                if e.kind() == std::io::ErrorKind::UnexpectedEof {
                    Error::Corrupt("file too short".into())
                } else {
                    Error::Io(e)
                }
            })?;
        }
        if !manifest::is_manifest(&first8) {
            return Err(Error::Corrupt("version file is not a manifest".into()));
        }
        if len > manifest::MAX_MANIFEST_LEN {
            return Err(Error::Corrupt("manifest exceeds size limit".into()));
        }
        let mut buf = Vec::with_capacity(len as usize);
        let mut file = file;
        file.read_to_end(&mut buf)?;
        let metas = manifest::decode(&buf)?;

        let mut runs = Vec::with_capacity(metas.len());
        for m in &metas {
            let seg_path = directory.join(&m.path);
            let seg = Segment::open(&seg_path)?; // NotFound/Corrupt → version invalid
            if seg.file_len() != m.file_len {
                return Err(Error::Corrupt(format!(
                    "segment {} length {} != manifest {}",
                    m.path,
                    seg.file_len(),
                    m.file_len
                )));
            }
            if seg.record_count() != m.record_count {
                return Err(Error::Corrupt("segment record count mismatch".into()));
            }
            let seg_bounds = seg
                .min_key()
                .map(|k| k.to_vec())
                .zip(seg.max_key().map(|k| k.to_vec()));
            if seg_bounds != m.bounds {
                return Err(Error::Corrupt("segment bounds mismatch".into()));
            }
            runs.push(seg);
        }

        let mut vlogs: HashMap<String, Arc<VlogFile>> = HashMap::new();
        for m in &metas {
            // live_bytes is a consolidation hint (aliased values can make
            // the sum exceed the file), so it is deliberately NOT validated
            // here; span bounds are checked per read in resolve().
            for (vlog_path, _) in &m.vlog_references {
                if vlogs.contains_key(vlog_path) {
                    continue;
                }
                let vlog = VlogFile::open(&directory.join(vlog_path))?;
                vlogs.insert(vlog_path.clone(), Arc::new(vlog));
            }
        }

        Ok(Snapshot {
            version,
            path: path.to_path_buf(),
            runs,
            metas,
            vlogs,
        })
    }

    pub fn runs(&self) -> usize {
        self.runs.len()
    }

    pub(crate) fn run_metadata(&self) -> &[RunMetadata] {
        &self.metas
    }

    /// The already-open, validated handle for a referenced vlog — merges
    /// read through these so they inherit the snapshot's gc immunity.
    pub(crate) fn pinned_vlog(&self, path: &str) -> Option<Arc<VlogFile>> {
        self.vlogs.get(path).map(Arc::clone)
    }

    pub(crate) fn segments(&self) -> &[Segment] {
        &self.runs
    }

    /// Absolute paths of this version's segment files (newest first).
    pub fn run_paths(&self, directory: &Path) -> Vec<PathBuf> {
        self.metas.iter().map(|m| directory.join(&m.path)).collect()
    }

    /// Raw records across all runs, including tombstones and shadowed keys.
    pub fn raw_record_count(&self) -> u64 {
        self.runs.iter().map(|s| s.record_count()).sum()
    }

    pub fn total_bytes(&self) -> u64 {
        self.metas.iter().map(|m| m.file_len).sum()
    }

    /// Distinct vlogs this version references — the quantity §10e's
    /// consolidation keeps proportional to live external bytes (files on
    /// disk may exceed it until gc reclaims superseded ones).
    pub fn referenced_vlog_count(&self) -> usize {
        self.vlogs.len()
    }

    /// Live external bytes as recorded by the run metadata.
    pub fn external_live_bytes(&self) -> u64 {
        self.metas
            .iter()
            .flat_map(|m| m.vlog_references.iter())
            .map(|(_, live)| *live)
            .sum()
    }

    pub fn block_count(&self) -> usize {
        self.runs.iter().map(|s| s.block_count()).sum()
    }

    /// Raw key bounds across runs, INCLUDING tombstoned and shadowed keys.
    pub fn min_key(&self) -> Option<Vec<u8>> {
        self.runs
            .iter()
            .filter_map(|s| s.min_key())
            .min()
            .map(|k| k.to_vec())
    }

    /// See [`Snapshot::min_key`]: raw upper bound, not necessarily live.
    pub fn max_key(&self) -> Option<Vec<u8>> {
        self.runs
            .iter()
            .filter_map(|s| s.max_key())
            .max()
            .map(|k| k.to_vec())
    }

    /// Resolve a surviving raw record into a public Record.
    fn resolve(&self, raw: RawRecord) -> Result<Record> {
        let value = if raw.external {
            let descriptor: ExternalDescriptor = format::decode_descriptor(&raw.value)?;
            let mut spans = Vec::with_capacity(descriptor.spans.len());
            for span in &descriptor.spans {
                let vlog = self.vlogs.get(&span.vlog_path).ok_or_else(|| {
                    Error::Corrupt(format!(
                        "descriptor references vlog {} absent from manifest",
                        span.vlog_path
                    ))
                })?;
                let end = span
                    .offset
                    .checked_add(span.len)
                    .ok_or_else(|| Error::Corrupt("span range overflow".into()))?;
                if end > vlog.data_len() {
                    return Err(Error::Corrupt("span past vlog data end".into()));
                }
                spans.push((Arc::clone(vlog), span.offset, span.len));
            }
            Value {
                inner: ValueInner::External {
                    total_len: descriptor.total_len,
                    spans,
                },
            }
        } else {
            Value::inline(raw.value)
        };
        Ok(Record {
            key: raw.key,
            ts: raw.ts,
            value,
        })
    }

    /// Point lookup: newest run wins; a tombstone erases.
    pub fn get(&self, key: &[u8]) -> Result<Option<Record>> {
        for seg in &self.runs {
            if !seg.covers(key) {
                continue;
            }
            if let Some(raw) = seg.get_raw(key)? {
                if raw.tombstone {
                    return Ok(None);
                }
                return Ok(Some(self.resolve(raw)?));
            }
        }
        Ok(None)
    }

    /// Range scan over [from, to): k-way merge of all runs, newest wins,
    /// tombstones erased. Runs whose key bounds don't intersect the range
    /// are pruned. Yields Records with Value handles — nothing external is
    /// materialized.
    pub fn range(&self, from: Option<&[u8]>, to: Option<&[u8]>) -> RangeIterator<'_> {
        let inputs = self
            .runs
            .iter()
            .filter(|s| {
                let (Some(mn), Some(mx)) = (s.min_key(), s.max_key()) else {
                    return false; // empty segment
                };
                to.is_none_or(|t| mn < t) && from.is_none_or(|f| mx >= f)
            })
            .map(|s| s.range_raw(from, to))
            .collect::<Vec<_>>();
        RangeIterator {
            snapshot: self,
            merge: KWayMerge::new(inputs.into_iter().map(|i| boxed(i)).collect()),
        }
    }

    pub fn iter_all(&self) -> RangeIterator<'_> {
        self.range(None, None)
    }
}

fn boxed<'a>(it: SegmentIterator<'a>) -> Box<dyn Iterator<Item = Result<RawRecord>> + 'a> {
    Box::new(it)
}

pub struct RangeIterator<'a> {
    snapshot: &'a Snapshot,
    merge: KWayMerge<'a>,
}

impl<'a> Iterator for RangeIterator<'a> {
    type Item = Result<Record>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            match self.merge.next()? {
                Ok(raw) => {
                    if raw.tombstone {
                        continue; // key erased, keep going
                    }
                    return Some(self.snapshot.resolve(raw));
                }
                Err(e) => return Some(Err(e)),
            }
        }
    }
}

/// K-way merge of sorted raw-record streams. Input order is priority:
/// index 0 is newest; on equal keys the lowest index wins and the duplicates
/// from older inputs are consumed and dropped. Fuses after the first error.
pub(crate) struct KWayMerge<'a> {
    inputs: Vec<Input<'a>>,
    failed: bool,
}

struct Input<'a> {
    peeked: Option<RawRecord>,
    iter: Box<dyn Iterator<Item = Result<RawRecord>> + 'a>,
    done: bool,
}

impl<'a> KWayMerge<'a> {
    pub fn new(iters: Vec<Box<dyn Iterator<Item = Result<RawRecord>> + 'a>>) -> Self {
        KWayMerge {
            inputs: iters
                .into_iter()
                .map(|iter| Input {
                    peeked: None,
                    iter,
                    done: false,
                })
                .collect(),
            failed: false,
        }
    }

    fn prime(input: &mut Input<'a>) -> Result<()> {
        if input.peeked.is_none() && !input.done {
            match input.iter.next() {
                Some(Ok(r)) => input.peeked = Some(r),
                Some(Err(e)) => return Err(e),
                None => input.done = true,
            }
        }
        Ok(())
    }
}

impl<'a> Iterator for KWayMerge<'a> {
    type Item = Result<RawRecord>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.failed {
            return None;
        }
        for input in &mut self.inputs {
            if let Err(e) = Self::prime(input) {
                self.failed = true;
                return Some(Err(e));
            }
        }
        // Winner: smallest key; ties go to the lowest (newest) index.
        let mut best: Option<usize> = None;
        for (i, input) in self.inputs.iter().enumerate() {
            if let Some(r) = &input.peeked {
                match best {
                    None => best = Some(i),
                    Some(b) => {
                        if r.key < self.inputs[b].peeked.as_ref().unwrap().key {
                            best = Some(i);
                        }
                    }
                }
            }
        }
        let best = best?;
        let winner = self.inputs[best].peeked.take().unwrap();
        // Consume shadowed duplicates of the same key from older inputs.
        for input in self.inputs.iter_mut().skip(best + 1) {
            if input.peeked.as_ref().is_some_and(|r| r.key == winner.key) {
                input.peeked = None;
            }
        }
        Some(Ok(winner))
    }
}
