use std::fmt;

#[derive(Debug)]
pub enum Error {
    Io(std::io::Error),
    /// On-disk data failed validation (bad magic, CRC mismatch, truncation, ...).
    Corrupt(String),
    /// Another writer published the target version first (link hit EEXIST),
    /// or `commit_at` found a base version different from the expected one.
    Conflict {
        attempted: u64,
    },
    /// A staged value's vlog was garbage-collected before its commit (held
    /// past the gc grace) — the vlog is NotFound, or its footer no longer
    /// validates. Terminal — retrying would spin on a dead descriptor; the
    /// application must re-stage (DESIGN.md §10d). Narrowed (round-2/B3): an
    /// environmental open failure (EMFILE/EIO) is NOT this — it surfaces as
    /// Io so the caller can retry once the environment recovers.
    StagedValueExpired,
    /// A staging vlog was lost to an IO failure during append or seal — its
    /// bytes never became durable. Terminal, and carries the REAL cause: this
    /// must never masquerade as StagedValueExpired ("gc reaped it"), which
    /// would tell the application the wrong story about a disk/ENOSPC failure
    /// (DESIGN.md §10d, T2; audit finding F19).
    StagingLost(String),
    /// A StagedValue produced by one Database handle was committed through a
    /// different handle. Staging vlogs are handle-owned and sealed via the
    /// producing handle's state, so this is terminal — commit through the
    /// handle that staged it (DESIGN.md §10d, T2; audit finding F26).
    StagedValueForeignHandle,
    InvalidArg(String),
}

pub type Result<T> = std::result::Result<T, Error>;

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Io(e) => write!(f, "io error: {e}"),
            Error::Corrupt(m) => write!(f, "corrupt data: {m}"),
            Error::Conflict { attempted } => {
                write!(f, "commit conflict publishing version {attempted}")
            }
            Error::StagedValueExpired => {
                write!(
                    f,
                    "staged value expired: its vlog was garbage-collected before commit"
                )
            }
            Error::StagingLost(cause) => {
                write!(f, "staging vlog lost to an IO failure: {cause}")
            }
            Error::StagedValueForeignHandle => {
                write!(
                    f,
                    "staged value committed through a different handle than staged it"
                )
            }
            Error::InvalidArg(m) => write!(f, "invalid argument: {m}"),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Error::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}
