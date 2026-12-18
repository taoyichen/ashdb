//! Value-log files (DESIGN.md §10a/§10b): immutable, sealed containers for
//! externalized value bytes. Lifecycle is the segment discipline verbatim —
//! O_EXCL creation in vlog/, invisible until referenced by a run, sealed
//! with a footer before first reference, never renamed, garbage-collected
//! by the referenced-set.
//!
//! ```text
//! [header 16B]  magic "ASHDBVL1" | format_version u32 | block_bytes u32
//! [data]        raw value bytes, in blocks of block_bytes
//! [footer]      per-block crc32 | n_blocks u32 | data_len u64
//!               | footer_crc u32 | magic "ASHDBVLE"
//! ```
//!
//! Range reads verify only the covering blocks — random access inside a
//! value costs O(range), not O(value).

use std::fs::File;
use std::io::{self, Read, Write};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

use crate::error::{Error, Result};

pub const VLOG_HEADER_MAGIC: [u8; 8] = *b"ASHDBVL1";
pub const VLOG_TAIL_MAGIC: [u8; 8] = *b"ASHDBVLE";
pub const VLOG_FORMAT_VERSION: u32 = 1;
pub const VLOG_HEADER_LEN: u64 = 16; // magic(8) + version(4) + block_bytes(4)
/// Fixed tail after the per-block CRC list:
/// n_blocks(4) + data_len(8) + footer_crc(4) + magic(8).
pub const VLOG_TAIL_LEN: u64 = 24;
/// Same bound class as segment indexes: a corrupt tail must not drive a
/// multi-GB allocation. 64MB of CRCs covers 16M blocks = 16TB at 1MB blocks.
const MAX_FOOTER_LEN: u64 = 64 << 20;

/// Streaming writer for one vlog file. Buffers at most one block. Note
/// that appends reach the file only once per block, so staging liveness
/// (DESIGN.md §10d) is signalled by an explicit periodic mtime touch in
/// Database::stage_value, not by the writes themselves.
pub struct VlogWriter {
    file: File,
    pub path: PathBuf,
    block_bytes: usize,
    block_buffer: Vec<u8>,
    block_crcs: Vec<u32>,
    data_len: u64,
}

impl VlogWriter {
    /// `file` must be freshly created (O_EXCL) and empty.
    pub fn create(file: File, path: PathBuf, block_bytes: u32) -> Result<VlogWriter> {
        // Clamp ONCE and write the clamped value to the header, so the header
        // block size and the size used for buffering/CRC always agree — a raw
        // 0 in the header produced a sealed vlog that VlogFile::open then
        // rejected as Corrupt (F12; also defended upstream by Options clamps).
        let block_bytes = block_bytes.max(1);
        let mut writer = VlogWriter {
            file,
            path,
            block_bytes: block_bytes as usize,
            block_buffer: Vec::new(),
            block_crcs: Vec::new(),
            data_len: 0,
        };
        let mut header = Vec::with_capacity(VLOG_HEADER_LEN as usize);
        header.extend_from_slice(&VLOG_HEADER_MAGIC);
        header.extend_from_slice(&VLOG_FORMAT_VERSION.to_le_bytes());
        header.extend_from_slice(&block_bytes.to_le_bytes());
        writer.file.write_all(&header)?;
        Ok(writer)
    }

    /// Offset (within the data region) where the next appended byte lands —
    /// including bytes still sitting in the open block buffer, since span
    /// offsets are assigned at append time, not at block-flush time.
    pub fn data_len(&self) -> u64 {
        self.data_len + self.block_buffer.len() as u64
    }

    pub fn append(&mut self, mut bytes: &[u8]) -> Result<()> {
        while !bytes.is_empty() {
            let room = self.block_bytes - self.block_buffer.len();
            let take = room.min(bytes.len());
            self.block_buffer.extend_from_slice(&bytes[..take]);
            bytes = &bytes[take..];
            if self.block_buffer.len() == self.block_bytes {
                self.flush_block()?;
            }
        }
        Ok(())
    }

    fn flush_block(&mut self) -> Result<()> {
        if self.block_buffer.is_empty() {
            return Ok(());
        }
        // Write FIRST, then record the block: a failed write (ENOSPC/EIO)
        // must not leave a CRC for bytes that never reached the file, which
        // would desync the footer from the data forever.
        self.file.write_all(&self.block_buffer)?;
        self.block_crcs
            .push(crate::checksum::crc32_ieee(&self.block_buffer));
        self.data_len += self.block_buffer.len() as u64;
        self.block_buffer.clear();
        Ok(())
    }

    /// Recover a writer whose last `append` failed part-way through a block
    /// write (ENOSPC/EIO), then seal (DESIGN.md §4 "唯一合法的截断").
    /// A partial write left the file cursor past the last durable block and
    /// `data_len` unchanged (write-first-then-record); truncate back to that
    /// boundary, re-seek there (ftruncate does not move the offset), and seal
    /// — which flushes the intact in-memory block exactly once. On success
    /// EVERY previously acked StagedValue stays valid, including spans that
    /// reach into the block the failed flush left behind: that block is
    /// still intact in memory and seal rewrites it at the truncated
    /// boundary (DESIGN.md §4). StagingLost arises only when recover_seal
    /// itself fails and the caller poisons the vlog.
    /// Any error here leaves the vlog unsealed: the caller poisons it.
    pub fn recover_seal(mut self) -> Result<(PathBuf, u64)> {
        let boundary = VLOG_HEADER_LEN + self.data_len;
        crate::fsops::set_len(
            &self.file,
            boundary,
            "recover_seal: cut an UNSEALED staging vlog back to its flushed boundary (§4)",
        )?;
        std::io::Seek::seek(&mut self.file, io::SeekFrom::Start(boundary))?;
        self.seal()
    }

    /// Write the footer, fsync, and return the sealed file's total length.
    /// After seal the file is immutable forever.
    pub fn seal(mut self) -> Result<(PathBuf, u64)> {
        self.flush_block()?;
        let mut footer = Vec::with_capacity(self.block_crcs.len() * 4 + VLOG_TAIL_LEN as usize);
        for crc in &self.block_crcs {
            footer.extend_from_slice(&crc.to_le_bytes());
        }
        footer.extend_from_slice(&(self.block_crcs.len() as u32).to_le_bytes());
        footer.extend_from_slice(&self.data_len.to_le_bytes());
        let footer_crc = crate::checksum::crc32_ieee(&footer);
        footer.extend_from_slice(&footer_crc.to_le_bytes());
        footer.extend_from_slice(&VLOG_TAIL_MAGIC);
        self.file.write_all(&footer)?;
        self.file.sync_all()?;
        let file_len = VLOG_HEADER_LEN + self.data_len + footer.len() as u64; // post-flush
        Ok((self.path, file_len))
    }
}

/// A sealed, validated vlog opened for reading. Holding it pins the inode
/// (POSIX fd semantics) — Value handles hold Arcs of these. The per-block
/// CRC list is NOT resident: it lives in the on-disk footer and each block's
/// CRC is read on demand, so an open VlogFile is O(1) memory regardless of
/// vlog size (F23 — retaining the list was up to 64MB per pinned vlog, 4x the
/// whole 16MB envelope).
#[derive(Debug)]
pub struct VlogFile {
    file: File,
    pub path: PathBuf,
    pub(crate) block_bytes: u64,
    n_blocks: u64,
    data_len: u64,
}

fn read_at(file: &File, buf: &mut [u8], offset: u64) -> Result<()> {
    file.read_exact_at(buf, offset).map_err(|e| {
        if e.kind() == io::ErrorKind::UnexpectedEof {
            Error::Corrupt("vlog truncated".into())
        } else {
            Error::Io(e)
        }
    })
}

impl VlogFile {
    pub fn open(path: &Path) -> Result<VlogFile> {
        let file = File::open(path)?;
        let file_len = file.metadata()?.len();
        if file_len < VLOG_HEADER_LEN + VLOG_TAIL_LEN {
            return Err(Error::Corrupt("vlog too short".into()));
        }
        let mut header = [0u8; VLOG_HEADER_LEN as usize];
        read_at(&file, &mut header, 0)?;
        if header[0..8] != VLOG_HEADER_MAGIC {
            return Err(Error::Corrupt("bad vlog header magic".into()));
        }
        let version = u32::from_le_bytes(header[8..12].try_into().unwrap());
        if version != VLOG_FORMAT_VERSION {
            return Err(Error::Corrupt(format!(
                "unsupported vlog version {version}"
            )));
        }
        let block_bytes = u32::from_le_bytes(header[12..16].try_into().unwrap()) as u64;
        if block_bytes == 0 {
            return Err(Error::Corrupt("vlog block size zero".into()));
        }

        let mut tail = [0u8; VLOG_TAIL_LEN as usize];
        read_at(&file, &mut tail, file_len - VLOG_TAIL_LEN)?;
        if tail[16..24] != VLOG_TAIL_MAGIC {
            return Err(Error::Corrupt("bad vlog tail magic".into()));
        }
        let n_blocks = u32::from_le_bytes(tail[0..4].try_into().unwrap()) as u64;
        let data_len = u64::from_le_bytes(tail[4..12].try_into().unwrap());
        let footer_crc = u32::from_le_bytes(tail[12..16].try_into().unwrap());

        // Exact tiling: header + data + crc list + tail == file length, and
        // the block count must match the data length.
        let crc_list_len = n_blocks
            .checked_mul(4)
            .ok_or_else(|| Error::Corrupt("vlog block count overflow".into()))?;
        if crc_list_len > MAX_FOOTER_LEN {
            return Err(Error::Corrupt("vlog footer exceeds format limit".into()));
        }
        let expected_len = VLOG_HEADER_LEN
            .checked_add(data_len)
            .and_then(|v| v.checked_add(crc_list_len))
            .and_then(|v| v.checked_add(VLOG_TAIL_LEN));
        if expected_len != Some(file_len) {
            return Err(Error::Corrupt("vlog regions do not tile file".into()));
        }
        if n_blocks != data_len.div_ceil(block_bytes) {
            return Err(Error::Corrupt("vlog block count mismatch".into()));
        }

        // Validate the footer CRC by streaming the crc list in fixed-size
        // reads and folding incrementally — never resident all at once (F23).
        let mut crc = !0u32;
        let mut remaining = crc_list_len;
        let mut offset = VLOG_HEADER_LEN + data_len;
        let mut chunk = vec![0u8; (64 << 10).min(crc_list_len.max(1)) as usize];
        while remaining > 0 {
            let take = (chunk.len() as u64).min(remaining) as usize;
            read_at(&file, &mut chunk[..take], offset)?;
            crc = crate::checksum::crc32_update(crc, &chunk[..take]);
            offset += take as u64;
            remaining -= take as u64;
        }
        crc = crate::checksum::crc32_update(crc, &tail[0..12]);
        if !crc != footer_crc {
            return Err(Error::Corrupt("vlog footer CRC mismatch".into()));
        }

        Ok(VlogFile {
            file,
            path: path.to_path_buf(),
            block_bytes,
            n_blocks,
            data_len,
        })
    }

    pub fn data_len(&self) -> u64 {
        self.data_len
    }

    /// CRC-verified bytes of one data block.
    pub(crate) fn read_block(&self, block_index: u64) -> Result<Vec<u8>> {
        let block_start = block_index * self.block_bytes;
        if block_start >= self.data_len {
            return Err(Error::Corrupt("vlog block index past data end".into()));
        }
        let block_len = self.block_bytes.min(self.data_len - block_start);
        let mut buffer = vec![0u8; block_len as usize];
        read_at(&self.file, &mut buffer, VLOG_HEADER_LEN + block_start)?;
        if crate::checksum::crc32_ieee(&buffer) != self.block_crc(block_index)? {
            return Err(Error::Corrupt(format!(
                "vlog block {block_index} CRC mismatch in {}",
                self.path.display()
            )));
        }
        Ok(buffer)
    }

    /// The expected CRC of a block, read from the on-disk footer (the crc list
    /// is not resident, F23). The list starts right after the data region,
    /// 4 bytes per block, in block order.
    fn block_crc(&self, block_index: u64) -> Result<u32> {
        if block_index >= self.n_blocks {
            return Err(Error::Corrupt("vlog block index past footer".into()));
        }
        let mut crc_bytes = [0u8; 4];
        read_at(
            &self.file,
            &mut crc_bytes,
            VLOG_HEADER_LEN + self.data_len + block_index * 4,
        )?;
        Ok(u32::from_le_bytes(crc_bytes))
    }

    /// Size of this vlog's data region — the upper bound any descriptor span
    /// into it must respect (checked before allocating, P06).
    pub(crate) fn data_region_len(&self) -> u64 {
        self.data_len
    }

    /// Read `buf.len()` bytes of value data starting at data-region offset
    /// `offset`, verifying every covering block's CRC.
    pub fn read_at(&self, buf: &mut [u8], offset: u64) -> Result<()> {
        let end = offset
            .checked_add(buf.len() as u64)
            .ok_or_else(|| Error::Corrupt("vlog read range overflow".into()))?;
        if end > self.data_len {
            return Err(Error::Corrupt("vlog read past data end".into()));
        }
        if buf.is_empty() {
            return Ok(());
        }
        let first_block = offset / self.block_bytes;
        let last_block = (end - 1) / self.block_bytes;
        let mut filled = 0usize;
        let mut block_buffer = Vec::new();
        for block_index in first_block..=last_block {
            let block_start = block_index * self.block_bytes;
            let block_len = self.block_bytes.min(self.data_len - block_start);
            block_buffer.resize(block_len as usize, 0);
            read_at(&self.file, &mut block_buffer, VLOG_HEADER_LEN + block_start)?;
            if crate::checksum::crc32_ieee(&block_buffer) != self.block_crc(block_index)? {
                return Err(Error::Corrupt(format!(
                    "vlog block {block_index} CRC mismatch in {}",
                    self.path.display()
                )));
            }
            let copy_from = offset.max(block_start) - block_start;
            let copy_to = end.min(block_start + block_len) - block_start;
            let slice = &block_buffer[copy_from as usize..copy_to as usize];
            buf[filled..filled + slice.len()].copy_from_slice(slice);
            filled += slice.len();
        }
        debug_assert_eq!(filled, buf.len());
        Ok(())
    }
}

/// Stream a data-region range out of a vlog. Holds the current block so a
/// caller reading in small chunks costs one pread + one CRC per block, not
/// per call (a 256KB reader over 1MB blocks would otherwise re-read and
/// re-verify each block four times).
pub struct VlogRangeReader {
    vlog: std::sync::Arc<VlogFile>,
    position: u64,
    end: u64,
    block: Vec<u8>,
    block_start: u64,
}

impl VlogRangeReader {
    pub fn new(vlog: std::sync::Arc<VlogFile>, offset: u64, len: u64) -> VlogRangeReader {
        VlogRangeReader {
            vlog,
            position: offset,
            end: offset + len,
            block: Vec::new(),
            block_start: u64::MAX,
        }
    }
}

impl Read for VlogRangeReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.position >= self.end || buf.is_empty() {
            return Ok(0);
        }
        let block_index = self.position / self.vlog.block_bytes;
        let block_start = block_index * self.vlog.block_bytes;
        if self.block_start != block_start {
            self.block = self.vlog.read_block(block_index).map_err(|e| match e {
                // Preserve the classification across the io::Read boundary
                // (P05): a block CRC failure is InvalidData (corruption), an
                // underlying io error keeps its own kind — so a streaming
                // reader can tell corruption from a transient IO fault, as
                // to_vec/read_at already can.
                crate::error::Error::Io(io_error) => io_error,
                crate::error::Error::Corrupt(message) => {
                    io::Error::new(io::ErrorKind::InvalidData, message)
                }
                other => io::Error::other(other.to_string()),
            })?;
            self.block_start = block_start;
        }
        let offset_in_block = (self.position - block_start) as usize;
        let available = self.block.len() - offset_in_block;
        let take = available
            .min(buf.len())
            .min((self.end - self.position) as usize);
        buf[..take].copy_from_slice(&self.block[offset_in_block..offset_in_block + take]);
        self.position += take as u64;
        Ok(take)
    }
}

#[cfg(test)]
mod tests {
    // Test code is outside the §6b liveness contract (see the note in
    // src/fsops.rs); the forced call-site scan treats this region as
    // sanctioned, and that classification is itself gated.
    #![allow(clippy::disallowed_methods)]

    use super::*;
    use std::fs::OpenOptions;

    fn temp_path(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("ashdb-vlog-{tag}-{}", std::process::id()))
    }

    #[test]
    fn roundtrip_and_range_reads() {
        let path = temp_path("roundtrip");
        let _ = std::fs::remove_file(&path);
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        let mut writer = VlogWriter::create(file, path.clone(), 8).unwrap();
        let data: Vec<u8> = (0..100u8).collect();
        writer.append(&data[..37]).unwrap();
        writer.append(&data[37..]).unwrap();
        let (_, file_len) = writer.seal().unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().len(), file_len);

        let vlog = VlogFile::open(&path).unwrap();
        assert_eq!(vlog.data_len(), 100);
        // Whole, aligned, unaligned, cross-block, tail reads.
        for (offset, len) in [(0u64, 100usize), (0, 8), (5, 10), (7, 2), (95, 5), (99, 1)] {
            let mut buf = vec![0u8; len];
            vlog.read_at(&mut buf, offset).unwrap();
            assert_eq!(buf, &data[offset as usize..offset as usize + len]);
        }
        assert!(vlog.read_at(&mut [0u8; 2], 99).is_err()); // past end
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn corruption_detected() {
        let path = temp_path("corrupt");
        let _ = std::fs::remove_file(&path);
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        let mut writer = VlogWriter::create(file, path.clone(), 16).unwrap();
        writer.append(&[7u8; 64]).unwrap();
        writer.seal().unwrap();

        // Truncation at every byte must fail open (or read) loudly.
        let bytes = std::fs::read(&path).unwrap();
        for cut in [0, 1, bytes.len() / 2, bytes.len() - 1] {
            std::fs::write(&path, &bytes[..cut]).unwrap();
            assert!(VlogFile::open(&path).is_err(), "cut {cut} accepted");
        }
        // Data bit-flip: opens (footer fine), read reports Corrupt.
        let mut flipped = bytes.clone();
        flipped[VLOG_HEADER_LEN as usize + 3] ^= 1;
        std::fs::write(&path, &flipped).unwrap();
        let vlog = VlogFile::open(&path).unwrap();
        assert!(vlog.read_at(&mut [0u8; 8], 0).is_err());
        let _ = std::fs::remove_file(&path);
    }
}
