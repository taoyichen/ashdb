//! Test-vector corpus replay: `src/format.rs`'s record decoder against the
//! corpus computed by the machine-checked Rocq model
//! `verification/domains/storage-engine/models/rocq/Format.v`.
//!
//! This is the `test-vector-corpus` binding for `src/format.rs`
//! (the session contract section 3) -- the WEAKER of the two acceptable
//! forms, because the model chooses the inputs as well as the answers and
//! can therefore quietly stop covering what matters. Three things are done
//! about that, and none of them is a promise in a comment:
//!
//! 1. the corpus is an enumeration, not a hand-written list, and includes
//!    every buffer of length <= 2 exhaustively;
//! 2. its coverage of the six outcome classes is proved inside Rocq
//!    (`corpus_covers_every_outcome_class_computed`), not asserted here;
//! 3. this test re-counts the classes it actually replayed and fails if any
//!    class is thin, so a corpus that degenerated into one outcome cannot
//!    pass as a broad one.
//!
//!   `ASHDB_FORMAT_CORPUS`   corpus written by `format_corpus write`
//!   `ASHDB_FORMAT_RECEIPT`  path this test must write its tally to

mod common;

use ashdb::format::{decode_record_view, RawRecordView};
use ashdb::Error;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};

const CORPUS_MAGIC: &[u8; 8] = b"ASHFMTC1";
/// Every outcome class the record decoder can produce must be replayed at
/// least this many times. Mirrors `Format.minimum_per_class`.
const MINIMUM_PER_CLASS: u64 = 8;
const CLASS_NAMES: [&str; 6] = [
    "parsed",
    "record-truncated",
    "unknown-flags",
    "length-varint-truncated",
    "length-varint-overflow",
    "length-overflow",
];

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

    fn read_blob(&mut self) -> Vec<u8> {
        let length = self.read_u32() as usize;
        let mut buffer = vec![0u8; length];
        self.read_exact_bytes(&mut buffer);
        buffer
    }

    fn assert_at_end(&mut self, what: &str) {
        let mut leftover = Vec::new();
        self.inner
            .read_to_end(&mut leftover)
            .unwrap_or_else(|e| panic!("cannot drain {what}: {e}"));
        assert!(
            leftover.is_empty(),
            "{what} has {} trailing byte(s) -- the corpus is longer than its own count",
            leftover.len()
        );
    }
}

/// Classify exactly as `Format.record_outcome` does.
fn classify(buffer: &[u8], position: usize) -> (u8, Option<(RawRecordView<'_>, usize)>) {
    let mut cursor = position;
    match decode_record_view(buffer, &mut cursor) {
        Ok(view) => (0, Some((view, cursor))),
        Err(Error::Corrupt(message)) => {
            let tag = match message.as_str() {
                "record truncated" => 1,
                "varint truncated" => 3,
                "varint overflows u64" => 4,
                "length overflow" => 5,
                other if other.starts_with("unknown record flags") => 2,
                // Proved unreachable on a 64-bit target by
                // Format.length_conversion_never_fails. If it ever fires the
                // proof and the code have parted company.
                other => panic!("unclassified corrupt message: {other:?}"),
            };
            (tag, None)
        }
        Err(other) => panic!("decode_record_view returned a non-Corrupt error: {other:?}"),
    }
}

#[test]
fn format_matches_the_model_generated_corpus() {
    let corpus_path = std::env::var("ASHDB_FORMAT_CORPUS").ok();
    let receipt_path = std::env::var("ASHDB_FORMAT_RECEIPT").ok();
    let (Some(corpus_path), Some(receipt_path)) = (corpus_path, receipt_path) else {
        println!(
            "format corpus replay SKIPPED: set ASHDB_FORMAT_CORPUS and \
             ASHDB_FORMAT_RECEIPT. The domain gate sets both and then checks \
             the receipt."
        );
        return;
    };

    let mut corpus = ByteReader::open(&corpus_path);
    let mut magic = [0u8; 8];
    corpus.read_exact_bytes(&mut magic);
    assert_eq!(&magic, CORPUS_MAGIC, "corpus has the wrong magic");

    let vector_count = corpus.read_u32();
    assert!(vector_count > 0, "empty corpus");
    let mut replayed = [0u64; 8];

    for index in 0..vector_count {
        let input = corpus.read_blob();
        let position = corpus.read_u32() as usize;
        let expected_tag = corpus.read_u8();
        replayed[expected_tag as usize] += 1;

        let (actual_tag, parsed) = classify(&input, position);

        if expected_tag == 0 {
            let expected_flags = corpus.read_u8();
            let expected_key = corpus.read_blob();
            let expected_value = corpus.read_blob();
            let expected_timestamp = corpus.read_u64();
            let expected_consumed = corpus.read_u32() as usize;
            let (view, consumed) = parsed.unwrap_or_else(|| {
                panic!("vector {index}: model parsed it, decoder returned tag {actual_tag}; input {input:02x?}")
            });
            let actual_flags = u8::from(view.tombstone) | (u8::from(view.external) << 1);
            assert_eq!(
                (actual_flags, view.key, view.value, view.ts, consumed),
                (
                    expected_flags,
                    expected_key.as_slice(),
                    expected_value.as_slice(),
                    expected_timestamp,
                    expected_consumed
                ),
                "vector {index}: field mismatch on input {input:02x?}"
            );
        } else {
            if expected_tag == 2 {
                let expected_flags = corpus.read_u8();
                assert_eq!(
                    input.get(position).copied(),
                    Some(expected_flags),
                    "vector {index}: corpus names flags the input does not carry"
                );
            }
            assert_eq!(
                actual_tag, expected_tag,
                "vector {index}: model says {expected_tag}, decoder says {actual_tag}; input {input:02x?}"
            );
            assert!(
                parsed.is_none(),
                "vector {index}: model rejected it, decoder accepted it"
            );
        }
    }

    corpus.assert_at_end("corpus");

    // A corpus that collapsed into one outcome must not pass as a broad one.
    for (class, name) in CLASS_NAMES.iter().enumerate() {
        assert!(
            replayed[class] >= MINIMUM_PER_CLASS,
            "class '{name}' was replayed only {} time(s), below the declared \
             minimum {MINIMUM_PER_CLASS} -- the corpus is not covering what it claims",
            replayed[class]
        );
    }

    let receipt = common::create_file(&receipt_path);
    let mut receipt = BufWriter::new(receipt);
    writeln!(receipt, "corpus={corpus_path}").unwrap();
    writeln!(receipt, "vectors={vector_count}").unwrap();
    for (class, name) in CLASS_NAMES.iter().enumerate() {
        writeln!(receipt, "class_{name}={}", replayed[class]).unwrap();
    }
    writeln!(receipt, "mismatches=0").unwrap();
    receipt.flush().unwrap();

    println!(
        "format corpus: {vector_count} vectors replayed; parsed={} truncated={} \
         unknown-flags={} varint-truncated={} varint-overflow={} length-overflow={}",
        replayed[0], replayed[1], replayed[2], replayed[3], replayed[4], replayed[5]
    );
}
