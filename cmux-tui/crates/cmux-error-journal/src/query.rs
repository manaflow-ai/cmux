//! Which entries a reader asked for, in which order, and the text Copy Logs puts on the clipboard.

use crate::entry::{Entry, Level};
use crate::text::push_iso8601_ms;
use serde::{Deserialize, Serialize};
use std::cmp::Reverse;

/// The order entries come back in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Order {
    /// Newest first.
    #[default]
    Recent,
    /// Most occurrences first.
    Count,
}

/// A filter over the journal. `since` is seconds since 1970.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Query {
    /// Only entries last seen at or after this time.
    pub since: Option<f64>,
    /// Only these sources (`page` matches `page:settings`); empty is all.
    pub sources: Vec<String>,
    /// Only this level and worse.
    pub minimum_level: Level,
    /// Only entries whose template or sample contains this, ignoring case.
    pub text: Option<String>,
    /// The order.
    pub order: Order,
    /// At most this many.
    pub limit: i64,
}

impl Default for Query {
    fn default() -> Self {
        Self {
            since: None,
            sources: Vec::new(),
            minimum_level: Level::Warning,
            text: None,
            order: Order::Recent,
            limit: 50,
        }
    }
}

fn contains_ascii_case_insensitive(haystack: &[u8], needle_lower: &[u8]) -> bool {
    let Some(&first) = needle_lower.first() else { return true };
    if needle_lower.len() > haystack.len() {
        return false;
    }
    let first_upper = first.to_ascii_uppercase();
    let tail = needle_lower.get(1..).unwrap_or_default();
    let limit = haystack.len().saturating_sub(needle_lower.len()).saturating_add(1);
    let mut pos = 0usize;
    while pos < limit {
        let Some(rel) = haystack
            .get(pos..limit)
            .and_then(|s| s.iter().position(|&b| b == first || b == first_upper))
        else {
            return false;
        };
        let at = pos.saturating_add(rel);
        if haystack
            .get(at.saturating_add(1)..at.saturating_add(needle_lower.len()))
            .is_some_and(|slice| slice.eq_ignore_ascii_case(tail))
        {
            return true;
        }
        pos = at.saturating_add(1);
    }
    false
}

fn contains_ignoring_case_lower(haystack: &str, needle_lower: &str) -> bool {
    if haystack.is_ascii() && needle_lower.is_ascii() {
        return contains_ascii_case_insensitive(haystack.as_bytes(), needle_lower.as_bytes());
    }
    haystack.to_lowercase().contains(needle_lower)
}

fn source_matches(entry_source: &str, filter_source: &str) -> bool {
    entry_source == filter_source
        || entry_source.strip_prefix(filter_source).is_some_and(|rest| rest.starts_with(':'))
}

impl Query {
    fn matches_prepared(
        &self,
        entry: &Entry,
        since_ms: Option<i64>,
        needle_lower: Option<&str>,
    ) -> bool {
        if let Some(since_ms) = since_ms
            && entry.last_ms < since_ms
        {
            return false;
        }
        if entry.level < self.minimum_level {
            return false;
        }
        if !self.sources.is_empty()
            && !self.sources.iter().any(|source| source_matches(&entry.source, source))
        {
            return false;
        }
        if let Some(needle) = needle_lower
            && !contains_ignoring_case_lower(&entry.template, needle)
            && !contains_ignoring_case_lower(&entry.sample, needle)
        {
            return false;
        }
        true
    }

    /// Whether `entry` passes the filter.
    pub fn matches(&self, entry: &Entry) -> bool {
        let since_ms = self.since.map(|since| (since * 1000.0) as i64);
        let text = self.text.as_deref().filter(|text| !text.is_empty());
        if let Some(text) = text {
            if text.is_ascii() && entry.template.is_ascii() && entry.sample.is_ascii() {
                if let Some(since_ms) = since_ms
                    && entry.last_ms < since_ms
                {
                    return false;
                }
                if entry.level < self.minimum_level {
                    return false;
                }
                if !self.sources.is_empty()
                    && !self.sources.iter().any(|source| source_matches(&entry.source, source))
                {
                    return false;
                }
                let mut stack_lower = [0_u8; 128];
                if let Some(buf) = stack_lower.get_mut(..text.len()) {
                    for (dst, &src) in buf.iter_mut().zip(text.as_bytes()) {
                        *dst = src.to_ascii_lowercase();
                    }
                    return contains_ascii_case_insensitive(entry.template.as_bytes(), buf)
                        || contains_ascii_case_insensitive(entry.sample.as_bytes(), buf);
                }
            }
            let lower = text.to_lowercase();
            return self.matches_prepared(entry, since_ms, Some(lower.as_str()));
        }
        self.matches_prepared(entry, since_ms, None)
    }

    /// The entries that pass, sorted and cut to the limit.
    pub fn select<'a>(&self, entries: impl IntoIterator<Item = &'a Entry>) -> Vec<Entry> {
        let limit = usize::try_from(self.limit.max(0)).unwrap_or(0);
        if limit == 0 {
            return Vec::new();
        }
        let since_ms = self.since.map(|since| (since * 1000.0) as i64);
        let needle_lower =
            self.text.as_deref().filter(|text| !text.is_empty()).map(str::to_lowercase);
        let needle = needle_lower.as_deref();
        let mut matching: Vec<(usize, &Entry)> = entries
            .into_iter()
            .filter(|entry| self.matches_prepared(entry, since_ms, needle))
            .enumerate()
            .collect();
        fn select_top_k<T, K: Ord>(items: &mut Vec<T>, limit: usize, mut key: impl FnMut(&T) -> K) {
            if items.len() > limit {
                items.select_nth_unstable_by_key(limit, &mut key);
                items.truncate(limit);
            }
            items.sort_unstable_by_key(key);
        }
        match self.order {
            Order::Recent => select_top_k(&mut matching, limit, |(idx, entry)| {
                (Reverse(entry.last_ms), Reverse(entry.count), *idx)
            }),
            Order::Count => select_top_k(&mut matching, limit, |(idx, entry)| {
                (Reverse(entry.count), Reverse(entry.last_ms), *idx)
            }),
        }
        matching.into_iter().map(|(_, entry)| entry.clone()).collect()
    }
}

fn push_u64(out: &mut String, mut value: u64) {
    let mut buf = [0_u8; 20];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add((value % 10) as u8);
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Ok(s) = std::str::from_utf8(buf.get(pos..).unwrap_or_default()) {
        out.push_str(s);
    }
}

/// Copy Logs' text: the header, a blank line, then per entry its last-seen time, level, source,
/// count and sample, with its top frame under it.
pub fn report_text(header: &[String], entries: &[Entry]) -> String {
    let header_bytes: usize = header.iter().map(|line| line.len().saturating_add(1)).sum();
    let entry_bytes: usize = if entries.is_empty() {
        24
    } else {
        entries
            .iter()
            .map(|entry| {
                entry
                    .source
                    .len()
                    .saturating_add(entry.sample.len())
                    .saturating_add(
                        entry.top_frame.as_deref().map_or(0, |f| f.len().saturating_add(8)),
                    )
                    .saturating_add(40)
            })
            .sum()
    };
    let mut out = String::with_capacity(header_bytes.saturating_add(entry_bytes).saturating_add(2));
    for line in header {
        out.push_str(line);
        out.push('\n');
    }
    out.push('\n');
    if entries.is_empty() {
        out.push_str("No problems recorded.\n");
        return out;
    }
    for entry in entries {
        push_iso8601_ms(&mut out, entry.last_ms);
        out.push(' ');
        out.push_str(entry.level.as_str());
        out.push(' ');
        out.push_str(&entry.source);
        out.push_str(" ×");
        push_u64(&mut out, entry.count);
        out.push_str(": ");
        out.push_str(&entry.sample);
        out.push('\n');
        if let Some(frame) = entry.top_frame.as_deref().filter(|frame| !frame.is_empty()) {
            out.push_str("    at ");
            out.push_str(frame);
            out.push('\n');
        }
    }
    out
}
