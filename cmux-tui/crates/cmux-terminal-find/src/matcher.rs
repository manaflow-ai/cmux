//! The query, compiled once per find with the bar's toggles.

use memchr::memmem;
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};

/// The find bar's toggles. All off by default: a literal, case-insensitive substring, which is
/// what Cmd-F did before the toggles existed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct FindOptions {
    /// Match letter case exactly.
    pub case_sensitive: bool,
    /// Only matches with a word boundary on both sides (`\b`).
    pub whole_word: bool,
    /// The query is a regular expression (Rust `regex` syntax), not a literal.
    pub regex: bool,
}

/// Why a query cannot be searched.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FindError {
    /// The regular expression does not compile; the message says where.
    InvalidPattern(String),
}

impl std::fmt::Display for FindError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidPattern(message) => write!(f, "invalid pattern: {message}"),
        }
    }
}

impl std::error::Error for FindError {}

/// SIMD fast-path engine for plain literal queries (`!regex && !whole_word`).
#[derive(Debug, Clone)]
enum LiteralFastPath {
    /// Case-sensitive literal substring search via SIMD `memmem`.
    CaseSensitive(Box<memmem::Finder<'static>>),
    /// Case-insensitive ASCII literal search. Used only when the haystack is also pure ASCII,
    /// where ASCII case-folding is identical to Unicode simple case-folding (no Kelvin sign or
    /// long-s in ASCII haystacks). Non-ASCII haystacks fall back to `Matcher::regex`.
    AsciiCaseInsensitive { needle_lower: Box<[u8]>, first_lower: u8, first_upper: u8 },
}

/// A compiled query.
#[derive(Debug, Clone)]
pub struct Matcher {
    regex: Regex,
    literal: Option<LiteralFastPath>,
}

/// Bounds a pathological pattern's compiled size, so a pasted regex cannot take the daemon's
/// memory (the `regex` crate's default is 10 MiB; a find needs far less).
const REGEX_SIZE_LIMIT: usize = 2 << 20;

impl Matcher {
    /// Compiles `query`. `Ok(None)` for an empty query, which matches nothing.
    pub fn new(query: &str, options: FindOptions) -> Result<Option<Self>, FindError> {
        if query.is_empty() {
            return Ok(None);
        }
        let body = if options.regex { query.to_owned() } else { regex::escape(query) };
        let pattern = if options.whole_word { format!(r"\b(?:{body})\b") } else { body };
        let regex = RegexBuilder::new(&pattern)
            .case_insensitive(!options.case_sensitive)
            .size_limit(REGEX_SIZE_LIMIT)
            .build()
            .map_err(|err| FindError::InvalidPattern(err.to_string()))?;
        let literal = if !options.regex && !options.whole_word {
            if options.case_sensitive {
                Some(LiteralFastPath::CaseSensitive(Box::new(
                    memmem::Finder::new(query.as_bytes()).into_owned(),
                )))
            } else if query.is_ascii() {
                let needle_lower: Box<[u8]> =
                    query.bytes().map(|b| b.to_ascii_lowercase()).collect();
                needle_lower.first().copied().map(|first_lower| {
                    LiteralFastPath::AsciiCaseInsensitive {
                        first_lower,
                        first_upper: first_lower.to_ascii_uppercase(),
                        needle_lower,
                    }
                })
            } else {
                None
            }
        } else {
            None
        };
        Ok(Some(Self { regex, literal }))
    }

    /// The byte ranges of every non-empty match in `text`, left to right. A pattern that can
    /// match the empty string (`a*`) reports only its non-empty matches, so a find never counts
    /// a highlight with nothing in it.
    pub fn ranges<'t>(&'t self, text: &'t str) -> impl Iterator<Item = (usize, usize)> + 't {
        match &self.literal {
            Some(LiteralFastPath::CaseSensitive(finder)) => {
                MatchIter::CaseSensitive { haystack: text.as_bytes(), finder, pos: 0 }
            }
            Some(LiteralFastPath::AsciiCaseInsensitive {
                needle_lower,
                first_lower,
                first_upper,
            }) if text.is_ascii() => MatchIter::AsciiCaseInsensitive {
                haystack: text.as_bytes(),
                needle_lower,
                first_lower: *first_lower,
                first_upper: *first_upper,
                pos: 0,
            },
            _ => MatchIter::Regex(self.regex.find_iter(text)),
        }
    }
}

enum MatchIter<'m, 't> {
    CaseSensitive {
        haystack: &'t [u8],
        finder: &'m memmem::Finder<'static>,
        pos: usize,
    },
    AsciiCaseInsensitive {
        haystack: &'t [u8],
        needle_lower: &'m [u8],
        first_lower: u8,
        first_upper: u8,
        pos: usize,
    },
    Regex(regex::Matches<'m, 't>),
}

impl Iterator for MatchIter<'_, '_> {
    type Item = (usize, usize);

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::CaseSensitive { haystack, finder, pos } => {
                let needle_len = finder.needle().len();
                let rest = haystack.get(*pos..)?;
                let rel = finder.find(rest)?;
                let start = pos.saturating_add(rel);
                let end = start.saturating_add(needle_len);
                *pos = end;
                Some((start, end))
            }
            Self::AsciiCaseInsensitive {
                haystack,
                needle_lower,
                first_lower,
                first_upper,
                pos,
            } => {
                let needle_len = needle_lower.len();
                let tail_needle = needle_lower.get(1..).unwrap_or_default();
                while *pos + needle_len <= haystack.len() {
                    let search_end = haystack.len().saturating_sub(needle_len).saturating_add(1);
                    let search = haystack.get(*pos..search_end)?;
                    let rel = if first_lower == first_upper {
                        memchr::memchr(*first_lower, search)?
                    } else {
                        memchr::memchr2(*first_lower, *first_upper, search)?
                    };
                    let start = pos.saturating_add(rel);
                    let end = start.saturating_add(needle_len);
                    if tail_needle.is_empty()
                        || haystack
                            .get(start + 1..end)
                            .is_some_and(|slice| slice.eq_ignore_ascii_case(tail_needle))
                    {
                        *pos = end;
                        return Some((start, end));
                    }
                    *pos = start.saturating_add(1);
                }
                None
            }
            Self::Regex(matches) => {
                for found in matches.by_ref() {
                    if !found.is_empty() {
                        return Some((found.start(), found.end()));
                    }
                }
                None
            }
        }
    }
}
