//! The files a grid shows, newest first, keyed by path (Swift `ScreenshotListing`).
//!
//! Order: newer modification date first, then name (case-insensitive, numeric), then path. A path
//! is listed at most once. `replace` re-sorts (O(n log n)); `upsert` and `remove` find their place
//! by binary search, so a live folder of thousands of files takes a new screenshot without a sort.

use crate::rule::MediaKind;
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

/// One file in the grid (Swift `FileGridItem`).
#[derive(Clone, Debug, PartialEq)]
pub struct Item {
    /// The file's path: the item's identity.
    pub path: String,
    /// The file's name (the path's last component).
    pub name: String,
    /// Picture, movie or other.
    pub kind: MediaKind,
    /// Size in bytes.
    pub size: i64,
    /// Last modification time, seconds (any epoch, the same for every item).
    pub modified: f64,
    /// The id of the source the item was listed from.
    pub source: String,
}

impl Item {
    /// An item whose name is the last component of `path`.
    pub fn new(
        path: impl Into<String>,
        kind: MediaKind,
        size: i64,
        modified: f64,
        source: impl Into<String>,
    ) -> Self {
        let path = path.into();
        let name = path.trim_end_matches('/').rsplit('/').next().unwrap_or_default().to_owned();
        Self { path, name, kind, size, modified, source: source.into() }
    }
}

/// Compares names as Foundation's `compare(_:options: [.caseInsensitive, .numeric])` does: runs of
/// digits by their value, everything else case-insensitively.
pub fn compare_names(lhs: &str, rhs: &str) -> Ordering {
    if lhs.is_ascii() && rhs.is_ascii() {
        return compare_names_ascii(lhs.as_bytes(), rhs.as_bytes());
    }
    compare_names_unicode(lhs, rhs)
}

fn compare_names_ascii(mut a: &[u8], mut b: &[u8]) -> Ordering {
    while let (Some((&x, rest_a)), Some((&y, rest_b))) = (a.split_first(), b.split_first()) {
        if x.is_ascii_digit() && y.is_ascii_digit() {
            let da = take_ascii_digits(&mut a);
            let db = take_ascii_digits(&mut b);
            let order = da.len().cmp(&db.len()).then_with(|| da.cmp(db));
            if order != Ordering::Equal {
                return order;
            }
        } else {
            a = rest_a;
            b = rest_b;
            let order = x.to_ascii_lowercase().cmp(&y.to_ascii_lowercase());
            if order != Ordering::Equal {
                return order;
            }
        }
    }
    a.len().cmp(&b.len())
}

fn compare_names_unicode(mut a: &str, mut b: &str) -> Ordering {
    loop {
        let ab = a.as_bytes();
        let bb = b.as_bytes();
        match (ab.first().copied(), bb.first().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let da = take_ascii_digits_str(&mut a);
                let db = take_ascii_digits_str(&mut b);
                let order = da.len().cmp(&db.len()).then_with(|| da.cmp(db));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(_), Some(_)) => {
                let mut ac = a.chars();
                let mut bc = b.chars();
                let (Some(x), Some(y)) = (ac.next(), bc.next()) else {
                    return Ordering::Equal;
                };
                a = ac.as_str();
                b = bc.as_str();
                let order = x.to_lowercase().cmp(y.to_lowercase());
                if order != Ordering::Equal {
                    return order;
                }
            }
        }
    }
}

/// Consumes a run of ASCII digits and returns the slice with leading zeros stripped.
fn take_ascii_digits<'a>(bytes: &mut &'a [u8]) -> &'a [u8] {
    let n = bytes.iter().take_while(|b| b.is_ascii_digit()).count();
    let (run, rest) = bytes.split_at_checked(n).unwrap_or((*bytes, b""));
    *bytes = rest;
    let zeros = run.iter().take_while(|&&b| b == b'0').count();
    run.get(zeros..).unwrap_or_default()
}

/// Consumes a run of ASCII digits from `text` and returns the digit bytes without leading zeros.
fn take_ascii_digits_str<'a>(text: &mut &'a str) -> &'a [u8] {
    let n = text.bytes().take_while(u8::is_ascii_digit).count();
    let (run, rest) = text.split_at_checked(n).unwrap_or((*text, ""));
    *text = rest;
    let bytes = run.as_bytes();
    let zeros = bytes.iter().take_while(|&&b| b == b'0').count();
    bytes.get(zeros..).unwrap_or_default()
}

/// Case and diacritic folding for the search box: `É` and `e` match.
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    text.nfd().filter(|c| !is_combining_mark(*c)).flat_map(char::to_lowercase).collect()
}

/// Zero-allocation ASCII case-insensitive substring check (`needle_lower` is already lowercase).
fn contains_ascii_ci(haystack: &[u8], needle_lower: &[u8]) -> bool {
    let Some((&first, rest)) = needle_lower.split_first() else {
        return true;
    };
    let Some(limit) = haystack.len().checked_sub(needle_lower.len()) else {
        return false;
    };
    let upper = first.to_ascii_uppercase();
    for (i, &b) in haystack.iter().take(limit.saturating_add(1)).enumerate() {
        let tail_start = i.saturating_add(1);
        if (b == first || b == upper)
            && haystack
                .get(tail_start..tail_start.saturating_add(rest.len()))
                .is_some_and(|tail| tail.eq_ignore_ascii_case(rest))
        {
            return true;
        }
    }
    false
}

/// Whether `fold(name)` contains the already-folded `needle`.
fn contains_folded(name: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return true;
    }
    if name.is_ascii() {
        if !needle.is_ascii() {
            return false;
        }
        return contains_ascii_ci(name.as_bytes(), needle.as_bytes());
    }
    fold(name).contains(needle)
}

/// The grid's order: `lhs` shows before `rhs`.
pub fn precedes(lhs: &Item, rhs: &Item) -> bool {
    order(lhs, rhs) == Ordering::Less
}

/// The grid's order as an [`Ordering`] (Less: `lhs` shows first).
pub fn order(lhs: &Item, rhs: &Item) -> Ordering {
    if lhs.modified != rhs.modified {
        return if lhs.modified > rhs.modified { Ordering::Less } else { Ordering::Greater };
    }
    compare_names(&lhs.name, &rhs.name).then_with(|| lhs.path.cmp(&rhs.path))
}

/// The sorted listing.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Listing {
    items: Vec<Item>,
    by_path: HashMap<String, Item>,
}

impl Listing {
    /// A listing of these items (sorted here; a later duplicate path wins).
    pub fn new(items: impl IntoIterator<Item = Item>) -> Self {
        let iter = items.into_iter();
        let (lower, _) = iter.size_hint();
        let mut listing =
            Self { items: Vec::with_capacity(lower), by_path: HashMap::with_capacity(lower) };
        for item in iter {
            listing.by_path.insert(item.path.clone(), item);
        }
        listing.resort();
        listing
    }

    fn resort(&mut self) {
        self.items.clear();
        self.items.reserve(self.by_path.len().saturating_sub(self.items.capacity()));
        self.items.extend(self.by_path.values().cloned());
        self.items.sort_unstable_by(order);
    }

    /// Every item, newest first.
    pub fn items(&self) -> &[Item] {
        &self.items
    }

    /// The number of items.
    pub fn len(&self) -> usize {
        self.items.len()
    }

    /// Whether nothing is listed.
    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// The item at `path`, if listed.
    pub fn item(&self, path: &str) -> Option<&Item> {
        self.by_path.get(path)
    }

    /// Swaps every item of `source` for `items` (a fresh scan of that folder).
    pub fn replace(&mut self, source: &str, items: impl IntoIterator<Item = Item>) {
        self.by_path.retain(|_, item| item.source != source);
        for item in items {
            self.by_path.insert(item.path.clone(), item);
        }
        self.resort();
    }

    /// Drops every item of `source`.
    pub fn remove_source(&mut self, source: &str) {
        self.by_path.retain(|_, item| item.source != source);
        self.items.retain(|item| item.source != source);
    }

    /// Adds the item, or moves it to its new place when its path is listed.
    pub fn upsert(&mut self, item: Item) {
        if let Some(old) = self.by_path.get(&item.path) {
            if *old == item {
                return;
            }
            if let Some(index) = self.index_of(old) {
                self.items.remove(index);
            }
        }
        let at = self.insertion_index(&item);
        self.by_path.insert(item.path.clone(), item.clone());
        self.items.insert(at, item);
    }

    /// Removes the item at `path`.
    pub fn remove(&mut self, path: &str) {
        let Some(old) = self.by_path.remove(path) else { return };
        if let Some(index) = self.index_of(&old) {
            self.items.remove(index);
        }
    }

    /// The positions (in [`Self::items`]) of the items whose name contains `query` (case- and
    /// diacritic-insensitive) and whose source is in `sources` (None: every source).
    pub fn filtered_indices(&self, query: &str, sources: Option<&HashSet<String>>) -> Vec<usize> {
        let needle = fold(query.trim());
        if needle.is_empty() && sources.is_none() {
            return (0..self.items.len()).collect();
        }
        self.items
            .iter()
            .enumerate()
            .filter(|(_, item)| sources.is_none_or(|s| s.contains(&item.source)))
            .filter(|(_, item)| contains_folded(&item.name, &needle))
            .map(|(index, _)| index)
            .collect()
    }

    /// The items [`Self::filtered_indices`] keeps, newest first.
    pub fn filtered(&self, query: &str, sources: Option<&HashSet<String>>) -> Vec<&Item> {
        let needle = fold(query.trim());
        if needle.is_empty() && sources.is_none() {
            return self.items.iter().collect();
        }
        self.items
            .iter()
            .filter(|item| sources.is_none_or(|s| s.contains(&item.source)))
            .filter(|item| contains_folded(&item.name, &needle))
            .collect()
    }

    /// The number of items of each source.
    pub fn counts_by_source(&self) -> HashMap<String, usize> {
        let mut counts: HashMap<String, usize> = HashMap::new();
        for item in &self.items {
            if let Some(count) = counts.get_mut(&item.source) {
                *count = count.saturating_add(1);
            } else {
                counts.insert(item.source.clone(), 1);
            }
        }
        counts
    }

    /// The position of the item at `path`, if listed.
    pub fn position(&self, path: &str) -> Option<usize> {
        self.by_path.get(path).and_then(|item| self.index_of(item))
    }

    fn insertion_index(&self, item: &Item) -> usize {
        self.items.partition_point(|probe| precedes(probe, item))
    }

    fn index_of(&self, item: &Item) -> Option<usize> {
        let index = self.insertion_index(item);
        (self.items.get(index)?.path == item.path).then_some(index)
    }
}

#[cfg(test)]
#[path = "listing_tests.rs"]
mod tests;
