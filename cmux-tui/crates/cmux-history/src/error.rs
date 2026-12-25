use std::fmt;

/// A failure of the visit store. Pure functions in this crate do not fail.
#[derive(Debug)]
pub enum HistoryError {
    /// SQLite refused an open, a statement or a step.
    #[cfg(feature = "sqlite")]
    Sqlite(rusqlite::Error),
    /// The store directory or a database file could not be made or read.
    Io(std::io::Error),
    /// A legacy history database exceeds the migration contract.
    InvalidImport(String),
}

impl fmt::Display for HistoryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            #[cfg(feature = "sqlite")]
            Self::Sqlite(error) => write!(f, "history store: sqlite: {error}"),
            Self::Io(error) => write!(f, "history store: io: {error}"),
            Self::InvalidImport(message) => write!(f, "history store: import: {message}"),
        }
    }
}

impl std::error::Error for HistoryError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            #[cfg(feature = "sqlite")]
            Self::Sqlite(error) => Some(error),
            Self::Io(error) => Some(error),
            Self::InvalidImport(_) => None,
        }
    }
}

#[cfg(feature = "sqlite")]
impl From<rusqlite::Error> for HistoryError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Sqlite(error)
    }
}

impl From<std::io::Error> for HistoryError {
    fn from(error: std::io::Error) -> Self {
        Self::Io(error)
    }
}
