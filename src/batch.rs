//! A write batch: the atomic unit of commit. Puts and deletes on arbitrary
//! byte keys; last operation per key within a batch wins (BTreeMap semantics).

use std::collections::BTreeMap;

use crate::database::StagedValue;
use crate::format::{self, RawRecord};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    Put {
        value: Vec<u8>,
        ts: u64,
    },
    /// A value staged into vlog files via Database::stage_value; the batch
    /// carries only the descriptor.
    PutStaged {
        staged: StagedValue,
        ts: u64,
    },
    Delete,
}

#[derive(Debug, Clone, Default)]
pub struct WriteBatch {
    pub(crate) ops: BTreeMap<Vec<u8>, Op>,
}

impl WriteBatch {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn put(&mut self, key: impl Into<Vec<u8>>, value: impl Into<Vec<u8>>, ts: u64) {
        self.ops.insert(
            key.into(),
            Op::Put {
                value: value.into(),
                ts,
            },
        );
    }

    /// Insert a value staged with Database::stage_value — the streaming
    /// form for values that must not pass through memory.
    pub fn put_staged(&mut self, key: impl Into<Vec<u8>>, staged: StagedValue, ts: u64) {
        self.ops.insert(key.into(), Op::PutStaged { staged, ts });
    }

    pub fn delete(&mut self, key: impl Into<Vec<u8>>) {
        self.ops.insert(key.into(), Op::Delete);
    }

    pub fn len(&self) -> usize {
        self.ops.len()
    }

    pub fn is_empty(&self) -> bool {
        self.ops.is_empty()
    }

    /// Sorted operations by reference — the zero-copy path for L0 writes,
    /// where record values can be large (the k-way merge path needs owned
    /// records and uses iter_raw instead).
    pub(crate) fn iter_operations(&self) -> impl Iterator<Item = (&[u8], &Op)> {
        self.ops.iter().map(|(key, op)| (key.as_slice(), op))
    }

    /// The batch as a sorted raw-record stream (deletes become tombstones),
    /// suitable as the newest input of a k-way merge.
    pub(crate) fn iter_raw(&self) -> impl Iterator<Item = crate::Result<RawRecord>> + '_ {
        self.ops.iter().map(|(k, op)| {
            Ok(match op {
                Op::Put { value, ts } => RawRecord {
                    key: k.clone(),
                    value: value.clone(),
                    ts: *ts,
                    tombstone: false,
                    external: false,
                },
                Op::PutStaged { staged, ts } => RawRecord {
                    key: k.clone(),
                    value: format::encode_descriptor(&staged.descriptor),
                    ts: *ts,
                    tombstone: false,
                    external: true,
                },
                Op::Delete => RawRecord {
                    key: k.clone(),
                    value: Vec::new(),
                    ts: 0,
                    tombstone: true,
                    external: false,
                },
            })
        })
    }
}
