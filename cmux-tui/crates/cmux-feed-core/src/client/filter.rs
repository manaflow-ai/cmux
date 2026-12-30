//! The Inbox's filter (Swift `FeedInboxFilter`): client-only presentation of
//! the owner's feed. Filtering never marks an item read or changes the
//! selection. Search terms match case, diacritic and width insensitive, as
//! Swift `range(of:options: [.caseInsensitive, .diacriticInsensitive])`
//! did.

use std::cell::RefCell;

use icu_normalizer::DecomposingNormalizerBorrowed;
use icu_normalizer::properties::CanonicalCombiningClassMapBorrowed;
use serde::Deserialize;

use super::item::{FeedItem, Poster};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Connection {
    #[default]
    Feed,
    Github,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Category {
    #[default]
    All,
    Unread,
    NeedsYou,
    Notices,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Filter {
    #[serde(default)]
    pub connection: Connection,
    #[serde(default)]
    pub category: Category,
    #[serde(default)]
    pub query: Option<String>,
}

thread_local! {
    static FOLD_SCRATCH: RefCell<String> = const { RefCell::new(String::new()) };
}

/// A filter with its query folded once.
pub struct Matcher {
    filter: Filter,
    terms: Vec<String>,
    /// True when any folded term contains ASCII space (e.g. a non-whitespace Unicode
    /// character whose NFKD decomposition includes U+0020), so a term could match
    /// across the space separating two item fields.
    has_space_term: bool,
}

impl Matcher {
    pub fn new(filter: Filter) -> Self {
        let terms: Vec<String> =
            filter.query.as_deref().unwrap_or_default().split_whitespace().map(fold).collect();
        let has_space_term = terms.iter().any(|term| term.contains(' '));
        Self { filter, terms, has_space_term }
    }

    pub fn is_everything(&self) -> bool {
        self.filter.connection == Connection::Feed
            && self.filter.category == Category::All
            && self.terms.is_empty()
    }

    pub fn keeps(&self, item: &FeedItem) -> bool {
        if self.filter.connection == Connection::Github && !is_github(item) {
            return false;
        }
        let category = match self.filter.category {
            Category::All => true,
            Category::Unread => item.is_unread(),
            Category::NeedsYou => item.is_open_request(),
            Category::Notices => !item.is_request(),
        };
        if !category {
            return false;
        }
        if self.terms.is_empty() {
            return true;
        }
        FOLD_SCRATCH.with(|cell| {
            let mut scratch = cell.borrow_mut();
            let url = item.context_str("url").unwrap_or_default();
            // Space has canonical combining class 0, so it is an NFKD boundary. When no
            // folded term contains a space, a term matches the joined fields iff it matches
            // one field; fold the short header fields first to skip folding up to 4 KiB of
            // body whenever the header already satisfies every term.
            if !self.has_space_term && self.terms.len() <= 64 {
                scratch.clear();
                fold_into(&item.title, &mut scratch);
                scratch.push(' ');
                fold_poster_display_label_into(&item.poster, &mut scratch);
                if !url.is_empty() {
                    scratch.push(' ');
                    fold_into(url, &mut scratch);
                }
                let mut unmatched = 0u64;
                for (index, term) in self.terms.iter().enumerate() {
                    if !scratch.contains(term.as_str()) {
                        unmatched |= 1u64 << index;
                    }
                }
                if unmatched == 0 {
                    return true;
                }
                if item.body.is_empty() {
                    return false;
                }
                scratch.clear();
                fold_into(&item.body, &mut scratch);
                for (index, term) in self.terms.iter().enumerate() {
                    if (unmatched & (1u64 << index)) != 0 && !scratch.contains(term.as_str()) {
                        return false;
                    }
                }
                return true;
            }
            scratch.clear();
            fold_into(&item.title, &mut scratch);
            scratch.push(' ');
            fold_into(&item.body, &mut scratch);
            scratch.push(' ');
            fold_poster_display_label_into(&item.poster, &mut scratch);
            scratch.push(' ');
            fold_into(url, &mut scratch);
            self.terms.iter().all(|term| scratch.contains(term.as_str()))
        })
    }
}

/// A GitHub item: the integration's dedupe namespace, or its label.
pub fn is_github(item: &FeedItem) -> bool {
    item.dedupe_key.as_deref().is_some_and(|key| key.starts_with("github:"))
        || item.poster.label == "GitHub"
}

const NFKD: DecomposingNormalizerBorrowed<'static> = DecomposingNormalizerBorrowed::new_nfkd();
const COMBINING_CLASS: CanonicalCombiningClassMapBorrowed<'static> =
    CanonicalCombiningClassMapBorrowed::new();

/// The folded form of `text`: NFKD, combining marks dropped, lowercased
/// (the history search's fold, cmux-history `fold`).
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    let mut out = String::with_capacity(text.len());
    fold_non_ascii_into(text, &mut out);
    out
}

fn fold_into(text: &str, out: &mut String) {
    if text.is_ascii() {
        let start = out.len();
        out.push_str(text);
        if let Some(added) = out.get_mut(start..) {
            added.make_ascii_lowercase();
        }
    } else {
        fold_non_ascii_into(text, out);
    }
}

fn fold_non_ascii_into(text: &str, out: &mut String) {
    out.reserve(text.len());
    for ch in NFKD.normalize_iter(text.chars()) {
        if COMBINING_CLASS.get_u8(ch) != 0 {
            continue;
        }
        for lower in ch.to_lowercase() {
            if COMBINING_CLASS.get_u8(lower) != 0 {
                continue;
            }
            match lower {
                'ß' => out.push_str("ss"),
                'ς' => out.push('σ'),
                other => out.push(other),
            }
        }
    }
}

fn fold_poster_display_label_into(poster: &Poster, out: &mut String) {
    match poster.harness.as_deref().filter(|harness| !harness.is_empty()) {
        None => fold_into(&poster.label, out),
        Some(harness) if poster.label.is_empty() => fold_into(harness, out),
        Some(harness) => {
            fold_into(harness, out);
            // U+00B7 MIDDLE DOT is invariant under NFKD, CCC 0, and lowercase.
            out.push_str(" · ");
            fold_into(&poster.label, out);
        }
    }
}
