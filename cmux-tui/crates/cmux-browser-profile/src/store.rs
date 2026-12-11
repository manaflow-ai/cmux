//! A profile's encrypted SQLite stores: which files they are, the versions in
//! their `meta` table, `PRAGMA quick_check`, and the persistent cookie count.
//!
//! Every read opens the file read-only; nothing here writes a store.

use rusqlite::{Connection, OpenFlags, ffi::ErrorCode};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// The profile files (relative to a profile folder) that hold values encrypted
/// with the Safe Storage key: #78408's CEFStoreBackup list plus `Network/Cookies`,
/// where Chromium keeps a profile's cookies since the network service moved them.
pub const STORE_FILES: [&str; 8] = [
    "Cookies",
    "Network/Cookies",
    "Extension Cookies",
    "Safe Browsing Cookies",
    "Login Data",
    "Login Data For Account",
    "Web Data",
    "Account Web Data",
];

/// A database file and the files SQLite keeps beside it.
pub const SIDECARS: [&str; 3] = ["", "-journal", "-wal"];

/// The cookie databases, newest location first: a profile's cookie store is the first that exists.
pub const COOKIE_DBS: [&str; 2] = ["Network/Cookies", "Cookies"];
/// The saved password databases.
pub const LOGIN_DBS: [&str; 2] = ["Login Data", "Login Data For Account"];

/// Chromium's cookie database version (net/extras/sqlite/sqlite_persistent_cookie_store.cc
/// kCurrentVersionNumber and kCompatibleVersionNumber): 24 since 2024-08-15
/// (crrev.com/c/5792044), unchanged through Chromium 154 and 159.
pub const CHROMIUM_COOKIE_DB_VERSION: i64 = 24;
/// Chromium's login database version (components/password_manager/.../login_database.cc
/// kCurrentVersionNumber; its kCompatibleVersionNumber is 40).
pub const CHROMIUM_LOGIN_DB_VERSION: i64 = 43;

/// The two numbers of a store's `meta` table.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MetaVersion {
    pub version: i64,
    pub last_compatible_version: i64,
}

/// What a store's `meta` table says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MetaRead {
    /// No such file.
    Absent,
    /// The file opened and its meta table read.
    Read(MetaVersion),
    /// The file is there but its meta could not be read (locked, not a database, no table).
    Unreadable,
}

fn open_read_only(path: &Path) -> rusqlite::Result<Connection> {
    Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
}

/// Reads `meta.version` and `meta.last_compatible_version` of the database at `path`.
pub fn read_meta(path: &Path) -> MetaRead {
    if !path.is_file() {
        return MetaRead::Absent;
    }
    let read = || -> rusqlite::Result<MetaVersion> {
        let db = open_read_only(path)?;
        let get = |key: &str| -> rusqlite::Result<i64> {
            let text: String =
                db.query_row("SELECT value FROM meta WHERE key = ?1", [key], |row| {
                    // sql::MetaTable stores the numbers as text in a LONGVARCHAR column; accept either.
                    match row.get_ref(0)? {
                        rusqlite::types::ValueRef::Integer(i) => Ok(i.to_string()),
                        rusqlite::types::ValueRef::Text(t) => {
                            Ok(String::from_utf8_lossy(t).into_owned())
                        }
                        _ => Ok(String::new()),
                    }
                })?;
            text.trim().parse().map_err(|_| rusqlite::Error::InvalidQuery)
        };
        Ok(MetaVersion {
            version: get("version")?,
            last_compatible_version: get("last_compatible_version")?,
        })
    };
    read().map(MetaRead::Read).unwrap_or(MetaRead::Unreadable)
}

/// The result of `PRAGMA quick_check` on one store.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Integrity {
    Ok,
    /// SQLite says the file is damaged (quick_check rows, or SQLITE_CORRUPT / SQLITE_NOTADB).
    Corrupt(String),
    /// It could not be checked (busy, permissions): never treated as corrupt.
    Unknown(String),
}

/// `PRAGMA quick_check` on the database at `path`, read-only.
pub fn quick_check(path: &Path) -> Integrity {
    fn classify(e: &rusqlite::Error) -> Integrity {
        match e.sqlite_error_code() {
            Some(ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase) => {
                Integrity::Corrupt(e.to_string())
            }
            _ => Integrity::Unknown(e.to_string()),
        }
    }
    let db = match open_read_only(path) {
        Ok(db) => db,
        Err(e) => return classify(&e),
    };
    let rows: rusqlite::Result<Vec<String>> = db
        .prepare("PRAGMA quick_check")
        .and_then(|mut st| st.query_map([], |row| row.get::<_, String>(0))?.collect());
    match rows {
        Ok(rows) if rows.len() == 1 && rows.first().is_some_and(|r| r == "ok") => Integrity::Ok,
        Ok(rows) => Integrity::Corrupt(rows.join("; ")),
        Err(e) => classify(&e),
    }
}

/// The persistent cookies in the cookie database at `path` (`is_persistent = 1`), or None if it cannot be read.
pub fn count_persistent_cookies(path: &Path) -> Option<u64> {
    let db = open_read_only(path).ok()?;
    db.query_row("SELECT COUNT(*) FROM cookies WHERE is_persistent = 1", [], |row| {
        row.get::<_, i64>(0)
    })
    .ok()
    .and_then(|n| u64::try_from(n).ok())
}

/// The profile folders of a root: its directories (Chromium names them `Default`, `Profile 1`, or cmux's
/// `Profile-<uuid>`), sorted. Files (`Local State`) and a missing root give none.
pub fn profile_dirs(root: &Path) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(root) else { return Vec::new() };
    let mut names: Vec<String> = entries
        .filter_map(Result::ok)
        .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
        .filter_map(|e| e.file_name().into_string().ok())
        .collect();
    names.sort();
    names
}

/// Every store file present in `profile` (relative paths, sidecars included).
pub fn present_store_files(profile: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for file in STORE_FILES {
        for side in SIDECARS {
            let rel = PathBuf::from(format!("{file}{side}"));
            if profile.join(&rel).is_file() {
                out.push(rel);
            }
        }
    }
    out
}

/// The first cookie database of `profile` that exists.
pub fn cookie_db(profile: &Path) -> Option<PathBuf> {
    COOKIE_DBS.iter().map(|rel| profile.join(rel)).find(|p| p.is_file())
}

/// The highest `meta` of `candidates` in `profile` (by last_compatible_version, then version).
pub fn newest_meta(profile: &Path, candidates: &[&str]) -> Option<MetaVersion> {
    candidates
        .iter()
        .filter_map(|rel| match read_meta(&profile.join(rel)) {
            MetaRead::Read(m) => Some(m),
            _ => None,
        })
        .max_by_key(|m| (m.last_compatible_version, m.version))
}
