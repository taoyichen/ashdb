//! Manifest file codec (DESIGN.md §3a). A manifest is the version: a small,
//! CRC-protected list of the immutable segment files (runs, newest first)
//! that constitute the database at that version.

use crate::error::{Error, Result};
use crate::varint;

pub const MANIFEST_MAGIC: [u8; 8] = *b"ASHDBMF1";
pub const MANIFEST_TAIL_MAGIC: [u8; 8] = *b"ASHDBMFE";
pub const MANIFEST_VERSION: u32 = 2;
/// Sanity cap on the whole manifest file; guards hostile/corrupt lengths.
pub const MAX_MANIFEST_LEN: u64 = 16 << 20;

const HEADER_LEN: usize = 16; // magic(8) + version(4) + reserved(4)
const TAIL_LEN: usize = 12; // payload_crc(4) + magic(8)

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunMetadata {
    /// Path relative to the database directory, e.g.
    /// "segment/8412.0.segment". Never absolute, never "..".
    pub path: String,
    pub file_len: u64,
    /// Raw records including tombstones and shadowed keys.
    pub record_count: u64,
    pub bounds: Option<(Vec<u8>, Vec<u8>)>,
    /// Vlogs referenced by this run's external descriptors, with the byte
    /// count this run's records actually reference in each (DESIGN.md §10c).
    pub vlog_references: Vec<(String, u64)>,
}

/// Encode a complete manifest file (header + payload + crc + tail magic).
pub fn encode(runs: &[RunMetadata]) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&(runs.len() as u32).to_le_bytes());
    for r in runs {
        varint::encode_u64(r.path.len() as u64, &mut payload);
        payload.extend_from_slice(r.path.as_bytes());
        payload.extend_from_slice(&r.file_len.to_le_bytes());
        payload.extend_from_slice(&r.record_count.to_le_bytes());
        match &r.bounds {
            Some((min, max)) => {
                payload.push(1);
                varint::encode_u64(min.len() as u64, &mut payload);
                payload.extend_from_slice(min);
                varint::encode_u64(max.len() as u64, &mut payload);
                payload.extend_from_slice(max);
            }
            None => payload.push(0),
        }
        varint::encode_u64(r.vlog_references.len() as u64, &mut payload);
        for (path, live_bytes) in &r.vlog_references {
            varint::encode_u64(path.len() as u64, &mut payload);
            payload.extend_from_slice(path.as_bytes());
            varint::encode_u64(*live_bytes, &mut payload);
        }
    }
    let mut out = Vec::with_capacity(HEADER_LEN + payload.len() + TAIL_LEN);
    out.extend_from_slice(&MANIFEST_MAGIC);
    out.extend_from_slice(&MANIFEST_VERSION.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&payload);
    out.extend_from_slice(&crate::checksum::crc32_ieee(&payload).to_le_bytes());
    out.extend_from_slice(&MANIFEST_TAIL_MAGIC);
    out
}

pub fn is_manifest(first8: &[u8]) -> bool {
    first8.len() >= 8 && first8[..8] == MANIFEST_MAGIC
}

fn take<'a>(buf: &'a [u8], pos: &mut usize, n: usize) -> Result<&'a [u8]> {
    let end = pos
        .checked_add(n)
        .ok_or_else(|| Error::Corrupt("manifest length overflow".into()))?;
    if end > buf.len() {
        return Err(Error::Corrupt("manifest truncated".into()));
    }
    let s = &buf[*pos..end];
    *pos = end;
    Ok(s)
}

fn decode_len(buf: &[u8], pos: &mut usize) -> Result<usize> {
    let v = varint::decode_u64(buf, pos)?;
    usize::try_from(v).map_err(|_| Error::Corrupt("manifest length exceeds usize".into()))
}

/// Only paths we generate ourselves are legal: relative, no "..", non-empty.
/// Anything else in a manifest is corruption (or hostile) — a path escaping
/// the database directory must never be followed.
fn validate_path(p: &str) -> Result<()> {
    if p.is_empty() || p.starts_with('/') {
        return Err(Error::Corrupt("manifest run path empty or absolute".into()));
    }
    if p.split('/').any(|c| c == ".." || c == "." || c.is_empty()) {
        return Err(Error::Corrupt("manifest run path escapes directory".into()));
    }
    Ok(())
}

/// Decode a complete manifest file. Strict: every byte accounted for.
pub fn decode(buf: &[u8]) -> Result<Vec<RunMetadata>> {
    if buf.len() < HEADER_LEN + TAIL_LEN {
        return Err(Error::Corrupt("manifest too short".into()));
    }
    if buf[..8] != MANIFEST_MAGIC {
        return Err(Error::Corrupt("bad manifest magic".into()));
    }
    let ver = u32::from_le_bytes(buf[8..12].try_into().unwrap());
    if ver != MANIFEST_VERSION {
        return Err(Error::Corrupt(format!(
            "unsupported manifest version {ver}"
        )));
    }
    let tail_at = buf.len() - TAIL_LEN;
    if buf[tail_at + 4..] != MANIFEST_TAIL_MAGIC {
        return Err(Error::Corrupt("bad manifest tail magic".into()));
    }
    let payload = &buf[HEADER_LEN..tail_at];
    let crc = u32::from_le_bytes(buf[tail_at..tail_at + 4].try_into().unwrap());
    if crate::checksum::crc32_ieee(payload) != crc {
        return Err(Error::Corrupt("manifest CRC mismatch".into()));
    }

    let mut pos = 0;
    let n = u32::from_le_bytes(take(payload, &mut pos, 4)?.try_into().unwrap()) as usize;
    // Smallest run entry: 1B path len + 1B path + 8 + 8 + 1B bounds flag.
    if n > payload.len() / 19 {
        return Err(Error::Corrupt("n_runs exceeds manifest size".into()));
    }
    let mut runs = Vec::with_capacity(n);
    for _ in 0..n {
        let plen = decode_len(payload, &mut pos)?;
        let path = String::from_utf8(take(payload, &mut pos, plen)?.to_vec())
            .map_err(|_| Error::Corrupt("manifest run path not UTF-8".into()))?;
        validate_path(&path)?;
        let file_len = u64::from_le_bytes(take(payload, &mut pos, 8)?.try_into().unwrap());
        let record_count = u64::from_le_bytes(take(payload, &mut pos, 8)?.try_into().unwrap());
        let has_bounds = *payload
            .get(pos)
            .ok_or_else(|| Error::Corrupt("manifest truncated".into()))?;
        pos += 1;
        let bounds = match has_bounds {
            0 => None,
            1 => {
                let mlen = decode_len(payload, &mut pos)?;
                let min = take(payload, &mut pos, mlen)?.to_vec();
                let xlen = decode_len(payload, &mut pos)?;
                let max = take(payload, &mut pos, xlen)?.to_vec();
                Some((min, max))
            }
            b => return Err(Error::Corrupt(format!("bad bounds flag {b}"))),
        };
        let vlog_count = varint::decode_u64(payload, &mut pos)?;
        // Each entry is at least 3 bytes; bound before allocating.
        if vlog_count > (payload.len() / 3) as u64 {
            return Err(Error::Corrupt(
                "vlog reference count exceeds manifest".into(),
            ));
        }
        let mut vlog_references = Vec::with_capacity(vlog_count as usize);
        for _ in 0..vlog_count {
            let vlog_path_len = decode_len(payload, &mut pos)?;
            let vlog_path = String::from_utf8(take(payload, &mut pos, vlog_path_len)?.to_vec())
                .map_err(|_| Error::Corrupt("vlog path not UTF-8".into()))?;
            validate_path(&vlog_path)?;
            let live_bytes = varint::decode_u64(payload, &mut pos)?;
            vlog_references.push((vlog_path, live_bytes));
        }
        runs.push(RunMetadata {
            path,
            file_len,
            record_count,
            bounds,
            vlog_references,
        });
    }
    if pos != payload.len() {
        return Err(Error::Corrupt("trailing bytes in manifest".into()));
    }
    Ok(runs)
}

/// Best-effort extraction of run paths from possibly-damaged bytes, for gc's
/// referenced-set. Returns None if the bytes don't parse as a manifest at all.
pub fn try_run_paths(buf: &[u8]) -> Option<Vec<String>> {
    decode(buf).ok().map(|runs| {
        // Every file this version references: segments AND their vlogs —
        // gc's referenced-set spans both (DESIGN.md §10c).
        let mut paths = Vec::new();
        for run in runs {
            paths.push(run.path);
            for (vlog_path, _) in run.vlog_references {
                paths.push(vlog_path);
            }
        }
        paths
    })
}
