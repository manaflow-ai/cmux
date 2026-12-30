//! Read-only access to a harness's SQLite store, without writing, creating
//! or locking anything in the harness's folder:
//!
//! - A live WAL store (`-wal` and `-shm` beside it) opens read-only; WAL
//!   readers never block the writer.
//! - A `-wal` without its `-shm` is refused: opening it would make SQLite
//!   create the `-shm` file.
//! - Otherwise the file opens `immutable=1`: no locks, no journal or shared
//!   memory files. A rollback-journal writer that commits during the read
//!   can make the query fail; the caller keeps its last scan.
//!
//! Every handle is `query_only`, runs fixed queries (no ATTACH), and stops
//! any query after a deadline.

use std::collections::HashSet;
use std::path::Path;
use std::time::{Duration, Instant};

use rusqlite::{Connection, OpenFlags};

const DEADLINE: Duration = Duration::from_secs(2);

pub(crate) fn open_read_only(path: &Path) -> rusqlite::Result<Connection> {
    let sidecar = |suffix: &str| {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        std::path::PathBuf::from(name).exists()
    };
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = match (sidecar("-wal"), sidecar("-shm")) {
        (true, true) => Connection::open_with_flags(path, flags)?,
        (true, false) => {
            return Err(rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CANTOPEN),
                Some("a WAL without its shared-memory file; opening would create it".to_owned()),
            ));
        }
        (false, _) => {
            Connection::open_with_flags(immutable_uri(path), flags | OpenFlags::SQLITE_OPEN_URI)?
        }
    };
    conn.busy_timeout(DEADLINE)?;
    conn.pragma_update(None, "query_only", true)?;
    let now = Instant::now();
    let deadline = now.checked_add(DEADLINE).unwrap_or(now);
    conn.progress_handler(10_000, Some(move || Instant::now() > deadline))?;
    Ok(conn)
}

/// `file:<percent-encoded path>?immutable=1` (`file:///C:/x` on Windows).
fn immutable_uri(path: &Path) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let raw = path.to_string_lossy();
    let bytes = raw.as_bytes();
    let needs_triple_slash = !matches!(bytes.first(), Some(b'/' | b'\\'));
    // "file:" (5) + optional "///" (3) + path bytes + "?immutable=1" (12) + slack for escapes.
    let mut uri = String::with_capacity(bytes.len().saturating_add(24));
    uri.push_str("file:");
    if needs_triple_slash {
        // A Windows drive path: `file:///C:/...`.
        uri.push_str("///");
    }
    for &raw_byte in bytes {
        let byte = if raw_byte == b'\\' { b'/' } else { raw_byte };
        if byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'.' | b'-' | b'_' | b'~' | b':') {
            uri.push(char::from(byte));
        } else {
            let hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            let lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
            uri.push('%');
            uri.push(char::from(hi));
            uri.push(char::from(lo));
        }
    }
    uri.push_str("?immutable=1");
    uri
}

pub(crate) fn columns(conn: &Connection, table: &str) -> rusqlite::Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT name FROM pragma_table_info(?1)")?;
    let names = stmt.query_map([table], |row| row.get::<_, String>(0))?;
    names.collect()
}

/// Outcome of checking whether a read-only SQLite store contains any row matching a fixed query.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SqlitePresence {
    /// At least one matching row exists.
    Present,
    /// The database opened cleanly and contained no matching row (or did not declare the table).
    Empty,
    /// The file could not be opened or read cleanly (missing, corrupt, locked, or uncheckpointed
    /// WAL).
    Unreadable,
}

/// Checks whether any fixed `SELECT 1 FROM ... LIMIT 1` query in `queries` returns a row in the
/// read-only SQLite database at `path`. Never writes, creates, or locks the harness's directory,
/// and never returns any column value.
pub fn sqlite_has_any_row(path: &Path, queries: &[&str]) -> SqlitePresence {
    if !path.is_file() {
        return SqlitePresence::Unreadable;
    }
    let Ok(conn) = open_read_only(path) else {
        return SqlitePresence::Unreadable;
    };
    // Confirm the file is a valid SQLite database before treating missing tables as empty.
    match conn.query_row("SELECT 1 FROM sqlite_master LIMIT 1", [], |_| Ok(())) {
        Ok(()) => {}
        Err(rusqlite::Error::QueryReturnedNoRows) => return SqlitePresence::Empty,
        Err(_) => return SqlitePresence::Unreadable,
    }
    for sql in queries {
        match conn.query_row(sql, [], |_| Ok(())) {
            Ok(()) => return SqlitePresence::Present,
            Err(rusqlite::Error::QueryReturnedNoRows) => continue,
            Err(rusqlite::Error::SqliteFailure(_, Some(msg))) if msg.contains("no such table") => {
                continue;
            }
            Err(_) => return SqlitePresence::Unreadable,
        }
    }
    SqlitePresence::Empty
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn immutable_uri_percent_encodes_and_normalizes_separators() {
        assert_eq!(
            immutable_uri(Path::new("/Users/alice/Application Support/db#1?v=2%.sqlite")),
            "file:/Users/alice/Application%20Support/db%231%3Fv%3D2%25.sqlite?immutable=1"
        );
        assert_eq!(
            immutable_uri(Path::new(r"C:\Users\bob\my db\state.sqlite")),
            "file:///C:/Users/bob/my%20db/state.sqlite?immutable=1"
        );
        assert_eq!(
            immutable_uri(Path::new("/tmp/café/db.sqlite")),
            "file:/tmp/caf%C3%A9/db.sqlite?immutable=1"
        );
    }

    #[test]
    fn sqlite_has_any_row_distinguishes_present_empty_and_unreadable() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("missing.db");
        assert_eq!(
            sqlite_has_any_row(&missing, &["SELECT 1 FROM kv LIMIT 1"]),
            SqlitePresence::Unreadable
        );

        let corrupt = dir.path().join("corrupt.db");
        std::fs::write(&corrupt, b"not sqlite").unwrap();
        assert_eq!(
            sqlite_has_any_row(&corrupt, &["SELECT 1 FROM kv LIMIT 1"]),
            SqlitePresence::Unreadable
        );

        let db = dir.path().join("store.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT);").unwrap();
        assert_eq!(
            sqlite_has_any_row(&db, &["SELECT 1 FROM other LIMIT 1", "SELECT 1 FROM kv LIMIT 1"]),
            SqlitePresence::Empty
        );

        conn.execute("INSERT INTO kv (k, v) VALUES ('tok', 'abc')", []).unwrap();
        drop(conn);
        assert_eq!(
            sqlite_has_any_row(&db, &["SELECT 1 FROM other LIMIT 1", "SELECT 1 FROM kv LIMIT 1"]),
            SqlitePresence::Present
        );

        // A WAL without its SHM refuses rather than creating files in the harness directory.
        let wal = dir.path().join("store.db-wal");
        std::fs::write(&wal, b"").unwrap();
        assert_eq!(
            sqlite_has_any_row(&db, &["SELECT 1 FROM kv LIMIT 1"]),
            SqlitePresence::Unreadable
        );
        assert!(!dir.path().join("store.db-shm").exists());
    }
}
