//! Which cookies the cmux profile holds newer than the source browser's copy.
//!
//! A sync re-imports a changed site whole: every cookie of that site Chrome
//! has. When the person signed in again in cmux after Chrome's copy (a newer
//! session cookie in cmux), Chrome's older value must not replace it. The
//! newer value wins, and a cmux-side change is never overwritten by an older
//! source value.
//!
//! "Newer" is `creation_utc`: Chromium keeps a cookie's creation time only
//! when a write leaves its value as it was, so a changed value is a new
//! creation time on both sides, and an imported cookie keeps the source's
//! creation time (`cmux_shim_import_cookies` sets it). A cookie the cmux
//! profile holds with a later creation time than the source's was set in cmux
//! after the source's value; an equal one is the import itself.
//!
//! The cmux profile's `Cookies` database is read through a private copy, as a
//! source's is (its Chromium holds it open). Only `host_key`, `name`, `path`,
//! `top_frame_site_key` and `creation_utc` are read; never a value.

use crate::fingerprint::{ScanError, Snapshot};
use rusqlite::types::ValueRef;
use std::collections::HashMap;
use std::path::Path;

/// One source cookie about to be written into the cmux profile.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub struct Candidate {
    /// The source's `host_key` (a leading dot for a domain cookie).
    pub host: String,
    pub name: String,
    pub path: String,
    /// The source's `creation_utc`: Chromium microseconds since 1601.
    pub created: i64,
}

/// For each candidate, whether the cmux profile at `target` holds the same
/// cookie (host, name, path; unpartitioned) created later, so the candidate
/// must not be written. A target database that is not there holds nothing.
pub fn held_newer(target: &Path, candidates: &[Candidate]) -> Result<Vec<bool>, ScanError> {
    if candidates.is_empty() {
        return Ok(Vec::new());
    }
    let snapshot = match Snapshot::copy(target) {
        Ok(snapshot) => snapshot,
        Err(ScanError::Missing) => return Ok(vec![false; candidates.len()]),
        Err(error) => return Err(error),
    };
    let held = snapshot.read(read_creations)?;
    Ok(candidates
        .iter()
        .map(|candidate| {
            held.get(&(candidate.host.as_str(), candidate.name.as_str(), candidate.path.as_str()))
                .is_some_and(|&created| created > candidate.created)
        })
        .collect())
}

type Key = (String, String, String);

/// The cmux profile's unpartitioned cookies' creation times.
fn read_creations(conn: &rusqlite::Connection) -> Result<Creations, ScanError> {
    let columns = crate::fingerprint::columns(conn)?;
    for needed in ["host_key", "name", "path", "creation_utc"] {
        if !columns.contains(needed) {
            return Err(ScanError::Unreadable("not a Chromium cookies table".to_owned()));
        }
    }
    let partition =
        if columns.contains("top_frame_site_key") { "top_frame_site_key" } else { "''" };
    let sql = format!("SELECT host_key, name, path, creation_utc, {partition} FROM cookies");
    let sqlite = crate::fingerprint::sqlite;
    let mut statement = conn.prepare(&sql).map_err(|e| sqlite("query", &e))?;
    let mut rows = statement.query([]).map_err(|e| sqlite("query", &e))?;
    let mut held = Creations::default();
    while let Some(row) = rows.next().map_err(|e| sqlite("query", &e))? {
        let partitioned = match row.get_ref(4).map_err(|e| sqlite("row", &e))? {
            ValueRef::Text(text) | ValueRef::Blob(text) => !text.is_empty(),
            _ => false,
        };
        if partitioned {
            continue;
        }
        let text = |index: usize| -> Result<String, ScanError> {
            Ok(match row.get_ref(index).map_err(|e| sqlite("row", &e))? {
                ValueRef::Text(text) => String::from_utf8_lossy(text).into_owned(),
                _ => String::new(),
            })
        };
        let created = match row.get_ref(3).map_err(|e| sqlite("row", &e))? {
            ValueRef::Integer(created) => created,
            _ => 0,
        };
        let key = (text(0)?, text(1)?, text(2)?);
        let entry = held.0.entry(key).or_insert(created);
        *entry = (*entry).max(created);
    }
    Ok(held)
}

/// `(host_key, name, path)` to the latest `creation_utc`.
#[derive(Default)]
struct Creations(HashMap<Key, i64>);

impl Creations {
    fn get(&self, key: &(&str, &str, &str)) -> Option<&i64> {
        self.0.get(&(key.0.to_owned(), key.1.to_owned(), key.2.to_owned()))
    }
}
