//! Differential test: `src/checksum.rs` against the OCaml oracle extracted
//! from the machine-checked Rocq model
//! `verification/domains/storage-engine/models/rocq/Checksum.v`.
//!
//! Rust half of the `extraction-oracle` binding for `src/checksum.rs`.
//! The two sides share no code: the model runs the bit-at-a-time LFSR
//! straight from the polynomial, the Rust runs slicing-by-8 over
//! compile-time tables.  The chain section of the corpus is the part that
//! earns its keep -- `crc32_ieee` can never drive the register from an
//! arbitrary starting value, and an arbitrary starting value is exactly
//! what the slicing-by-8 path sees on every chunk after the first.
//!
//! It also carries the BURST SAMPLING.  Checksum.v now proves burst
//! detection universally, so this sampling is no longer the only evidence
//! for the class -- it is a differential over the FAST PATH, which is
//! where an implementation bug would live even when the mathematics is
//! settled.  The receipt still says "sampled", because 2,000,000 draws is
//! what happened here; the proof lives in Checksum.v, not in this file.
//!
//!   `ASHDB_CHECKSUM_CORPUS`         input corpus written by `corpus`
//!   `ASHDB_CHECKSUM_ORACLE_OUTPUT`  results written by `run`
//!   `ASHDB_CHECKSUM_RECEIPT`        path this test must write its tally to

mod common;

use ashdb::checksum::{crc32_ieee, crc32_update};
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};

const CORPUS_MAGIC: &[u8; 8] = b"ASHCRCC1";
const RESULT_MAGIC: &[u8; 8] = b"ASHCRCR1";

/// Burst samples drawn when the differential runs.  The class is proved
/// in Checksum.v; this number says how much of the Rust fast path was
/// exercised against it, and nothing more.
const BURST_SAMPLES: u32 = 2_000_000;
/// Exhaustive single-bit sweep over messages of this many bytes or fewer.
const SINGLE_BIT_SWEEP_LENGTH: usize = 64;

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

    fn read_u32(&mut self) -> u32 {
        let mut buffer = [0u8; 4];
        self.read_exact_bytes(&mut buffer);
        u32::from_le_bytes(buffer)
    }

    fn expect_magic(&mut self, magic: [u8; 8], what: &str) {
        let mut buffer = [0u8; 8];
        self.read_exact_bytes(&mut buffer);
        assert_eq!(buffer, magic, "{what} has the wrong magic");
    }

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

    fn read_message(&mut self, buffer: &mut Vec<u8>) {
        let length = self.read_u32() as usize;
        buffer.resize(length, 0);
        self.read_exact_bytes(&mut buffer[..length]);
    }
}

struct Xorshift(u64);

impl Xorshift {
    const fn next_u64(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    const fn below(&mut self, bound: u64) -> u64 {
        self.next_u64() % bound
    }

    /// Deliberately not `const`: it mutates the generator state.
    fn byte(&mut self) -> u8 {
        u8::try_from(self.next_u64() & 0xff).expect("masked to one byte")
    }
}

fn fnv1a(accumulator: &mut u64, bytes: &[u8]) {
    for byte in bytes {
        *accumulator ^= u64::from(*byte);
        *accumulator = accumulator.wrapping_mul(0x1000_0000_01b3);
    }
}

/// The exhaustive single-bit sweep.  This class IS proved in Checksum.v
/// (`every_single_bit_flip_is_detected`); asserting it directly against the
/// Rust as well means a differential that somehow agreed with a broken
/// model would still be caught here.
fn sweep_single_bit_flips(generator: &mut Xorshift) -> u64 {
    // ---- single-bit sweep: exhaustive, and PROVED in Checksum.v ----
    // The theorem is about the model; this sweep is the same statement
    // asserted directly against the Rust, so a differential that somehow
    // agreed with a broken model would still be caught here.
    let mut single_bit_cases = 0u64;
    for length in 1..=SINGLE_BIT_SWEEP_LENGTH {
        let base: Vec<u8> = (0..length).map(|_| generator.byte()).collect();
        let baseline = crc32_ieee(&base);
        for index in 0..length {
            for bit in 0..8 {
                let mut corrupted = base.clone();
                corrupted[index] ^= 1u8 << bit;
                assert_ne!(
                    crc32_ieee(&corrupted),
                    baseline,
                    "single-bit flip at byte {index} bit {bit} of a {length}-byte message \
                     did not change the CRC"
                );
                single_bit_cases += 1;
            }
        }
    }
    single_bit_cases
}

/// Burst sampling.  The class is proved -- see Checksum.v's
/// `every_burst_error_of_at_most_32_bits_is_detected` -- so what this
/// buys is coverage of the slicing-by-8 path, not belief in the theorem.
/// Widths run 1..=32, exactly the range the theorem covers.
fn sample_bursts(generator: &mut Xorshift) -> u64 {
    // ---- burst sampling: proved class, sampled implementation ----
    let mut burst_cases = 0u64;
    let mut widest_burst = 0u32;
    for _ in 0..BURST_SAMPLES {
        let length = 5 + usize::try_from(generator.below(60)).expect("below 60");
        let base: Vec<u8> = (0..length).map(|_| generator.byte()).collect();
        let total_bits = (length * 8) as u64;
        let width = 1 + u32::try_from(generator.below(32)).expect("below 32");
        let start = generator.below(total_bits - u64::from(width) + 1);
        // A burst must actually corrupt something, and its first bit is set
        // by definition of burst length.
        let mut corrupted = base.clone();
        let mut pattern_is_zero = true;
        for offset in 0..u64::from(width) {
            let set = offset == 0 || generator.next_u64() & 1 == 1;
            if set {
                let position = start + offset;
                corrupted[(position / 8) as usize] ^= 1u8 << (position % 8);
                pattern_is_zero = false;
            }
        }
        assert!(
            !pattern_is_zero,
            "burst generator produced an empty pattern"
        );
        assert_ne!(
            crc32_ieee(&corrupted),
            crc32_ieee(&base),
            "burst of width {width} at bit {start} of a {length}-byte message \
             did not change the CRC"
        );
        burst_cases += 1;
        widest_burst = widest_burst.max(width);
    }
    assert_eq!(
        widest_burst, 32,
        "burst sampling never reached width 32 -- the width generator is not covering its range"
    );
    burst_cases
}

#[test]
fn checksum_matches_extracted_rocq_oracle() {
    let corpus_path = std::env::var("ASHDB_CHECKSUM_CORPUS").ok();
    let oracle_path = std::env::var("ASHDB_CHECKSUM_ORACLE_OUTPUT").ok();
    let receipt_path = std::env::var("ASHDB_CHECKSUM_RECEIPT").ok();

    let (Some(corpus_path), Some(oracle_path), Some(receipt_path)) =
        (corpus_path, oracle_path, receipt_path)
    else {
        println!(
            "checksum differential SKIPPED: set ASHDB_CHECKSUM_CORPUS, \
             ASHDB_CHECKSUM_ORACLE_OUTPUT and ASHDB_CHECKSUM_RECEIPT. \
             The domain gate sets all three and then checks the receipt."
        );
        return;
    };

    let mut corpus = ByteReader::open(&corpus_path);
    let mut oracle = ByteReader::open(&oracle_path);
    corpus.expect_magic(*CORPUS_MAGIC, "corpus");
    oracle.expect_magic(*RESULT_MAGIC, "oracle output");

    let mut digest = 0xcbf2_9ce4_8422_2325u64;
    let mut message = Vec::with_capacity(4096);

    // ---- whole-message CRC ----
    let message_cases = corpus.read_u32();
    assert_eq!(
        message_cases,
        oracle.read_u32(),
        "corpus and oracle disagree on the number of message cases"
    );
    assert!(message_cases > 0, "empty message corpus");
    let mut message_bytes = 0u64;

    for case in 0..message_cases {
        corpus.read_message(&mut message);
        let expected = oracle.read_u32();
        let actual = crc32_ieee(&message);
        assert_eq!(
            actual,
            expected,
            "crc32_ieee mismatch at case {case}: {} byte(s)",
            message.len()
        );
        message_bytes += message.len() as u64;
        fnv1a(&mut digest, &expected.to_le_bytes());
    }

    // ---- incremental update from an arbitrary register ----
    let chain_cases = corpus.read_u32();
    assert_eq!(
        chain_cases,
        oracle.read_u32(),
        "corpus and oracle disagree on the number of chain cases"
    );
    assert!(chain_cases > 0, "empty chain corpus");

    for case in 0..chain_cases {
        let initial = corpus.read_u32();
        corpus.read_message(&mut message);
        let expected = oracle.read_u32();
        let actual = crc32_update(initial, &message);
        assert_eq!(
            actual,
            expected,
            "crc32_update mismatch at case {case}: initial {initial:#010x}, {} byte(s)",
            message.len()
        );
        message_bytes += message.len() as u64;

        // Splitting a chunk must not change the answer -- that is the whole
        // contract of the streaming API, and it is the property the
        // slicing-by-8 remainder path is most likely to break.
        if !message.is_empty() {
            let split = (case as usize) % message.len();
            let folded = crc32_update(crc32_update(initial, &message[..split]), &message[split..]);
            assert_eq!(
                folded, actual,
                "chunked crc32_update differs from one-shot at case {case}, split {split}"
            );
        }
        fnv1a(&mut digest, &expected.to_le_bytes());
    }

    corpus.assert_at_end("corpus");
    oracle.assert_at_end("oracle output");

    let mut generator = Xorshift(0x2026_0820_0000_0001);
    let single_bit_cases = sweep_single_bit_flips(&mut generator);
    let burst_cases = sample_bursts(&mut generator);

    let receipt = common::create_file(&receipt_path);
    let mut receipt = BufWriter::new(receipt);
    writeln!(receipt, "corpus={corpus_path}").unwrap();
    writeln!(receipt, "oracle_output={oracle_path}").unwrap();
    writeln!(receipt, "message_cases={message_cases}").unwrap();
    writeln!(receipt, "chain_cases={chain_cases}").unwrap();
    writeln!(receipt, "message_bytes={message_bytes}").unwrap();
    writeln!(receipt, "single_bit_cases_proved={single_bit_cases}").unwrap();
    writeln!(receipt, "burst_cases_sampled_proved_class={burst_cases}").unwrap();
    writeln!(receipt, "mismatches=0").unwrap();
    writeln!(receipt, "digest={digest:016x}").unwrap();
    receipt.flush().unwrap();

    println!(
        "checksum differential: {message_cases} message cases, {chain_cases} chain cases, \
         {message_bytes} message bytes, {single_bit_cases} single-bit flips (proved class), \
         {burst_cases} burst samples (proved class), digest {digest:016x}"
    );
}
