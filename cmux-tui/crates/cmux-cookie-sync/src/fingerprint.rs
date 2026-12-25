//! A Chromium `Cookies` database's fingerprint: one stable 64-bit hash per
//! `host_key`, over that host's cookies (never their access times).
//!
//! The database is read through a private copy (the file, and its
//! `-journal` or `-wal` when present) in a fresh temporary directory: the
//! browser holds the file open and commits to it while it runs, and the
//! source is never opened, locked or written. The copy opens read-write so
//! SQLite can roll back a hot journal or replay the WAL, the way the app's
//! importer (`SQLiteSnapshot`) reads it.
//!
//! Columns differ between Chrome versions; the same fallbacks as the app's
//! `ChromiumCookieReader`: `is_secure` or `secure`, `is_httponly` or
//! `httponly`, `samesite` (else -1), `has_expires` (else 1),
//! `top_frame_site_key` (else none). Partitioned cookies (a non-empty
//! `top_frame_site_key`) are skipped, as the importer skips them.
//!
//! A host's hash covers each of its cookies' name, path, value,
//! encrypted_value, expires_utc, has_expires, secure, httponly and samesite.
//! `creation_utc`, `last_access_utc` and `last_update_utc` are left out:
//! Chrome rewrites the access time on almost every request, and a commit
//! that only moved it must report nothing. Each cookie hashes alone; a
//! host's hash is over its cookies' hashes sorted, so row order never
//! matters.

use std::collections::BTreeMap;
use std::io;
use std::path::Path;

/// `host_key` (as stored, a leading dot included) to its hash.
pub type Fingerprint = BTreeMap<String, u64>;

/// One read of a database.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Scan {
    pub fingerprint: Fingerprint,
    /// Cookies hashed (partitioned ones not counted).
    pub rows: u64,
    /// Partitioned cookies skipped.
    pub partitioned: u64,
}

/// Why a database gave no fingerprint.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScanError {
    /// The database file is not there (the profile is gone).
    Missing,
    /// It could not be copied or read as a Chromium cookie store. A short
    /// reason, never a path or a value.
    Unreadable(String),
}

#[cfg(feature = "full")]
mod sqlite_reader {
    use super::{Fingerprint, Scan, ScanError};
    use crate::hash::Fnv;
    use crate::watch::sidecar;
    use rusqlite::types::ValueRef;
    use rusqlite::{Connection, OpenFlags};
    use std::collections::HashMap;
    use std::io;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    /// Bitmask of Chromium `cookies` table columns read by this crate.
    /// Avoids allocating a `HashSet<String>` of ~20 column names on every scan.
    #[derive(Clone, Copy, Default)]
    pub(crate) struct CookieColumns(u16);

    impl CookieColumns {
        pub(crate) const HOST_KEY: u16 = 1 << 0;
        pub(crate) const ENCRYPTED_VALUE: u16 = 1 << 1;
        pub(crate) const IS_SECURE: u16 = 1 << 2;
        pub(crate) const SECURE: u16 = 1 << 3;
        pub(crate) const IS_HTTPONLY: u16 = 1 << 4;
        pub(crate) const HTTPONLY: u16 = 1 << 5;
        pub(crate) const SAMESITE: u16 = 1 << 6;
        pub(crate) const HAS_EXPIRES: u16 = 1 << 7;
        pub(crate) const TOP_FRAME_SITE_KEY: u16 = 1 << 8;
        pub(crate) const NAME: u16 = 1 << 9;
        pub(crate) const PATH: u16 = 1 << 10;
        pub(crate) const CREATION_UTC: u16 = 1 << 11;

        #[inline]
        pub(crate) fn has(self, mask: u16) -> bool {
            self.0 & mask == mask
        }

        fn mark(&mut self, name: &[u8]) {
            let bit = match name {
                b"host_key" => Self::HOST_KEY,
                b"encrypted_value" => Self::ENCRYPTED_VALUE,
                b"is_secure" => Self::IS_SECURE,
                b"secure" => Self::SECURE,
                b"is_httponly" => Self::IS_HTTPONLY,
                b"httponly" => Self::HTTPONLY,
                b"samesite" => Self::SAMESITE,
                b"has_expires" => Self::HAS_EXPIRES,
                b"top_frame_site_key" => Self::TOP_FRAME_SITE_KEY,
                b"name" => Self::NAME,
                b"path" => Self::PATH,
                b"creation_utc" => Self::CREATION_UTC,
                _ => 0,
            };
            self.0 |= bit;
        }
    }

    /// The fingerprint of the Chromium `Cookies` database at `database`.
    pub fn fingerprint(database: &Path) -> Result<Scan, ScanError> {
        Snapshot::copy(database)?.read(read)
    }

    /// The fingerprint of an open Chromium cookie store.
    pub fn read(conn: &Connection) -> Result<Scan, ScanError> {
        let cols = columns(conn)?;
        if !cols.has(CookieColumns::HOST_KEY | CookieColumns::ENCRYPTED_VALUE) {
            return Err(ScanError::Unreadable("not a Chromium cookies table".to_owned()));
        }
        let secure = if cols.has(CookieColumns::IS_SECURE) {
            "is_secure"
        } else if cols.has(CookieColumns::SECURE) {
            "secure"
        } else {
            "0"
        };
        let http_only = if cols.has(CookieColumns::IS_HTTPONLY) {
            "is_httponly"
        } else if cols.has(CookieColumns::HTTPONLY) {
            "httponly"
        } else {
            "0"
        };
        let same_site = if cols.has(CookieColumns::SAMESITE) { "samesite" } else { "-1" };
        let has_expires = if cols.has(CookieColumns::HAS_EXPIRES) { "has_expires" } else { "1" };
        let partition =
            if cols.has(CookieColumns::TOP_FRAME_SITE_KEY) { "top_frame_site_key" } else { "''" };
        let sql = format!(
            "SELECT host_key, {partition}, name, path, value, encrypted_value, expires_utc, \
         {has_expires}, {secure}, {http_only}, {same_site} FROM cookies"
        );
        let mut statement = conn.prepare(&sql).map_err(|e| sqlite("query", &e))?;
        let mut rows = statement.query([]).map_err(|e| sqlite("query", &e))?;
        // Group in a `HashMap` and probe with borrowed `&str` so existing hosts
        // incur zero `String` allocations per cookie row.
        let mut hosts: HashMap<String, Vec<u64>> = HashMap::new();
        let mut scan = Scan { fingerprint: Fingerprint::new(), rows: 0, partitioned: 0 };
        while let Some(row) = rows.next().map_err(|e| sqlite("query", &e))? {
            let partitioned = match row.get_ref(1).map_err(|e| sqlite("row", &e))? {
                ValueRef::Text(text) | ValueRef::Blob(text) => !text.is_empty(),
                _ => false,
            };
            if partitioned {
                scan.partitioned = scan.partitioned.saturating_add(1);
                continue;
            }
            let mut cookie = Fnv::new();
            for column in 2..=10 {
                hash_value(&mut cookie, row.get_ref(column).map_err(|e| sqlite("row", &e))?);
            }
            let digest = cookie.finish();
            match row.get_ref(0).map_err(|e| sqlite("row", &e))? {
                ValueRef::Text(text) => match std::str::from_utf8(text) {
                    Ok(host) => push_host(&mut hosts, host, digest),
                    Err(_) => {
                        let lossy = String::from_utf8_lossy(text);
                        push_host(&mut hosts, lossy.as_ref(), digest);
                    }
                },
                _ => push_host(&mut hosts, "", digest),
            }
            scan.rows = scan.rows.saturating_add(1);
        }
        for (host, mut cookies) in hosts {
            if cookies.len() > 1 {
                cookies.sort_unstable();
            }
            let mut hash = Fnv::new();
            hash.u64(u64::try_from(cookies.len()).unwrap_or(u64::MAX));
            for cookie in cookies {
                hash.u64(cookie);
            }
            scan.fingerprint.insert(host, hash.finish());
        }
        Ok(scan)
    }

    #[inline]
    fn push_host(hosts: &mut HashMap<String, Vec<u64>>, host: &str, digest: u64) {
        if let Some(bucket) = hosts.get_mut(host) {
            bucket.push(digest);
        } else {
            hosts.insert(host.to_owned(), vec![digest]);
        }
    }

    /// One column's value with its type, so `NULL`, `0` and `''` differ.
    #[inline]
    fn hash_value(hash: &mut Fnv, value: ValueRef<'_>) {
        match value {
            ValueRef::Null => hash.byte(0),
            ValueRef::Integer(int) => {
                hash.byte(1);
                hash.bytes(&int.to_le_bytes());
            }
            ValueRef::Real(real) => {
                hash.byte(2);
                hash.bytes(&real.to_bits().to_le_bytes());
            }
            ValueRef::Text(text) => {
                hash.byte(3);
                hash.field(text);
            }
            ValueRef::Blob(blob) => {
                hash.byte(4);
                hash.field(blob);
            }
        }
    }

    pub(crate) fn columns(conn: &Connection) -> Result<CookieColumns, ScanError> {
        let mut statement =
            conn.prepare("PRAGMA table_info(cookies)").map_err(|e| sqlite("schema", &e))?;
        let mut rows = statement.query([]).map_err(|e| sqlite("schema", &e))?;
        let mut cols = CookieColumns::default();
        while let Some(row) = rows.next().map_err(|e| sqlite("schema", &e))? {
            if let ValueRef::Text(name) = row.get_ref(1).map_err(|e| sqlite("schema", &e))? {
                cols.mark(name);
            }
        }
        Ok(cols)
    }

    /// A short reason from SQLite's error code (its messages can carry a path).
    pub(crate) fn sqlite(step: &str, error: &rusqlite::Error) -> ScanError {
        let code = error
            .sqlite_error_code()
            .map_or_else(|| "error".to_owned(), |code| format!("{code:?}"));
        ScanError::Unreadable(format!("{step}: {code}"))
    }

    static SNAPSHOTS: AtomicU64 = AtomicU64::new(0);

    /// A private copy of a database and its journal, removed on drop.
    pub(crate) struct Snapshot {
        directory: PathBuf,
    }

    impl Snapshot {
        const NAME: &'static str = "Cookies";

        pub(crate) fn copy(database: &Path) -> Result<Self, ScanError> {
            match std::fs::metadata(database) {
                Ok(meta) if meta.is_file() => {}
                Ok(_) => return Err(ScanError::Unreadable("not a file".to_owned())),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    return Err(ScanError::Missing);
                }
                Err(error) => return Err(io_reason("stat", &error)),
            }
            let directory = fresh_private_dir().map_err(|e| io_reason("temp", &e))?;
            let snapshot = Self { directory };
            let copy = snapshot.database();
            match std::fs::copy(database, &copy) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    return Err(ScanError::Missing);
                }
                Err(error) => return Err(io_reason("copy", &error)),
            }
            for suffix in ["-journal", "-wal"] {
                let side = sidecar(database, suffix);
                match std::fs::copy(&side, sidecar(&copy, suffix)) {
                    Ok(_) => {}
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => return Err(io_reason("copy", &error)),
                }
            }
            Ok(snapshot)
        }

        fn database(&self) -> PathBuf {
            self.directory.join(Self::NAME)
        }

        /// Opens the copy (read-write, so SQLite rolls back a hot journal or replays the WAL) and reads it.
        pub(crate) fn read<T>(
            &self,
            read: impl FnOnce(&Connection) -> Result<T, ScanError>,
        ) -> Result<T, ScanError> {
            let flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX;
            let conn = Connection::open_with_flags(self.database(), flags)
                .map_err(|e| sqlite("open", &e))?;
            // The snapshot is a private disposable copy deleted on Drop:
            // skip fsyncs on hot-journal rollback / WAL replay and avoid
            // per-statement POSIX lock churn.
            let _ =
                conn.execute_batch("PRAGMA synchronous = OFF; PRAGMA locking_mode = EXCLUSIVE;");
            read(&conn)
        }
    }

    impl Drop for Snapshot {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.directory);
        }
    }

    /// A new directory of our own under the temporary directory: created, not
    /// found (a path someone else made first, maybe holding a symlink, is never
    /// used), mode 0700.
    pub(super) fn fresh_private_dir() -> io::Result<PathBuf> {
        let base = std::env::temp_dir();
        let mut last = io::Error::from(io::ErrorKind::AlreadyExists);
        for _ in 0..16 {
            let serial = SNAPSHOTS.fetch_add(1, Ordering::Relaxed);
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |since| since.subsec_nanos());
            let directory =
                base.join(format!("cmux-cookie-sync-{}-{serial}-{nanos:08x}", std::process::id()));
            match create_new_private_dir(&directory) {
                Ok(()) => return Ok(directory),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => last = error,
                Err(error) => return Err(error),
            }
        }
        Err(last)
    }

    #[cfg(unix)]
    pub(super) fn create_new_private_dir(path: &Path) -> io::Result<()> {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new().mode(0o700).create(path)
    }

    #[cfg(not(unix))]
    pub(super) fn create_new_private_dir(path: &Path) -> io::Result<()> {
        std::fs::create_dir(path)
    }

    fn io_reason(step: &str, error: &io::Error) -> ScanError {
        ScanError::Unreadable(format!("{step}: {}", error.kind()))
    }
}

#[cfg(feature = "full")]
pub(crate) use sqlite_reader::{CookieColumns, Snapshot, columns, sqlite};
#[cfg(all(test, feature = "full"))]
use sqlite_reader::{create_new_private_dir, fresh_private_dir};
#[cfg(feature = "full")]
pub use sqlite_reader::{fingerprint, read};

#[cfg(unix)]
pub(crate) fn create_private_dir(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}

#[cfg(not(unix))]
pub(crate) fn create_private_dir(path: &Path) -> io::Result<()> {
    std::fs::create_dir_all(path)
}

#[cfg(all(test, feature = "full"))]
#[path = "fingerprint_tests.rs"]
mod tests;
