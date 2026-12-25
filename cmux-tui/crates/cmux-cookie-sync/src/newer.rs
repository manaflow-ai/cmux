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

use crate::fingerprint::{CookieColumns, ScanError, Snapshot};
use crate::hash::Fnv;
use rusqlite::types::ValueRef;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::path::Path;

/// Maximum distinct host keys pushed into a SQL `WHERE host_key IN (...)` clause.
const MAX_SQL_IN_HOSTS: usize = 256;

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
    let mut index = CandidateIndex::new(candidates);
    snapshot.read(|conn| read_creations(conn, &mut index))?;
    Ok(index.into_held(candidates))
}

#[inline]
fn key_hash(host: &str, name: &str, path: &str) -> u64 {
    let mut hash = Fnv::new();
    hash.field(host.as_bytes());
    hash.field(name.as_bytes());
    hash.field(path.as_bytes());
    hash.finish()
}

/// Borrowed candidate lookup table: zero `String` allocations per SQLite row
/// and zero allocations per candidate lookup, with exact collision chaining.
struct CandidateIndex<'a> {
    wanted_hosts: HashSet<&'a str>,
    distinct_hosts: Vec<&'a str>,
    can_sql_filter_hosts: bool,
    keys: Vec<(&'a str, &'a str, &'a str)>,
    latest: Vec<Option<i64>>,
    next: Vec<Option<usize>>,
    heads: HashMap<u64, usize>,
    candidate_slots: Vec<usize>,
}

impl<'a> CandidateIndex<'a> {
    fn new(candidates: &'a [Candidate]) -> Self {
        let cap = candidates.len();
        let mut wanted_hosts: HashSet<&'a str> = HashSet::new();
        let mut distinct_hosts: Vec<&'a str> = Vec::new();
        let mut can_sql_filter_hosts = true;
        let mut keys: Vec<(&'a str, &'a str, &'a str)> = Vec::with_capacity(cap);
        let mut latest: Vec<Option<i64>> = Vec::with_capacity(cap);
        let mut next: Vec<Option<usize>> = Vec::with_capacity(cap);
        let mut heads: HashMap<u64, usize> = HashMap::with_capacity(cap);
        let mut candidate_slots: Vec<usize> = Vec::with_capacity(cap);

        for candidate in candidates {
            let host = candidate.host.as_str();
            let name = candidate.name.as_str();
            let path = candidate.path.as_str();
            if wanted_hosts.insert(host) {
                if host.is_empty()
                    || host.contains('\u{FFFD}')
                    || distinct_hosts.len() >= MAX_SQL_IN_HOSTS
                {
                    can_sql_filter_hosts = false;
                } else {
                    distinct_hosts.push(host);
                }
            }
            let h = key_hash(host, name, path);
            let mut found = None;
            let mut cursor = heads.get(&h).copied();
            while let Some(slot) = cursor {
                if keys
                    .get(slot)
                    .is_some_and(|&(kh, kn, kp)| kh == host && kn == name && kp == path)
                {
                    found = Some(slot);
                    break;
                }
                cursor = next.get(slot).copied().flatten();
            }
            let slot = match found {
                Some(slot) => slot,
                None => {
                    let slot = keys.len();
                    keys.push((host, name, path));
                    latest.push(None);
                    let prev = heads.insert(h, slot);
                    next.push(prev);
                    slot
                }
            };
            candidate_slots.push(slot);
        }

        Self {
            wanted_hosts,
            distinct_hosts,
            can_sql_filter_hosts,
            keys,
            latest,
            next,
            heads,
            candidate_slots,
        }
    }

    #[inline]
    fn wants_host(&self, host: &str) -> bool {
        self.wanted_hosts.contains(host)
    }

    #[inline]
    fn record(&mut self, host: &str, name: &str, path: &str, created: i64) {
        let h = key_hash(host, name, path);
        let mut cursor = self.heads.get(&h).copied();
        while let Some(slot) = cursor {
            if self
                .keys
                .get(slot)
                .is_some_and(|&(kh, kn, kp)| kh == host && kn == name && kp == path)
            {
                if let Some(entry) = self.latest.get_mut(slot) {
                    *entry = Some(entry.map_or(created, |prev| prev.max(created)));
                }
                return;
            }
            cursor = self.next.get(slot).copied().flatten();
        }
    }

    fn into_held(self, candidates: &[Candidate]) -> Vec<bool> {
        self.candidate_slots
            .iter()
            .zip(candidates)
            .map(|(&slot, candidate)| {
                self.latest
                    .get(slot)
                    .copied()
                    .flatten()
                    .is_some_and(|created| created > candidate.created)
            })
            .collect()
    }
}

#[inline]
fn text_ref(value: ValueRef<'_>) -> Cow<'_, str> {
    match value {
        ValueRef::Text(text) => match std::str::from_utf8(text) {
            Ok(s) => Cow::Borrowed(s),
            Err(_) => String::from_utf8_lossy(text),
        },
        _ => Cow::Borrowed(""),
    }
}

/// Streams only matching unpartitioned cookies' creation times into `index`.
fn read_creations(
    conn: &rusqlite::Connection,
    index: &mut CandidateIndex<'_>,
) -> Result<(), ScanError> {
    let cols = crate::fingerprint::columns(conn)?;
    let needed = CookieColumns::HOST_KEY
        | CookieColumns::NAME
        | CookieColumns::PATH
        | CookieColumns::CREATION_UTC;
    if !cols.has(needed) {
        return Err(ScanError::Unreadable("not a Chromium cookies table".to_owned()));
    }
    let partition =
        if cols.has(CookieColumns::TOP_FRAME_SITE_KEY) { "top_frame_site_key" } else { "''" };
    let sqlite = crate::fingerprint::sqlite;

    let mut sql = format!("SELECT host_key, name, path, creation_utc, {partition} FROM cookies");
    let use_in = index.can_sql_filter_hosts && !index.distinct_hosts.is_empty();
    if use_in {
        sql.push_str(" WHERE host_key IN (");
        for i in 0..index.distinct_hosts.len() {
            if i > 0 {
                sql.push(',');
            }
            sql.push('?');
        }
        sql.push(')');
    }

    let mut statement = conn.prepare(&sql).map_err(|e| sqlite("query", &e))?;
    let mut rows = if use_in {
        statement
            .query(rusqlite::params_from_iter(index.distinct_hosts.iter().copied()))
            .map_err(|e| sqlite("query", &e))?
    } else {
        statement.query([]).map_err(|e| sqlite("query", &e))?
    };

    while let Some(row) = rows.next().map_err(|e| sqlite("query", &e))? {
        let partitioned = match row.get_ref(4).map_err(|e| sqlite("row", &e))? {
            ValueRef::Text(text) | ValueRef::Blob(text) => !text.is_empty(),
            _ => false,
        };
        if partitioned {
            continue;
        }
        let host = text_ref(row.get_ref(0).map_err(|e| sqlite("row", &e))?);
        if !use_in && !index.wants_host(host.as_ref()) {
            continue;
        }
        let name = text_ref(row.get_ref(1).map_err(|e| sqlite("row", &e))?);
        let path = text_ref(row.get_ref(2).map_err(|e| sqlite("row", &e))?);
        let created = match row.get_ref(3).map_err(|e| sqlite("row", &e))? {
            ValueRef::Integer(created) => created,
            _ => 0,
        };
        index.record(host.as_ref(), name.as_ref(), path.as_ref(), created);
    }
    Ok(())
}
