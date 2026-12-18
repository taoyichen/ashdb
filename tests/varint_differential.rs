//! Differential test: `src/varint.rs` against the OCaml oracle extracted
//! from the machine-checked Rocq model
//! `verification/domains/storage-engine/models/rocq/Varint.v`.
//!
//! This is the Rust half of the `extraction-oracle` binding declared for
//! `src/varint.rs` in
//! `verification/domains/storage-engine/MODEL-CODE-BINDING.txt`
//! (the session contract section 3).  The two halves never share
//! code: the model computes in binary naturals with division and
//! multiplication, the Rust computes in `u64` with shifts and masks.
//!
//! HOW IT IS DRIVEN.  The domain gate
//! `verification/domains/storage-engine/scripts/run-domain-gate.sh`
//! builds the oracle, generates the corpus, runs the oracle over it and
//! then runs this test with the three environment variables below set.
//! Without them the test prints a notice and passes, because a plain
//! `cargo test` on a machine with no Rocq toolchain must not fail --
//! the gate, not `cargo test`, is what claims the differential ran, and
//! the gate proves it by checking the receipt this test writes.
//!
//!   `ASHDB_VARINT_CORPUS`         input corpus written by `oracle corpus`
//!   `ASHDB_VARINT_ORACLE_OUTPUT`  results written by `oracle run`
//!   `ASHDB_VARINT_RECEIPT`        path this test must write its tally to

mod common;

use ashdb::varint::{decode_u64, encode_u64};
use ashdb::Error;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};

const CORPUS_MAGIC: &[u8; 8] = b"ASHVARC1";
const RESULT_MAGIC: &[u8; 8] = b"ASHVARR1";

/// Padding placed in front of the buffer for the second decode of every
/// case, so that `decode_u64`'s cursor arithmetic is exercised at a
/// nonzero starting position and not only at zero.
const CURSOR_OFFSET_PADDING: [u8; 3] = [0xff, 0x00, 0x7f];

struct ByteReader {
    inner: BufReader<File>,
}

impl ByteReader {
    fn open(path: &str) -> Self {
        let file = File::open(path).unwrap_or_else(|e| panic!("cannot open {path}: {e}"));
        Self {
            inner: BufReader::with_capacity(1 << 20, file),
        }
    }

    fn read_exact_bytes(&mut self, buffer: &mut [u8]) {
        self.inner
            .read_exact(buffer)
            .unwrap_or_else(|e| panic!("short read: {e}"));
    }

    fn read_u8(&mut self) -> u8 {
        let mut buffer = [0u8; 1];
        self.read_exact_bytes(&mut buffer);
        buffer[0]
    }

    fn read_u32(&mut self) -> u32 {
        let mut buffer = [0u8; 4];
        self.read_exact_bytes(&mut buffer);
        u32::from_le_bytes(buffer)
    }

    fn read_u64(&mut self) -> u64 {
        let mut buffer = [0u8; 8];
        self.read_exact_bytes(&mut buffer);
        u64::from_le_bytes(buffer)
    }

    fn expect_magic(&mut self, magic: [u8; 8], what: &str) {
        let mut buffer = [0u8; 8];
        self.read_exact_bytes(&mut buffer);
        assert_eq!(buffer, magic, "{what} has the wrong magic");
    }

    /// Assert the stream is exhausted -- a truncated oracle output must
    /// not be able to masquerade as agreement.
    fn assert_at_end(&mut self, what: &str) {
        let mut leftover = Vec::new();
        self.inner
            .read_to_end(&mut leftover)
            .unwrap_or_else(|e| panic!("cannot drain {what}: {e}"));
        assert!(
            leftover.is_empty(),
            "{what} has {} trailing byte(s) -- the two sides disagree on case count",
            leftover.len()
        );
    }
}

/// Tag 0 = decoded, 1 = truncated input, 2 = overflowed u64.  Mirrors
/// `Varint.decode_outcome`.
fn rust_decode(bytes: &[u8]) -> (u8, u64, usize) {
    let mut position = 0usize;
    match decode_u64(bytes, &mut position) {
        Ok(value) => (0, value, position),
        Err(Error::Corrupt(message)) if message == "varint truncated" => (1, 0, position),
        Err(Error::Corrupt(message)) if message == "varint overflows u64" => (2, 0, position),
        Err(other) => panic!("decode_u64 returned an unclassified error: {other:?} on {bytes:?}"),
    }
}

fn fnv1a(accumulator: &mut u64, bytes: &[u8]) {
    for byte in bytes {
        *accumulator ^= u64::from(*byte);
        *accumulator = accumulator.wrapping_mul(0x1000_0000_01b3);
    }
}

/// Compare every encode case.  Hoisted out of the test body so the test
/// reads as the four steps it performs rather than as one long scroll.
fn compare_encode_cases(corpus: &mut ByteReader, oracle: &mut ByteReader, digest: &mut u64) -> u32 {
    // ---- encoding ----
    let encode_cases = corpus.read_u32();
    assert_eq!(
        encode_cases,
        oracle.read_u32(),
        "corpus and oracle disagree on the number of encode cases"
    );
    assert!(encode_cases > 0, "empty encode corpus");

    let mut encoded = Vec::with_capacity(16);
    let mut expected = [0u8; 16];
    for case in 0..encode_cases {
        let value = corpus.read_u64();
        let expected_length = usize::from(oracle.read_u8());
        assert!(
            expected_length <= expected.len(),
            "oracle claims a {expected_length}-byte encoding for {value}"
        );
        oracle.read_exact_bytes(&mut expected[..expected_length]);

        encoded.clear();
        encode_u64(value, &mut encoded);
        assert_eq!(
            encoded.as_slice(),
            &expected[..expected_length],
            "encode mismatch at case {case}: value {value}"
        );

        // Round-trip through the Rust decoder as well, so a codec that is
        // wrong in the same way on both sides of the model still shows up
        // if it is not self-consistent.
        let (tag, decoded, consumed) = rust_decode(&encoded);
        assert_eq!(
            (tag, decoded, consumed),
            (0u8, value, encoded.len()),
            "self roundtrip failed at case {case}: value {value}"
        );

        fnv1a(digest, &encoded);
    }
    encode_cases
}

/// Compare every decode case, each twice: once at cursor 0 and once at a
/// nonzero cursor, so the `pos` arithmetic is covered too.
fn compare_decode_cases(corpus: &mut ByteReader, oracle: &mut ByteReader, digest: &mut u64) -> u32 {
    // ---- decoding ----
    let decode_cases = corpus.read_u32();
    assert_eq!(
        decode_cases,
        oracle.read_u32(),
        "corpus and oracle disagree on the number of decode cases"
    );
    assert!(decode_cases > 0, "empty decode corpus");

    let mut input = vec![0u8; 256];
    let mut padded = Vec::with_capacity(256 + CURSOR_OFFSET_PADDING.len());
    for case in 0..decode_cases {
        let length = usize::from(corpus.read_u8());
        corpus.read_exact_bytes(&mut input[..length]);
        let bytes = &input[..length];

        let expected_tag = oracle.read_u8();
        let expected_value = oracle.read_u64();
        let expected_consumed = usize::from(oracle.read_u8());

        let actual = rust_decode(bytes);
        assert_eq!(
            actual,
            (expected_tag, expected_value, expected_consumed),
            "decode mismatch at case {case}: input {bytes:02x?}"
        );

        // Same input, cursor starting at a nonzero position.
        padded.clear();
        padded.extend_from_slice(&CURSOR_OFFSET_PADDING);
        padded.extend_from_slice(bytes);
        let mut position = CURSOR_OFFSET_PADDING.len();
        let offset_actual = match decode_u64(&padded, &mut position) {
            Ok(value) => (0u8, value, position - CURSOR_OFFSET_PADDING.len()),
            Err(Error::Corrupt(message)) if message == "varint truncated" => {
                (1, 0, position - CURSOR_OFFSET_PADDING.len())
            }
            Err(Error::Corrupt(message)) if message == "varint overflows u64" => {
                (2, 0, position - CURSOR_OFFSET_PADDING.len())
            }
            Err(other) => panic!("unclassified error at nonzero cursor: {other:?}"),
        };
        assert_eq!(
            offset_actual,
            actual,
            "decode at cursor {} differs from decode at cursor 0, case {case}: input {bytes:02x?}",
            CURSOR_OFFSET_PADDING.len()
        );

        fnv1a(digest, &[expected_tag]);
        fnv1a(digest, &expected_value.to_le_bytes());
        fnv1a(
            digest,
            &[u8::try_from(expected_consumed).expect("consumed <= 11")],
        );
    }
    decode_cases
}

#[test]
fn varint_matches_extracted_rocq_oracle() {
    let corpus_path = std::env::var("ASHDB_VARINT_CORPUS").ok();
    let oracle_path = std::env::var("ASHDB_VARINT_ORACLE_OUTPUT").ok();
    let receipt_path = std::env::var("ASHDB_VARINT_RECEIPT").ok();

    let (Some(corpus_path), Some(oracle_path), Some(receipt_path)) =
        (corpus_path, oracle_path, receipt_path)
    else {
        println!(
            "varint differential SKIPPED: set ASHDB_VARINT_CORPUS, \
                 ASHDB_VARINT_ORACLE_OUTPUT and ASHDB_VARINT_RECEIPT. \
                 The domain gate sets all three and then checks the receipt."
        );
        return;
    };

    let mut corpus = ByteReader::open(&corpus_path);
    let mut oracle = ByteReader::open(&oracle_path);
    corpus.expect_magic(*CORPUS_MAGIC, "corpus");
    oracle.expect_magic(*RESULT_MAGIC, "oracle output");

    let mut digest = 0xcbf2_9ce4_8422_2325u64;

    let encode_cases = compare_encode_cases(&mut corpus, &mut oracle, &mut digest);
    let decode_cases = compare_decode_cases(&mut corpus, &mut oracle, &mut digest);

    corpus.assert_at_end("corpus");
    oracle.assert_at_end("oracle output");

    let receipt = common::create_file(&receipt_path);
    let mut receipt = BufWriter::new(receipt);
    writeln!(receipt, "corpus={corpus_path}").unwrap();
    writeln!(receipt, "oracle_output={oracle_path}").unwrap();
    writeln!(receipt, "encode_cases={encode_cases}").unwrap();
    writeln!(receipt, "decode_cases={decode_cases}").unwrap();
    writeln!(receipt, "decode_cases_at_nonzero_cursor={decode_cases}").unwrap();
    writeln!(receipt, "mismatches=0").unwrap();
    writeln!(receipt, "digest={digest:016x}").unwrap();
    receipt.flush().unwrap();

    println!(
        "varint differential: {encode_cases} encode cases, {decode_cases} decode cases \
         (each decoded twice), digest {digest:016x}"
    );
}
