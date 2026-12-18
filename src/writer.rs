//! Streaming segment writer: accepts a strictly-ascending raw-record stream
//! (tombstones included), cuts ~block_target_bytes blocks, writes index + tail,
//! fsyncs. Memory use is O(block_target_bytes + index), independent of size.

use std::fs::File;
use std::io::{BufWriter, Write};

use std::collections::BTreeMap;

use crate::error::{Error, Result};
use crate::format::{self, BlockHandle};

fn varint_length(mut v: u64) -> usize {
    let mut n = 1;
    while v >= 0x80 {
        v >>= 7;
        n += 1;
    }
    n
}

/// What finish() hands back: everything the caller needs to reference the
/// segment from a manifest without reopening it.
pub struct SegmentMetadata {
    pub record_count: u64,
    pub file_len: u64,
    pub bounds: Option<(Vec<u8>, Vec<u8>)>,
    /// Distinct vlogs referenced by this segment's external descriptors,
    /// with the live bytes referenced in each (DESIGN.md §10c).
    pub vlog_references: Vec<(String, u64)>,
}

pub struct SnapshotWriter {
    w: BufWriter<File>,
    offset: u64,
    block_target_bytes: usize,
    block_buffer: Vec<u8>,
    block_first_key: Option<Vec<u8>>,
    handles: Vec<BlockHandle>,
    first_key: Option<Vec<u8>>,
    last_key: Option<Vec<u8>>,
    count: u64,
    vlog_references: BTreeMap<String, u64>,
}

impl SnapshotWriter {
    pub fn new(file: File, block_target_bytes: usize) -> Result<Self> {
        let mut w = BufWriter::new(file);
        let mut header = Vec::with_capacity(format::HEADER_LEN as usize);
        format::encode_header(&mut header);
        w.write_all(&header)?;
        Ok(SnapshotWriter {
            w,
            offset: format::HEADER_LEN,
            block_target_bytes: block_target_bytes.max(1),
            block_buffer: Vec::new(),
            block_first_key: None,
            handles: Vec::new(),
            first_key: None,
            last_key: None,
            count: 0,
            vlog_references: BTreeMap::new(),
        })
    }

    pub fn add_raw(
        &mut self,
        key: &[u8],
        value: &[u8],
        ts: u64,
        tombstone: bool,
        external: bool,
    ) -> Result<()> {
        if external {
            // Accumulate this run's vlog reference table as records stream
            // through — the writer is the one place every surviving
            // descriptor passes.
            let descriptor = format::decode_descriptor(value)?;
            for span in &descriptor.spans {
                *self
                    .vlog_references
                    .entry(span.vlog_path.clone())
                    .or_default() += span.len;
            }
        }
        if let Some(last) = &self.last_key {
            if key <= last.as_slice() {
                return Err(Error::Corrupt(
                    "writer fed keys out of order (merge bug)".into(),
                ));
            }
        }
        // An oversized record gets a block of its own (DESIGN.md §3b): flush
        // buffered small records first so they stay in a normal-sized block
        // with their own CRC instead of sharing one giant checksum unit.
        let record_length = 1
            + varint_length(key.len() as u64)
            + varint_length(value.len() as u64)
            + 8
            + key.len()
            + value.len();
        if record_length >= self.block_target_bytes && !self.block_buffer.is_empty() {
            self.flush_block()?;
        }
        if self.block_first_key.is_none() {
            self.block_first_key = Some(key.to_vec());
        }
        if self.first_key.is_none() {
            self.first_key = Some(key.to_vec());
        }
        format::encode_record(&mut self.block_buffer, key, value, ts, tombstone, external);
        self.last_key = Some(key.to_vec());
        self.count += 1;
        if self.block_buffer.len() >= self.block_target_bytes {
            self.flush_block()?;
        }
        Ok(())
    }

    fn flush_block(&mut self) -> Result<()> {
        if self.block_buffer.is_empty() {
            return Ok(());
        }
        let len = u32::try_from(self.block_buffer.len())
            .map_err(|_| Error::InvalidArg("single record exceeds 4GB block limit".into()))?;
        let crc = crate::checksum::crc32_ieee(&self.block_buffer);
        self.handles.push(BlockHandle {
            offset: self.offset,
            len,
            crc,
            first_key: self
                .block_first_key
                .take()
                .expect("non-empty block has a first key"),
        });
        self.w.write_all(&self.block_buffer)?;
        self.offset += len as u64;
        self.block_buffer.clear();
        Ok(())
    }

    /// Flush remaining data, write index + tail, and fsync the file.
    /// After this returns, the file content is durable; it is still invisible
    /// until a manifest referencing it is published.
    pub fn finish(mut self) -> Result<SegmentMetadata> {
        self.flush_block()?;
        let index = format::encode_index(&self.handles, self.count, self.last_key.as_deref());
        let index_crc = crate::checksum::crc32_ieee(&index);
        let index_len = u32::try_from(index.len())
            .map_err(|_| Error::InvalidArg("index exceeds 4GB".into()))?;
        self.w.write_all(&index)?;
        self.w
            .write_all(&format::encode_tail(self.offset, index_len, index_crc))?;
        self.w.flush()?;
        let file = self.w.into_inner().map_err(|e| Error::Io(e.into_error()))?;
        file.sync_all()?;
        let file_len = self.offset + index.len() as u64 + format::TAIL_LEN;
        Ok(SegmentMetadata {
            record_count: self.count,
            file_len,
            bounds: self.first_key.zip(self.last_key),
            vlog_references: self.vlog_references.into_iter().collect(),
        })
    }
}
