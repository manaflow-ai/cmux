//! The open recipe both history databases share, the one the workspace
//! registry uses (`cmux-tui-core/src/workspace_registry/wal_durability.rs`):
//!
//! - `journal_mode=WAL`, checked: a switch that did not take fails the open
//!   instead of leaving rollback mode, where readers block the writer.
//! - `synchronous=NORMAL`: a commit skips its fsync and survives a daemon
//!   crash; only power loss or a kernel panic can roll back a suffix, which
//!   for browsing history and its search index is the right trade (each
//!   FULL commit paid an fsync on the history writer thread).
//! - `journal_size_limit` 64 MiB: SQLite rewinds the WAL after a checkpoint
//!   but never shrinks the file, so a reader that stays open (the search
//!   reader connection) could grow it without bound, as the registry's once
//!   grew to 15.7 GB. The limit cuts it back once a checkpoint completes.

use rusqlite::Connection;

use crate::HistoryError;

/// The WAL file size SQLite cuts back to after a checkpoint, as the registry's.
pub(crate) const WAL_SIZE_LIMIT_BYTES: i64 = 64 * 1024 * 1024;

pub(crate) fn apply(connection: &Connection) -> Result<(), HistoryError> {
    let mode = connection
        .pragma_update_and_check(None, "journal_mode", "WAL", |row| row.get::<_, String>(0))?;
    let in_memory = connection.path().is_none_or(str::is_empty);
    if !mode.eq_ignore_ascii_case("wal") && !(in_memory && mode.eq_ignore_ascii_case("memory")) {
        return Err(HistoryError::Io(std::io::Error::other(format!(
            "journal_mode stayed {mode}, not wal"
        ))));
    }
    connection.pragma_update(None, "synchronous", "NORMAL")?;
    connection.pragma_update(None, "journal_size_limit", WAL_SIZE_LIMIT_BYTES)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A fresh directory of this test's own under the temp dir.
    fn scratch(name: &str) -> std::path::PathBuf {
        let dir =
            std::env::temp_dir().join(format!("cmux-history-wal-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn pragmas(connection: &Connection) -> (String, i64, i64) {
        let mode = connection.query_row("PRAGMA journal_mode", [], |row| row.get(0)).unwrap();
        let sync = connection.query_row("PRAGMA synchronous", [], |row| row.get(0)).unwrap();
        let limit =
            connection.query_row("PRAGMA journal_size_limit", [], |row| row.get(0)).unwrap();
        (mode, sync, limit)
    }

    #[test]
    fn file_store_reads_back_the_registry_recipe() {
        let dir = scratch("file");
        let connection = Connection::open(dir.join("h.sqlite")).unwrap();
        apply(&connection).unwrap();
        // synchronous: 1 is NORMAL.
        assert_eq!(pragmas(&connection), ("wal".to_string(), 1, WAL_SIZE_LIMIT_BYTES));
        drop(connection);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn in_memory_store_opens() {
        let connection = Connection::open_in_memory().unwrap();
        apply(&connection).unwrap();
        assert_eq!(pragmas(&connection).0, "memory");
    }

    #[test]
    fn visit_log_and_search_index_open_with_it() {
        let dir = scratch("stores");
        let visits = dir.join("visits.sqlite");
        let index = dir.join("index.sqlite");
        drop(crate::visits::VisitStore::open(&visits).unwrap());
        drop(crate::search_index::SearchIndex::open(&index).unwrap());
        for path in [visits, index] {
            let connection = Connection::open(&path).unwrap();
            // journal_mode persists in the file; the other two are per
            // connection, so read the mode only.
            assert_eq!(pragmas(&connection).0, "wal", "{}", path.display());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}
