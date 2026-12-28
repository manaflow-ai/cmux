//! Every browser profile's visit log under one directory: one SQLite file
//! per profile, named by an injective encoding of the profile id.

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use crate::entry::{HistoryEntry, HistoryKind};
use crate::error::HistoryError;
use crate::query::HistoryQuery;
use crate::visits::{NewVisit, VisitStore, VisitSummary};

const EXTENSION: &str = ".sqlite";
/// The page window a list reads per profile when the query has no limit
/// (Swift `HistoryService.entries`).
const DEFAULT_PAGE_LIMIT: usize = 500;

/// What a removal did: how many visits went, and the id that restores them
/// (`None` when nothing was removed). RECOVERABLE-BY-DEFAULT: every removal
/// keeps a backup until it is restored, purged by the person, or its visits
/// pass the retention.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Removal {
    pub removed: usize,
    pub restore_id: Option<String>,
}

/// The visit logs of every profile, opened on first use and kept open (one
/// connection per profile).
pub struct VisitStores {
    directory: PathBuf,
    open: BTreeMap<String, VisitStore>,
}

impl VisitStores {
    /// Stores under `directory`; nothing is created until a store opens.
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self { directory: directory.into(), open: BTreeMap::new() }
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    /// The file of `profile`'s log.
    pub fn path(&self, profile: &str) -> PathBuf {
        self.directory.join(profile_file_name(profile))
    }

    /// `profile`'s log, opened (and created) on first use.
    pub fn store(&mut self, profile: &str) -> Result<&VisitStore, HistoryError> {
        let path = self.path(profile);
        match self.open.entry(profile.to_owned()) {
            Entry::Occupied(entry) => Ok(entry.into_mut()),
            Entry::Vacant(entry) => Ok(entry.insert(VisitStore::open(&path)?)),
        }
    }

    /// Every profile with a log on disk or open, sorted.
    pub fn profiles(&self) -> Result<Vec<String>, HistoryError> {
        let mut profiles: Vec<String> = self.open.keys().cloned().collect();
        match std::fs::read_dir(&self.directory) {
            Ok(entries) => {
                for entry in entries {
                    let name = entry?.file_name();
                    if let Some(profile) = name.to_str().and_then(profile_from_file_name) {
                        profiles.push(profile);
                    }
                }
            }
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        profiles.sort();
        profiles.dedup();
        Ok(profiles)
    }

    /// Records a visit in `profile`'s log; returns the entry id.
    pub fn record(&mut self, profile: &str, visit: &NewVisit) -> Result<String, HistoryError> {
        let id = self.store(profile)?.record(visit)?;
        Ok(format!("page:{profile}:{id}"))
    }

    /// Copies the visits of another log file of the same schema into
    /// `profile`'s log (see [`VisitStore::import`]).
    pub fn import(&mut self, profile: &str, other: &Path) -> Result<usize, HistoryError> {
        self.store(profile)?.import(other)
    }

    /// Sets the title of `url`'s newest visit in `profile`.
    pub fn update_title(
        &mut self,
        profile: &str,
        url: &str,
        title: &str,
    ) -> Result<usize, HistoryError> {
        if !self.known(profile)? {
            return Ok(0);
        }
        self.store(profile)?.update_title(url, title)
    }

    /// `profile`'s summaries (the omnibox seed).
    pub fn summaries(
        &mut self,
        profile: &str,
        limit: usize,
    ) -> Result<Vec<VisitSummary>, HistoryError> {
        if !self.known(profile)? {
            return Ok(Vec::new());
        }
        self.store(profile)?.summaries(limit)
    }

    /// The page entries of every profile for `query`'s window: its text
    /// pre-filter, the start of its range and its limit (default 500) per
    /// profile. Not yet sorted or filtered; pass the merge to
    /// [`crate::apply`].
    pub fn entries(
        &mut self,
        query: &HistoryQuery,
        now_ms: i64,
        local_day_start_ms: i64,
    ) -> Result<Vec<HistoryEntry>, HistoryError> {
        let mut filter = query.filter(now_ms, local_day_start_ms);
        if !query.wants(HistoryKind::Page) || !filter.wants(&HistoryKind::Page) {
            return Ok(Vec::new());
        }
        if let Some(since) = query.range.start(now_ms, local_day_start_ms) {
            filter.after_ms = Some(filter.after_ms.map_or(since, |after| after.max(since)));
        }
        let limit = query.limit.unwrap_or(DEFAULT_PAGE_LIMIT);
        let mut entries = Vec::new();
        for profile in self.profiles()? {
            entries.extend(self.store(&profile)?.entries(&profile, &filter, limit, query.actor)?);
        }
        Ok(entries)
    }

    /// Removes the page visits named by entry ids (`page:<profile>:<id>`);
    /// other ids are ignored. Returns how many visits went.
    pub fn remove_ids<S: AsRef<str>>(&mut self, ids: &[S]) -> Result<Removal, HistoryError> {
        let backup = new_restore_id()?;
        let known = self.profiles()?;
        let mut removed = 0;
        for id in ids {
            if let Some((profile, visit)) = parse_page_id(id.as_ref())
                && known.iter().any(|name| name == profile)
            {
                removed += self.store(profile)?.remove_visit(visit, &backup)?;
            }
        }
        Ok(removal(removed, backup))
    }

    /// Removes every visit of exactly `url` in `profile` (the omnibox's
    /// Remove suggestion). A profile with no log removes nothing and
    /// creates no file.
    pub fn remove_url(&mut self, profile: &str, url: &str) -> Result<Removal, HistoryError> {
        self.remove_urls(&[url], Some(profile))
    }

    /// Removes every visit of exactly one of `urls`, in `profile` or
    /// (`None`) every profile, as one removal with one restore id.
    pub fn remove_urls<S: AsRef<str>>(
        &mut self,
        urls: &[S],
        profile: Option<&str>,
    ) -> Result<Removal, HistoryError> {
        let backup = new_restore_id()?;
        let mut removed = 0;
        for profile in self.targets(profile)? {
            let store = self.store(&profile)?;
            for url in urls {
                removed += store.remove_url(url.as_ref(), &backup)?;
            }
        }
        Ok(removal(removed, backup))
    }

    /// Removes every visit of `host` and its subdomains, in `profile` or
    /// (`None`) every profile.
    pub fn remove_host(
        &mut self,
        host: &str,
        profile: Option<&str>,
    ) -> Result<Removal, HistoryError> {
        let backup = new_restore_id()?;
        let mut removed = 0;
        for profile in self.targets(profile)? {
            removed += self.store(&profile)?.remove_host(host, &backup)?;
        }
        Ok(removal(removed, backup))
    }

    /// Removes visits at or after `since_ms` (`None`: all), in `profile` or
    /// every profile.
    pub fn clear(
        &mut self,
        since_ms: Option<i64>,
        profile: Option<&str>,
    ) -> Result<Removal, HistoryError> {
        self.clear_between(since_ms, i64::MAX, profile)
    }

    /// Removes visits at or after `since_ms` (`None`: from the first) and at
    /// or before `until_ms` (a queued clear's click time), in `profile` or
    /// every profile.
    pub fn clear_between(
        &mut self,
        since_ms: Option<i64>,
        until_ms: i64,
        profile: Option<&str>,
    ) -> Result<Removal, HistoryError> {
        let backup = new_restore_id()?;
        let mut removed = 0;
        for profile in self.targets(profile)? {
            removed += self.store(&profile)?.remove_between(since_ms, until_ms, &backup)?;
        }
        Ok(removal(removed, backup))
    }

    /// Restores a removal in every profile; returns how many visits came back.
    pub fn restore(&mut self, restore_id: &str) -> Result<usize, HistoryError> {
        let mut restored = 0;
        for profile in self.profiles()? {
            restored += self.store(&profile)?.restore(restore_id)?;
        }
        Ok(restored)
    }

    /// Deletes a removal's backup for good (a user-origin op); returns how
    /// many visits it held.
    pub fn purge(&mut self, restore_id: &str) -> Result<usize, HistoryError> {
        let mut purged = 0;
        for profile in self.profiles()? {
            purged += self.store(&profile)?.purge(restore_id)?;
        }
        Ok(purged)
    }

    /// Prunes every profile to 90 days and 100,000 visits.
    pub fn prune(&mut self, now_ms: i64) -> Result<usize, HistoryError> {
        let mut removed = 0;
        for profile in self.profiles()? {
            removed += self.store(&profile)?.prune(now_ms)?;
        }
        Ok(removed)
    }

    /// Whether `profile` has a log on disk or open. Reads and removals of
    /// an unknown profile answer nothing and create no file.
    fn known(&self, profile: &str) -> Result<bool, HistoryError> {
        Ok(self.open.contains_key(profile) || self.profiles()?.iter().any(|name| name == profile))
    }

    fn targets(&self, profile: Option<&str>) -> Result<Vec<String>, HistoryError> {
        match profile {
            Some(profile) if self.known(profile)? => Ok(vec![profile.to_owned()]),
            Some(_) => Ok(Vec::new()),
            None => self.profiles(),
        }
    }
}

fn removal(removed: usize, backup: String) -> Removal {
    Removal { removed, restore_id: (removed > 0).then_some(backup) }
}

const HEX: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn push_hex_byte(out: &mut String, byte: u8) {
    let hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
    let lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
    out.push(char::from(hi));
    out.push(char::from(lo));
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// A fresh restore id, `history:<32 hex>`: 128 bits from the OS random
/// source. An id is a capability to bring data back, so it is never
/// derived from another one.
fn new_restore_id() -> Result<String, HistoryError> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|error| HistoryError::Io(std::io::Error::other(error.to_string())))?;
    let mut out = String::with_capacity(8 + 32);
    out.push_str("history:");
    for &b in &bytes {
        push_hex_byte(&mut out, b);
    }
    Ok(out)
}

/// `page:<profile>:<visit id>`; the profile may contain colons.
fn parse_page_id(id: &str) -> Option<(&str, i64)> {
    let (profile, visit) = id.strip_prefix("page:")?.rsplit_once(':')?;
    Some((profile, visit.parse().ok()?))
}

/// The file name of a profile's log: ASCII letters, digits and `-` stay;
/// `.` stays except as the first character; every other byte becomes `_`
/// and two lowercase hex digits. `_` always starts an escape, so the
/// encoding is injective and never yields `.`, `..` or a path separator.
pub fn profile_file_name(profile: &str) -> String {
    let mut name = String::with_capacity(profile.len() + EXTENSION.len());
    for (index, byte) in profile.bytes().enumerate() {
        let keep = byte.is_ascii_alphanumeric() || byte == b'-' || (byte == b'.' && index > 0);
        if keep {
            name.push(char::from(byte));
        } else {
            name.push('_');
            push_hex_byte(&mut name, byte);
        }
    }
    name.push_str(EXTENSION);
    name
}

/// The profile id of a log file name, or `None` for any other file
/// (including SQLite's `-wal` and `-shm` side files).
pub fn profile_from_file_name(name: &str) -> Option<String> {
    let stem = name.strip_suffix(EXTENSION)?;
    let mut bytes = Vec::with_capacity(stem.len());
    let mut rest = stem.as_bytes();
    while let Some((&byte, tail)) = rest.split_first() {
        if byte == b'_' {
            let [hi, lo, after @ ..] = tail else { return None };
            bytes.push((hex_nibble(*hi)? << 4) | hex_nibble(*lo)?);
            rest = after;
        } else {
            bytes.push(byte);
            rest = tail;
        }
    }
    let profile = String::from_utf8(bytes).ok()?;
    (profile_file_name(&profile) == name).then_some(profile)
}
