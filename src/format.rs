//! On-disk snapshot file format. See DESIGN.md §3 — this module is the spec's
//! only implementation; every field it writes is covered by a CRC or a magic.
//!
//! ```text
//! [header 16B][block 0][block 1]...[index][tail 24B]
//! ```

use crate::error::{Error, Result};
use crate::varint;

pub const HEADER_MAGIC: [u8; 8] = *b"ASHDB\0v1";
pub const TAIL_MAGIC: [u8; 8] = *b"ASHDBFTR";
pub const FORMAT_VERSION: u32 = 1;
/// Header length in bytes.
///
/// Kept as `usize` for buffer sizes and slice comparisons; the `u64` forms
/// below are derived from these rather than written twice: `src/segment.rs` needs them as file offsets, this module
/// needs them as lengths, and two spellings of one number is the
/// duplication the domain's own census exists to catch.
pub const HEADER_LEN_BYTES: usize = 16; // magic(8) + format_version(4) + reserved(4)
pub const TAIL_LEN_BYTES: usize = 24; // index_offset(8) + index_len(4) + index_crc(4) + magic(8)
pub const HEADER_LEN: u64 = HEADER_LEN_BYTES as u64;
pub const TAIL_LEN: u64 = TAIL_LEN_BYTES as u64;

/// Deletion marker. Segments are deltas, so tombstones are legal records;
/// they are dropped only when a merge includes the oldest run.
pub const FLAG_TOMBSTONE: u8 = 0x01;
/// The record's value field holds an external-value descriptor (DESIGN.md
/// §10a) instead of the value bytes: the bytes live in vlog files.
pub const FLAG_EXTERNAL: u8 = 0x02;

/// A record as stored in a segment: possibly a tombstone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawRecord {
    pub key: Vec<u8>,
    /// Value bytes when inline; encoded `ExternalDescriptor` when `external`.
    pub value: Vec<u8>,
    pub ts: u64,
    pub tombstone: bool,
    pub external: bool,
}

#[derive(Debug, Clone)]
pub struct BlockHandle {
    pub offset: u64,
    pub len: u32,
    pub crc: u32,
    pub first_key: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct IndexData {
    pub blocks: Vec<BlockHandle>,
    pub record_count: u64,
    /// Present iff blocks is non-empty; `min_key` is `blocks[0].first_key`.
    pub max_key: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Copy)]
pub struct Tail {
    pub index_offset: u64,
    pub index_len: u32,
    pub index_crc: u32,
}

pub fn encode_header(out: &mut Vec<u8>) {
    out.extend_from_slice(&HEADER_MAGIC);
    out.extend_from_slice(&FORMAT_VERSION.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
}

/// Validate a segment header.
///
/// # Errors
///
/// `Corrupt` when the slice is not exactly `HEADER_LEN_BYTES`, when the
/// magic does not match, or when the format version is not `FORMAT_VERSION`
/// — a v1 file is refused outright, there being no compatibility layer
/// (DESIGN.md 8).
///
/// # Panics
///
/// Never: the only slicing is at fixed offsets inside a slice whose length
/// was just checked.
pub fn check_header(buf: &[u8]) -> Result<()> {
    if buf.len() != HEADER_LEN_BYTES {
        return Err(Error::Corrupt("bad header length".into()));
    }
    if buf[0..8] != HEADER_MAGIC {
        return Err(Error::Corrupt("bad header magic".into()));
    }
    let ver = u32::from_le_bytes(buf[8..12].try_into().unwrap());
    if ver != FORMAT_VERSION {
        return Err(Error::Corrupt(format!("unsupported format version {ver}")));
    }
    Ok(())
}

pub fn encode_record(
    out: &mut Vec<u8>,
    key: &[u8],
    value: &[u8],
    ts: u64,
    tombstone: bool,
    external: bool,
) {
    let mut flags = 0u8;
    if tombstone {
        flags |= FLAG_TOMBSTONE;
    }
    if external {
        flags |= FLAG_EXTERNAL;
    }
    out.push(flags);
    varint::encode_u64(key.len() as u64, out);
    varint::encode_u64(value.len() as u64, out);
    out.extend_from_slice(&ts.to_le_bytes());
    out.extend_from_slice(key);
    out.extend_from_slice(value);
}

fn take<'a>(buf: &'a [u8], pos: &mut usize, n: usize) -> Result<&'a [u8]> {
    let end = pos
        .checked_add(n)
        .ok_or_else(|| Error::Corrupt("length overflow".into()))?;
    if end > buf.len() {
        return Err(Error::Corrupt("record truncated".into()));
    }
    let s = &buf[*pos..end];
    *pos = end;
    Ok(s)
}

fn decode_len(buf: &[u8], pos: &mut usize) -> Result<usize> {
    decode_len_from(varint::decode_u64(buf, pos)?)
}

/// `u64` -> `usize`.  Total on the 64-bit targets this crate supports
/// (`src/lib.rs` refuses the rest with a `compile_error!`), which is why
/// `Format.length_conversion_never_fails` records the error arm as dead.
fn decode_len_from(value: u64) -> Result<usize> {
    usize::try_from(value).map_err(|_| Error::Corrupt("length exceeds usize".into()))
}

/// Borrowed view of one record inside a verified block buffer — the
/// allocation-free form point lookups scan with.
pub struct RawRecordView<'a> {
    pub key: &'a [u8],
    pub value: &'a [u8],
    pub ts: u64,
    pub tombstone: bool,
    pub external: bool,
}

impl RawRecordView<'_> {
    #[must_use]
    pub fn to_owned(&self) -> RawRecord {
        RawRecord {
            key: self.key.to_vec(),
            value: self.value.to_vec(),
            ts: self.ts,
            tombstone: self.tombstone,
            external: self.external,
        }
    }
}

/// Decode one record starting at `*pos`, advancing `*pos` past it.
///
/// # Errors
///
/// `Corrupt` with `"record truncated"` when the buffer ends mid-record,
/// `"unknown record flags"` for any bit outside TOMBSTONE|EXTERNAL,
/// `"length overflow"` when a hostile length field would carry the cursor
/// out of `usize`, and the varint errors from the length fields. That list
/// is exhaustive: `Format.decode_record_is_total` proves every input lands
/// in one of these or in success.
///
/// # Panics
///
/// Never: the timestamp is the only fixed-width read and its 8 bytes come
/// from `take`, which returns exactly that many or fails.
pub fn decode_record_view<'a>(buf: &'a [u8], pos: &mut usize) -> Result<RawRecordView<'a>> {
    let flags = *buf
        .get(*pos)
        .ok_or_else(|| Error::Corrupt("record truncated".into()))?;
    *pos += 1;
    if flags & !(FLAG_TOMBSTONE | FLAG_EXTERNAL) != 0 {
        return Err(Error::Corrupt(format!("unknown record flags {flags:#x}")));
    }
    let klen = decode_len(buf, pos)?;
    let vlen = decode_len(buf, pos)?;
    let ts = u64::from_le_bytes(take(buf, pos, 8)?.try_into().unwrap());
    let key = take(buf, pos, klen)?;
    let value = take(buf, pos, vlen)?;
    Ok(RawRecordView {
        key,
        value,
        ts,
        tombstone: flags & FLAG_TOMBSTONE != 0,
        external: flags & FLAG_EXTERNAL != 0,
    })
}

/// Owned form of [`decode_record_view`].
///
/// # Errors
///
/// Exactly those of [`decode_record_view`].
pub fn decode_record(buf: &[u8], pos: &mut usize) -> Result<RawRecord> {
    Ok(decode_record_view(buf, pos)?.to_owned())
}

/// One contiguous range of value bytes inside a sealed vlog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Span {
    /// Path relative to the database directory, e.g. "vlog/8412.0.vlog".
    pub vlog_path: String,
    pub offset: u64,
    pub len: u64,
}

/// The record-value payload of an external value (DESIGN.md §10a).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExternalDescriptor {
    pub total_len: u64,
    pub spans: Vec<Span>,
}

/// Bound on spans per descriptor: a span is at least one byte of a vlog and
/// in practice ~vlog_cap-sized, so 64K spans covers 128TB per value.
const MAX_SPANS: usize = 1 << 16;

#[must_use]
pub fn encode_descriptor(descriptor: &ExternalDescriptor) -> Vec<u8> {
    let mut out = Vec::new();
    varint::encode_u64(descriptor.total_len, &mut out);
    varint::encode_u64(descriptor.spans.len() as u64, &mut out);
    for span in &descriptor.spans {
        varint::encode_u64(span.vlog_path.len() as u64, &mut out);
        out.extend_from_slice(span.vlog_path.as_bytes());
        varint::encode_u64(span.offset, &mut out);
        varint::encode_u64(span.len, &mut out);
    }
    out
}

/// Decode an external-value descriptor (DESIGN.md 10a).
///
/// # Errors
///
/// `Corrupt` when the span count exceeds `MAX_SPANS`, when a span path is
/// not UTF-8, when spans overlap (aliased spans could forge a `total_len`
/// far larger than the bytes behind them), when the span lengths do not sum
/// to `total_len`, or when any field is truncated.
pub fn decode_descriptor(bytes: &[u8]) -> Result<ExternalDescriptor> {
    let mut pos = 0usize;
    let total_len = varint::decode_u64(bytes, &mut pos)?;
    let span_count = varint::decode_u64(bytes, &mut pos)?;
    if span_count > MAX_SPANS as u64 {
        return Err(Error::Corrupt("descriptor span count out of bounds".into()));
    }
    // span_count <= MAX_SPANS was just checked, so this cannot fail.
    let mut spans = Vec::with_capacity(decode_len_from(span_count)?);
    let mut summed = 0u64;
    for _ in 0..span_count {
        let path_len = decode_len(bytes, &mut pos)?;
        let path_bytes = take(bytes, &mut pos, path_len)?;
        let vlog_path = String::from_utf8(path_bytes.to_vec())
            .map_err(|_| Error::Corrupt("descriptor path not UTF-8".into()))?;
        // Same discipline as manifest run paths: relative, no traversal —
        // a descriptor must never be able to name a file outside the
        // database directory.
        if vlog_path.is_empty()
            || vlog_path.starts_with('/')
            || vlog_path
                .split('/')
                .any(|component| component == ".." || component == "." || component.is_empty())
        {
            return Err(Error::Corrupt("descriptor path escapes directory".into()));
        }
        let offset = varint::decode_u64(bytes, &mut pos)?;
        let len = varint::decode_u64(bytes, &mut pos)?;
        summed = summed
            .checked_add(len)
            .ok_or_else(|| Error::Corrupt("descriptor length overflow".into()))?;
        spans.push(Span {
            vlog_path,
            offset,
            len,
        });
    }
    if pos != bytes.len() {
        return Err(Error::Corrupt("trailing bytes in descriptor".into()));
    }
    if summed != total_len {
        return Err(Error::Corrupt(
            "descriptor spans do not sum to total".into(),
        ));
    }
    // Reject overlapping spans within the same vlog. A real descriptor's spans
    // reference DISTINCT byte ranges, so overlap is corruption — and it is
    // precisely what lets an aliased descriptor (many spans over one small
    // region) claim a total_len far exceeding real storage, driving an
    // unbounded allocation in Value::to_vec. With this check plus to_vec's
    // per-span `end <= vlog.data_region_len()` bound, the materialized size is
    // capped by the sum of distinct vlog data — i.e. by real bytes (P06).
    let mut ranges: Vec<(&str, u64, u64)> = Vec::with_capacity(spans.len());
    for span in &spans {
        let end = span
            .offset
            .checked_add(span.len)
            .ok_or_else(|| Error::Corrupt("descriptor span offset overflow".into()))?;
        ranges.push((span.vlog_path.as_str(), span.offset, end));
    }
    ranges.sort_unstable();
    for pair in ranges.windows(2) {
        let (path_a, _, end_a) = pair[0];
        let (path_b, start_b, _) = pair[1];
        if path_a == path_b && start_b < end_a {
            return Err(Error::Corrupt("descriptor spans overlap".into()));
        }
    }
    Ok(ExternalDescriptor { total_len, spans })
}

/// Parse a verified block buffer into records, checking strict key order.
/// Decode every record in a verified block buffer.
///
/// # Errors
///
/// `Corrupt` from [`decode_record`], or when the block's keys are not
/// strictly ascending.
pub fn parse_block(buf: &[u8]) -> Result<Vec<RawRecord>> {
    let mut records = Vec::new();
    let mut pos = 0;
    while pos < buf.len() {
        let r = decode_record(buf, &mut pos)?;
        if let Some(prev) = records.last() {
            let prev: &RawRecord = prev;
            if r.key <= prev.key {
                return Err(Error::Corrupt("block keys not strictly ascending".into()));
            }
        }
        records.push(r);
    }
    Ok(records)
}

#[must_use]
/// Encode a segment index.
///
/// # Panics
///
/// If `blocks` holds more than `u32::MAX` entries, which the writer's block
/// sizing makes unreachable.
pub fn encode_index(blocks: &[BlockHandle], record_count: u64, max_key: Option<&[u8]>) -> Vec<u8> {
    let mut out = Vec::new();
    let block_count = u32::try_from(blocks.len()).expect("block count fits u32");
    out.extend_from_slice(&block_count.to_le_bytes());
    for b in blocks {
        out.extend_from_slice(&b.offset.to_le_bytes());
        out.extend_from_slice(&b.len.to_le_bytes());
        out.extend_from_slice(&b.crc.to_le_bytes());
        varint::encode_u64(b.first_key.len() as u64, &mut out);
        out.extend_from_slice(&b.first_key);
    }
    out.extend_from_slice(&record_count.to_le_bytes());
    if let Some(mk) = max_key {
        varint::encode_u64(mk.len() as u64, &mut out);
        out.extend_from_slice(mk);
    }
    out
}

/// Smallest possible on-disk index entry: offset(8) + len(4) + crc(4) +
/// one varint byte for an empty `first_key`. Bounds allocation before parsing.
const MIN_INDEX_ENTRY: usize = 17;

/// Decode a segment index.
///
/// # Errors
///
/// `Corrupt` when the block count is larger than the index could possibly
/// hold (checked before any allocation, so a hostile count cannot force a
/// multi-megabyte reserve), when any field is truncated, or when bytes
/// remain after the last entry.
///
/// # Panics
///
/// Never: every fixed-width read takes its bytes from `take`.
pub fn decode_index(buf: &[u8]) -> Result<IndexData> {
    let mut pos = 0;
    let n = u32::from_le_bytes(take(buf, &mut pos, 4)?.try_into().unwrap()) as usize;
    if n > buf.len() / MIN_INDEX_ENTRY {
        // A hostile/corrupt count must fail before Vec::with_capacity, not
        // after a multi-MB preallocation.
        return Err(Error::Corrupt("n_blocks exceeds index size".into()));
    }
    let mut blocks = Vec::with_capacity(n);
    for _ in 0..n {
        let offset = u64::from_le_bytes(take(buf, &mut pos, 8)?.try_into().unwrap());
        let len = u32::from_le_bytes(take(buf, &mut pos, 4)?.try_into().unwrap());
        let crc = u32::from_le_bytes(take(buf, &mut pos, 4)?.try_into().unwrap());
        let klen = decode_len(buf, &mut pos)?;
        let first_key = take(buf, &mut pos, klen)?.to_vec();
        blocks.push(BlockHandle {
            offset,
            len,
            crc,
            first_key,
        });
    }
    let record_count = u64::from_le_bytes(take(buf, &mut pos, 8)?.try_into().unwrap());
    let max_key = if n > 0 {
        let mklen = decode_len(buf, &mut pos)?;
        Some(take(buf, &mut pos, mklen)?.to_vec())
    } else {
        None
    };
    if pos != buf.len() {
        return Err(Error::Corrupt("trailing bytes in index".into()));
    }
    Ok(IndexData {
        blocks,
        record_count,
        max_key,
    })
}

#[must_use]
pub fn encode_tail(index_offset: u64, index_len: u32, index_crc: u32) -> [u8; TAIL_LEN_BYTES] {
    let mut out = [0u8; TAIL_LEN_BYTES];
    out[0..8].copy_from_slice(&index_offset.to_le_bytes());
    out[8..12].copy_from_slice(&index_len.to_le_bytes());
    out[12..16].copy_from_slice(&index_crc.to_le_bytes());
    out[16..24].copy_from_slice(&TAIL_MAGIC);
    out
}

/// Decode the 24-byte segment tail.
///
/// # Errors
///
/// `Corrupt` when the slice is not exactly `TAIL_LEN_BYTES` or the magic
/// does not match.
///
/// # Panics
///
/// Never: all reads are at fixed offsets inside a slice whose length was
/// just checked.
pub fn decode_tail(buf: &[u8]) -> Result<Tail> {
    if buf.len() != TAIL_LEN_BYTES {
        return Err(Error::Corrupt("bad tail length".into()));
    }
    if buf[16..24] != TAIL_MAGIC {
        return Err(Error::Corrupt("bad tail magic".into()));
    }
    Ok(Tail {
        index_offset: u64::from_le_bytes(buf[0..8].try_into().unwrap()),
        index_len: u32::from_le_bytes(buf[8..12].try_into().unwrap()),
        index_crc: u32::from_le_bytes(buf[12..16].try_into().unwrap()),
    })
}

#[cfg(test)]
mod descriptor_tests {
    use super::*;

    #[test]
    fn overlapping_spans_rejected() {
        // Aliased spans (many over one small region) would let a tiny
        // descriptor claim a huge total_len and OOM Value::to_vec (P06). A
        // real descriptor never overlaps, so decode must reject it.
        let span = Span {
            vlog_path: "vlog/1.vlog".into(),
            offset: 0,
            len: 1000,
        };
        let descriptor = ExternalDescriptor {
            total_len: 2000,
            spans: vec![span.clone(), span],
        };
        let bytes = encode_descriptor(&descriptor);
        match decode_descriptor(&bytes) {
            Err(Error::Corrupt(m)) => assert!(m.contains("overlap"), "wrong reason: {m}"),
            other => panic!("overlapping spans not rejected: {other:?}"),
        }
    }

    #[test]
    fn distinct_spans_accepted() {
        // Non-overlapping spans (the real shape) decode cleanly, including
        // multiple spans in the same vlog at disjoint offsets.
        let descriptor = ExternalDescriptor {
            total_len: 300,
            spans: vec![
                Span {
                    vlog_path: "vlog/1.vlog".into(),
                    offset: 0,
                    len: 100,
                },
                Span {
                    vlog_path: "vlog/1.vlog".into(),
                    offset: 100,
                    len: 100,
                },
                Span {
                    vlog_path: "vlog/2.vlog".into(),
                    offset: 0,
                    len: 100,
                },
            ],
        };
        let bytes = encode_descriptor(&descriptor);
        let decoded = decode_descriptor(&bytes).expect("distinct spans must decode");
        assert_eq!(decoded.spans.len(), 3);
    }
}
