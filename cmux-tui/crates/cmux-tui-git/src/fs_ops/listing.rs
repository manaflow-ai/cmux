//! `fs.list` snapshots behind an `lst_` cursor, sort and filter (the same
//! shapes and comparator as the link's SFTP owner, finder.md 4.2).
//!
//! The owner reads, filters and sorts a directory once and hands out
//! batches. A snapshot lives 5 minutes after its last use; each caller
//! keeps at most 8. Expiry is checked when a listing is used, so nothing
//! runs on a timer.

use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::HashMap;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use super::entry::{Entry, EntryKind};
use super::error::FsError;
use super::sys;

pub const LISTING_PREFIX: &str = "lst_";
pub const LISTING_IDLE_TTL: Duration = Duration::from_secs(5 * 60);
pub const LISTINGS_PER_OWNER: usize = 8;
pub const MAX_BATCH: usize = 1000;
/// Most snapshots the daemon keeps across all callers.
const MAX_LISTINGS: usize = 256;
/// Most entries all snapshots hold together.
const MAX_TOTAL_ENTRIES: usize = 1_000_000;

/// One batch of a listing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Page {
    pub entries: Vec<Entry>,
    pub listing: String,
    pub cursor: Option<String>,
    pub total: u64,
    pub revision: String,
}

struct Listing {
    owner: String,
    entries: Vec<Entry>,
    revision: String,
    last_used: Instant,
}

#[derive(Default)]
pub struct Listings {
    listings: HashMap<String, Listing>,
}

impl Listings {
    /// Stores a sorted snapshot for `owner` and returns its first batch.
    pub fn insert(
        &mut self,
        owner: &str,
        entries: Vec<Entry>,
        revision: String,
        limit: usize,
        now: Instant,
    ) -> Result<Page, FsError> {
        self.expire(now);
        let mut owner_count = 0usize;
        let mut oldest_for_owner: Option<(&str, Instant)> = None;
        for (id, listing) in &self.listings {
            if listing.owner == owner {
                owner_count = owner_count.saturating_add(1);
                if oldest_for_owner.is_none_or(|(_, used)| listing.last_used < used) {
                    oldest_for_owner = Some((id.as_str(), listing.last_used));
                }
            }
        }
        if owner_count >= LISTINGS_PER_OWNER
            && let Some((oldest, _)) = oldest_for_owner
        {
            let key = oldest.to_owned();
            self.listings.remove(&key);
        }
        while !self.listings.is_empty()
            && (self.listings.len() >= MAX_LISTINGS
                || self.total_entries().saturating_add(entries.len()) > MAX_TOTAL_ENTRIES)
        {
            let oldest = self
                .listings
                .iter()
                .min_by_key(|(_, listing)| listing.last_used)
                .map(|(id, _)| id.clone());
            if let Some(key) = oldest {
                self.listings.remove(&key);
            } else {
                break;
            }
        }
        let id = format!("{LISTING_PREFIX}{}", sys::random_hex(12));
        self.listings.insert(
            id.clone(),
            Listing { owner: owner.to_owned(), entries, revision, last_used: now },
        );
        self.page(owner, &id, None, limit, now)
    }

    fn total_entries(&self) -> usize {
        self.listings.values().map(|listing| listing.entries.len()).sum()
    }

    /// A later batch. A listing of another owner is reported as expired so
    /// that its existence does not leak.
    pub fn page(
        &mut self,
        owner: &str,
        listing: &str,
        cursor: Option<&str>,
        limit: usize,
        now: Instant,
    ) -> Result<Page, FsError> {
        self.expire(now);
        let stored = self
            .listings
            .get_mut(listing)
            .filter(|stored| stored.owner == owner)
            .ok_or(FsError::CursorExpired)?;
        stored.last_used = now;
        let offset = match cursor {
            None => 0,
            Some(cursor) => cursor
                .strip_prefix('c')
                .and_then(|offset| offset.parse::<usize>().ok())
                .filter(|offset| *offset <= stored.entries.len())
                .ok_or(FsError::CursorExpired)?,
        };
        let limit = limit.clamp(1, MAX_BATCH);
        let end = offset.saturating_add(limit).min(stored.entries.len());
        Ok(Page {
            entries: stored.entries.get(offset..end).unwrap_or_default().to_vec(),
            listing: listing.to_owned(),
            cursor: (end < stored.entries.len()).then(|| format!("c{end}")),
            total: stored.entries.len() as u64,
            revision: stored.revision.clone(),
        })
    }

    fn expire(&mut self, now: Instant) {
        self.listings.retain(|_, listing| {
            now.saturating_duration_since(listing.last_used) < LISTING_IDLE_TTL
        });
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SortKey {
    #[default]
    Name,
    Modified,
    Size,
    Kind,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SortDirection {
    #[default]
    Asc,
    Desc,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sort {
    #[serde(default)]
    pub key: SortKey,
    #[serde(default)]
    pub dir: SortDirection,
    #[serde(default)]
    pub dirs_first: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Filter {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    /// Dotfiles are listed only when this is true.
    #[serde(default)]
    pub hidden: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kinds: Option<Vec<EntryKind>>,
}

/// Pre-lowercased filter for scanning a directory without per-entry query allocations.
pub(crate) struct CompiledFilter<'a> {
    hidden: bool,
    kinds: Option<&'a [EntryKind]>,
    query_lower: Option<Cow<'a, str>>,
    query_ascii: bool,
}

impl<'a> CompiledFilter<'a> {
    pub(crate) fn new(filter: &'a Filter) -> Self {
        let query_lower = filter.query.as_deref().filter(|q| !q.is_empty()).map(|q| {
            if q.is_ascii() {
                if q.bytes().any(|b| b.is_ascii_uppercase()) {
                    Cow::Owned(q.to_ascii_lowercase())
                } else {
                    Cow::Borrowed(q)
                }
            } else {
                Cow::Owned(q.to_lowercase())
            }
        });
        let query_ascii = query_lower.as_deref().is_some_and(str::is_ascii);
        Self { hidden: filter.hidden, kinds: filter.kinds.as_deref(), query_lower, query_ascii }
    }

    #[inline]
    pub(crate) fn admits_name(&self, name: &str) -> bool {
        if !self.hidden && name.starts_with('.') {
            return false;
        }
        let Some(needle) = self.query_lower.as_deref() else {
            return true;
        };
        if self.query_ascii && name.is_ascii() {
            return contains_ascii_ci(name.as_bytes(), needle.as_bytes());
        }
        name.to_lowercase().contains(needle)
    }

    #[inline]
    pub(crate) fn admits_kind(&self, kind: EntryKind) -> bool {
        self.kinds.is_none_or(|kinds| kinds.contains(&kind))
    }
}

/// Zero-allocation case-insensitive substring match for ASCII `haystack` against
/// an already-lowercased ASCII `needle`.
#[inline]
fn contains_ascii_ci(haystack: &[u8], needle_lower: &[u8]) -> bool {
    let Some((&first, rest)) = needle_lower.split_first() else {
        return true;
    };
    if needle_lower.len() > haystack.len() {
        return false;
    }
    let first_upper = first.to_ascii_uppercase();
    let last_start = haystack.len().saturating_sub(needle_lower.len());
    let mut pos = 0usize;
    while pos <= last_start {
        let slice = haystack.get(pos..=last_start).unwrap_or_default();
        let Some(rel) = slice.iter().position(|&b| b == first || b == first_upper) else {
            return false;
        };
        let hit = pos.saturating_add(rel);
        let tail_start = hit.saturating_add(1);
        let tail_end = hit.saturating_add(needle_lower.len());
        if haystack.get(tail_start..tail_end).is_some_and(|tail| tail.eq_ignore_ascii_case(rest)) {
            return true;
        }
        pos = tail_start;
    }
    false
}

/// Sorts `entries` in place.
pub fn sort_entries(entries: &mut [Entry], sort: Sort) {
    entries.sort_by(|left, right| compare(left, right, sort));
}

fn compare(left: &Entry, right: &Entry, sort: Sort) -> Ordering {
    if sort.dirs_first {
        let left_dir = left.kind == EntryKind::Dir;
        let right_dir = right.kind == EntryKind::Dir;
        if left_dir != right_dir {
            return right_dir.cmp(&left_dir);
        }
    }
    let primary = match sort.key {
        SortKey::Name => Ordering::Equal,
        SortKey::Modified => left.mtime.cmp(&right.mtime),
        SortKey::Size => left.size.cmp(&right.size),
        SortKey::Kind => kind_rank(left.kind).cmp(&kind_rank(right.kind)),
    };
    let ordered = primary.then_with(|| natural(&left.name, &right.name));
    match sort.dir {
        SortDirection::Asc => ordered,
        SortDirection::Desc => ordered.reverse(),
    }
}

fn kind_rank(kind: EntryKind) -> u8 {
    match kind {
        EntryKind::Dir => 0,
        EntryKind::File => 1,
        EntryKind::Symlink => 2,
        EntryKind::Other => 3,
    }
}

/// Natural, case-insensitive order: digit runs compare by value, text runs
/// by lowercase; the raw names break ties so the order is total.
#[must_use]
pub fn natural(left: &str, right: &str) -> Ordering {
    if left.is_ascii() && right.is_ascii() {
        return natural_ascii(left.as_bytes(), right.as_bytes()).then_with(|| left.cmp(right));
    }
    natural_unicode(left, right)
}

#[inline]
fn natural_ascii(left: &[u8], right: &[u8]) -> Ordering {
    let (mut li, mut ri) = (0usize, 0usize);
    loop {
        match (left.get(li).copied(), right.get(ri).copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(lb), Some(rb)) if lb.is_ascii_digit() && rb.is_ascii_digit() => {
                let l_start = li;
                while left.get(li).is_some_and(u8::is_ascii_digit) {
                    li = li.saturating_add(1);
                }
                let r_start = ri;
                while right.get(ri).is_some_and(u8::is_ascii_digit) {
                    ri = ri.saturating_add(1);
                }
                let mut l_nz = l_start;
                while l_nz < li && left.get(l_nz) == Some(&b'0') {
                    l_nz = l_nz.saturating_add(1);
                }
                let mut r_nz = r_start;
                while r_nz < ri && right.get(r_nz) == Some(&b'0') {
                    r_nz = r_nz.saturating_add(1);
                }
                let l_slice = left.get(l_nz..li).unwrap_or_default();
                let r_slice = right.get(r_nz..ri).unwrap_or_default();
                let order = l_slice.len().cmp(&r_slice.len()).then_with(|| l_slice.cmp(r_slice));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(lb), Some(rb)) => {
                let order = lb.to_ascii_lowercase().cmp(&rb.to_ascii_lowercase());
                if order != Ordering::Equal {
                    return order;
                }
                li = li.saturating_add(1);
                ri = ri.saturating_add(1);
            }
        }
    }
}

fn natural_unicode(left: &str, right: &str) -> Ordering {
    let mut left_rest = left;
    let mut right_rest = right;
    loop {
        match (left_rest.chars().next(), right_rest.chars().next()) {
            (None, None) => return left.cmp(right),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(l), Some(r)) if l.is_ascii_digit() && r.is_ascii_digit() => {
                let left_run = take_digits_slice(&mut left_rest);
                let right_run = take_digits_slice(&mut right_rest);
                let left_value = left_run.trim_start_matches('0');
                let right_value = right_run.trim_start_matches('0');
                let order = left_value
                    .len()
                    .cmp(&right_value.len())
                    .then_with(|| left_value.cmp(right_value));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(l), Some(r)) => {
                let order = l.to_lowercase().cmp(r.to_lowercase());
                if order != Ordering::Equal {
                    return order;
                }
                left_rest = left_rest.get(l.len_utf8()..).unwrap_or_default();
                right_rest = right_rest.get(r.len_utf8()..).unwrap_or_default();
            }
        }
    }
}

fn take_digits_slice<'a>(text: &mut &'a str) -> &'a str {
    let len = text.as_bytes().iter().take_while(|b| b.is_ascii_digit()).count();
    let run = text.get(..len).unwrap_or_default();
    *text = text.get(len..).unwrap_or_default();
    run
}
