//! LEB128 varint encoding for u64.

use crate::error::{Error, Result};

pub fn encode_u64(mut v: u64, out: &mut Vec<u8>) {
    loop {
        let b = (v & 0x7f) as u8;
        v >>= 7;
        if v == 0 {
            out.push(b);
            return;
        }
        out.push(b | 0x80);
    }
}

/// Decode one LEB128 varint starting at `*pos`, advancing `*pos` past it.
///
/// # Errors
///
/// `Corrupt("varint truncated")` when the buffer ends mid-varint; `*pos` is
/// left at the missing byte.  `Corrupt("varint overflows u64")` when the
/// encoding needs more than 64 bits — an eleventh byte, or a tenth whose
/// payload exceeds 1; `*pos` has already advanced past the offending byte.
/// Both are proved exhaustive in
/// `verification/domains/storage-engine/models/rocq/Varint.v`
/// (`decode_is_total`).
pub fn decode_u64(buf: &[u8], pos: &mut usize) -> Result<u64> {
    let mut v: u64 = 0;
    let mut shift: u32 = 0;
    loop {
        let b = *buf
            .get(*pos)
            .ok_or_else(|| Error::Corrupt("varint truncated".into()))?;
        *pos += 1;
        if shift > 63 || (shift == 63 && (b & 0x7f) > 1) {
            return Err(Error::Corrupt("varint overflows u64".into()));
        }
        v |= u64::from(b & 0x7f) << shift;
        if b & 0x80 == 0 {
            return Ok(v);
        }
        shift += 7;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip() {
        for v in [0u64, 1, 127, 128, 300, u64::from(u32::MAX), u64::MAX] {
            let mut buf = Vec::new();
            encode_u64(v, &mut buf);
            let mut pos = 0;
            assert_eq!(decode_u64(&buf, &mut pos).unwrap(), v);
            assert_eq!(pos, buf.len());
        }
    }

    #[test]
    fn truncated_fails() {
        let mut buf = Vec::new();
        encode_u64(u64::MAX, &mut buf);
        buf.pop();
        let mut pos = 0;
        assert!(decode_u64(&buf, &mut pos).is_err());
    }
}
