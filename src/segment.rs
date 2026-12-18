//! One immutable segment file: open (footer-validated), point get, range
//! iteration over raw records (tombstones included). Blocks are read on
//! demand and CRC-verified; memory use is O(one block).

use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

use crate::error::{Error, Result};
use crate::format::{self, BlockHandle, RawRecord};

pub struct Segment {
    file: File,
    pub path: PathBuf,
    file_len: u64,
    blocks: Vec<BlockHandle>,
    record_count: u64,
    max_key: Option<Vec<u8>>,
}

fn read_at(file: &File, buf: &mut [u8], offset: u64) -> Result<()> {
    file.read_exact_at(buf, offset).map_err(|e| {
        if e.kind() == io::ErrorKind::UnexpectedEof {
            Error::Corrupt("file truncated".into())
        } else {
            Error::Io(e)
        }
    })
}

impl Segment {
    /// Open and validate a segment file. Validation covers header, tail and
    /// the CRC-protected index; block payloads are verified on read.
    pub fn open(path: &Path) -> Result<Segment> {
        let file = File::open(path)?;
        let len = file.metadata()?.len();
        if len < format::HEADER_LEN + format::TAIL_LEN {
            return Err(Error::Corrupt("file too short".into()));
        }

        let mut header = [0u8; format::HEADER_LEN as usize];
        read_at(&file, &mut header, 0)?;
        format::check_header(&header)?;

        let mut tail_buf = [0u8; format::TAIL_LEN as usize];
        read_at(&file, &mut tail_buf, len - format::TAIL_LEN)?;
        let tail = format::decode_tail(&tail_buf)?;

        let index_end = len - format::TAIL_LEN;
        if tail.index_offset < format::HEADER_LEN
            || (tail.index_offset.checked_add(tail.index_len as u64) != Some(index_end))
        {
            return Err(Error::Corrupt("index region does not fit file".into()));
        }
        // A corrupt tail must not drive a multi-GB allocation before its CRC
        // is ever checked. 64MB of index ≈ millions of blocks — far beyond
        // this format's design range.
        const MAX_INDEX_LEN: u32 = 64 << 20;
        if tail.index_len > MAX_INDEX_LEN {
            return Err(Error::Corrupt("index length exceeds format limit".into()));
        }

        let mut index_buf = vec![0u8; tail.index_len as usize];
        read_at(&file, &mut index_buf, tail.index_offset)?;
        if crate::checksum::crc32_ieee(&index_buf) != tail.index_crc {
            return Err(Error::Corrupt("index CRC mismatch".into()));
        }
        let idx = format::decode_index(&index_buf)?;

        // Blocks must tile [HEADER_LEN, index_offset) exactly, in key order.
        let mut expected_offset = format::HEADER_LEN;
        let mut prev_key: Option<&[u8]> = None;
        for b in &idx.blocks {
            if b.offset != expected_offset {
                return Err(Error::Corrupt("blocks not contiguous".into()));
            }
            expected_offset = b
                .offset
                .checked_add(b.len as u64)
                .ok_or_else(|| Error::Corrupt("block extent overflow".into()))?;
            if let Some(pk) = prev_key {
                if b.first_key.as_slice() <= pk {
                    return Err(Error::Corrupt("block first keys not ascending".into()));
                }
            }
            prev_key = Some(&b.first_key);
        }
        if expected_offset != tail.index_offset {
            return Err(Error::Corrupt("blocks do not fill data region".into()));
        }
        if idx.blocks.is_empty() != idx.max_key.is_none() {
            return Err(Error::Corrupt("max_key presence mismatch".into()));
        }

        Ok(Segment {
            file,
            path: path.to_path_buf(),
            file_len: len,
            blocks: idx.blocks,
            record_count: idx.record_count,
            max_key: idx.max_key,
        })
    }

    pub fn record_count(&self) -> u64 {
        self.record_count
    }

    pub fn block_count(&self) -> usize {
        self.blocks.len()
    }

    pub fn file_len(&self) -> u64 {
        self.file_len
    }

    pub fn min_key(&self) -> Option<&[u8]> {
        self.blocks.first().map(|b| b.first_key.as_slice())
    }

    pub fn max_key(&self) -> Option<&[u8]> {
        self.max_key.as_deref()
    }

    /// May this segment contain `key`? (bounds check only)
    pub fn covers(&self, key: &[u8]) -> bool {
        match (self.min_key(), self.max_key()) {
            (Some(mn), Some(mx)) => key >= mn && key <= mx,
            _ => false,
        }
    }

    /// CRC-verified raw bytes of block `i`.
    fn read_block_bytes(&self, i: usize) -> Result<Vec<u8>> {
        let b = &self.blocks[i];
        let mut buf = vec![0u8; b.len as usize];
        read_at(&self.file, &mut buf, b.offset)?;
        if crate::checksum::crc32_ieee(&buf) != b.crc {
            return Err(Error::Corrupt(format!(
                "block {i} CRC mismatch in {}",
                self.path.display()
            )));
        }
        Ok(buf)
    }

    fn read_block(&self, i: usize) -> Result<Vec<RawRecord>> {
        format::parse_block(&self.read_block_bytes(i)?)
    }

    /// Index of the block that could contain `key`: the last block whose
    /// first_key <= key. None if key sorts before every block.
    fn block_for(&self, key: &[u8]) -> Option<usize> {
        let n = self
            .blocks
            .partition_point(|b| b.first_key.as_slice() <= key);
        n.checked_sub(1)
    }

    /// Point lookup of the raw record (which may be a tombstone).
    pub fn get_raw(&self, key: &[u8]) -> Result<Option<RawRecord>> {
        if !self.covers(key) {
            return Ok(None);
        }
        let Some(bi) = self.block_for(key) else {
            return Ok(None);
        };
        // Lazy scan: decode borrowed views in place and materialize only a
        // match — no per-record value allocations, while still validating
        // the WHOLE block's strict key order so a point read is exactly as
        // loud about a malformed block as a range scan (DESIGN.md §3b
        // invariant; round-A review finding). previous_key reuses one small
        // buffer across records.
        let buf = self.read_block_bytes(bi)?;
        let mut position = 0usize;
        let mut found: Option<crate::format::RawRecord> = None;
        let mut previous_key: Vec<u8> = Vec::new();
        let mut first = true;
        while position < buf.len() {
            let view = format::decode_record_view(&buf, &mut position)?;
            if !first && previous_key.as_slice() >= view.key {
                return Err(Error::Corrupt("block keys not strictly ascending".into()));
            }
            first = false;
            previous_key.clear();
            previous_key.extend_from_slice(view.key);
            if found.is_none() && view.key == key {
                found = Some(view.to_owned());
            }
        }
        Ok(found)
    }

    /// Raw range scan over [from, to) in key order; unbounded side when None.
    pub fn range_raw(&self, from: Option<&[u8]>, to: Option<&[u8]>) -> SegmentIterator<'_> {
        let start_block = match from {
            Some(f) => self.block_for(f).unwrap_or(0),
            None => 0,
        };
        SegmentIterator {
            segment: self,
            from: from.map(|f| f.to_vec()),
            to: to.map(|t| t.to_vec()),
            next_block: start_block,
            records: Vec::new().into_iter(),
            done: false,
        }
    }
}

pub struct SegmentIterator<'a> {
    segment: &'a Segment,
    from: Option<Vec<u8>>,
    to: Option<Vec<u8>>,
    next_block: usize,
    records: std::vec::IntoIter<RawRecord>,
    done: bool,
}

impl<'a> Iterator for SegmentIterator<'a> {
    type Item = Result<RawRecord>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        loop {
            if let Some(r) = self.records.next() {
                if let Some(f) = &self.from {
                    if r.key < *f {
                        continue; // records before `from` in the start block
                    }
                }
                if let Some(t) = &self.to {
                    if r.key >= *t {
                        self.done = true;
                        return None;
                    }
                }
                return Some(Ok(r));
            }
            if self.next_block >= self.segment.blocks.len() {
                self.done = true;
                return None;
            }
            match self.segment.read_block(self.next_block) {
                Ok(v) => {
                    self.next_block += 1;
                    self.records = v.into_iter();
                }
                Err(e) => {
                    self.done = true;
                    return Some(Err(e));
                }
            }
        }
    }
}
