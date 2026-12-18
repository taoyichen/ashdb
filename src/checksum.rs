//! Vendored CRC-32 (IEEE 802.3, polynomial 0xEDB88320).
//!
//! The checksum used by every on-disk structure. Self-contained by project
//! policy: no external crates. Produces bit-identical values to the widely
//! used `crc32fast` crate, so files written before this module existed keep
//! validating.
//!
//! Implementation: slicing-by-8 with compile-time-generated tables —
//! straightforward, allocation-free, and fast enough that commit latency
//! stays fsync-bound (multi-GB/s on current hardware). Correctness is
//! pinned by the standard check vectors below and a cross-check against a
//! bit-at-a-time reference implementation.

const POLYNOMIAL: u32 = 0xEDB8_8320;

const fn build_tables() -> [[u32; 256]; 8] {
    let mut tables = [[0u32; 256]; 8];
    let mut i: u32 = 0;
    while i < 256 {
        let mut crc = i;
        let mut bit = 0;
        while bit < 8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ POLYNOMIAL
            } else {
                crc >> 1
            };
            bit += 1;
        }
        tables[0][i as usize] = crc;
        i += 1;
    }
    let mut table = 1;
    while table < 8 {
        let mut i = 0;
        while i < 256 {
            let previous = tables[table - 1][i];
            tables[table][i] = (previous >> 8) ^ tables[0][(previous & 0xFF) as usize];
            i += 1;
        }
        table += 1;
    }
    tables
}

static TABLES: [[u32; 256]; 8] = build_tables();

/// CRC-32 (IEEE) of `bytes`, matching `crc32fast::hash`.
#[must_use]
pub fn crc32_ieee(bytes: &[u8]) -> u32 {
    !crc32_update(!0u32, bytes)
}

/// Incremental CRC-32 for streaming a large region without buffering it.
///
/// Start from `!0u32`, fold each chunk, finish with `!crc`. Lets a vlog
/// footer's CRC be validated in fixed-size reads (F23 — the whole crc list
/// no longer has to be resident at once). Any split point gives the same
/// answer; that is `chunking_does_not_change_the_checksum` in
/// `verification/domains/storage-engine/models/rocq/Checksum.v`.
#[must_use]
pub fn crc32_update(mut crc: u32, bytes: &[u8]) -> u32 {
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let low = crc ^ u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        let high = u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
        crc = TABLES[7][(low & 0xFF) as usize]
            ^ TABLES[6][((low >> 8) & 0xFF) as usize]
            ^ TABLES[5][((low >> 16) & 0xFF) as usize]
            ^ TABLES[4][((low >> 24) & 0xFF) as usize]
            ^ TABLES[3][(high & 0xFF) as usize]
            ^ TABLES[2][((high >> 8) & 0xFF) as usize]
            ^ TABLES[1][((high >> 16) & 0xFF) as usize]
            ^ TABLES[0][((high >> 24) & 0xFF) as usize];
    }
    for &byte in chunks.remainder() {
        crc = (crc >> 8) ^ TABLES[0][((crc ^ u32::from(byte)) & 0xFF) as usize];
    }
    // No final inversion: crc32_ieee applies it once at the end, so callers
    // can chain crc32_update across successive slices.
    crc
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Bit-at-a-time reference, straight from the polynomial definition.
    fn reference(bytes: &[u8]) -> u32 {
        let mut crc = !0u32;
        for &byte in bytes {
            crc ^= u32::from(byte);
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ POLYNOMIAL
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    #[test]
    fn standard_check_vectors() {
        // Published CRC-32/ISO-HDLC check values.
        assert_eq!(crc32_ieee(b""), 0x0000_0000);
        assert_eq!(crc32_ieee(b"a"), 0xE8B7_BE43);
        assert_eq!(crc32_ieee(b"abc"), 0x3524_41C2);
        assert_eq!(crc32_ieee(b"123456789"), 0xCBF4_3926);
        assert_eq!(
            crc32_ieee(b"The quick brown fox jumps over the lazy dog"),
            0x414F_A339
        );
    }

    #[test]
    fn matches_reference_on_all_lengths_and_alignments() {
        // Deterministic pseudo-random buffer; check every length 0..=257 so
        // the slicing-by-8 fast path, remainder path, and their boundary all
        // agree with the definitional implementation.
        let mut state = 0x1234_5678_9ABC_DEF0u64;
        let buffer: Vec<u8> = (0..257)
            .map(|_| {
                state = state
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                u8::try_from((state >> 32) & 0xff).expect("masked to one byte")
            })
            .collect();
        for length in 0..=buffer.len() {
            assert_eq!(
                crc32_ieee(&buffer[..length]),
                reference(&buffer[..length]),
                "length {length}"
            );
        }
    }
}
