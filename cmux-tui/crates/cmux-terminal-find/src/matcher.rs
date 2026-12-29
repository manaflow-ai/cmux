//! The query, compiled once per find with the bar's toggles.

use std::sync::{Arc, OnceLock};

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

/// Approximate frequency rank for lowercase ASCII bytes in terminal output (lower = rarer).
/// Used to pick the most selective byte for `memchr`/`memchr2` in ASCII case-insensitive search.
const fn ascii_byte_rank(byte: u8) -> u8 {
    match byte {
        b' ' => 255,
        b'e' => 240,
        b't' => 230,
        b'a' => 225,
        b'o' => 220,
        b'i' => 215,
        b'n' => 210,
        b's' => 205,
        b'r' => 200,
        b'0' => 195,
        b'/' => 192,
        b'.' => 191,
        b'h' => 190,
        b'-' => 189,
        b'1' => 188,
        b'_' => 187,
        b':' => 186,
        b'l' => 185,
        b'd' => 180,
        b'2' => 178,
        b'c' => 175,
        b'u' => 170,
        b'3' => 168,
        b'm' => 165,
        b'=' => 164,
        b',' => 163,
        b'4' => 162,
        b'p' => 160,
        b'5' => 158,
        b'(' | b')' => 156,
        b'f' => 155,
        b'6' => 152,
        b'g' => 150,
        b'7' => 148,
        b'w' => 145,
        b'8' => 144,
        b'9' => 142,
        b'y' => 140,
        b'b' => 135,
        b'v' => 125,
        b'k' => 115,
        b'x' => 95,
        b'j' => 85,
        b'q' => 75,
        b'z' => 70,
        _ => 40,
    }
}

#[inline]
fn is_ascii_word(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

#[inline]
fn ascii_word_boundaries(
    haystack: &[u8],
    start: usize,
    end: usize,
    first_is_word: bool,
    last_is_word: bool,
) -> bool {
    let left_is_word =
        start.checked_sub(1).and_then(|i| haystack.get(i)).is_some_and(|&b| is_ascii_word(b));
    if left_is_word == first_is_word {
        return false;
    }
    let right_is_word = haystack.get(end).is_some_and(|&b| is_ascii_word(b));
    last_is_word != right_is_word
}

/// SIMD fast-path engine for plain literal queries (`!regex`).
#[derive(Debug, Clone)]
enum LiteralFastPath {
    /// Case-sensitive literal substring search via SIMD `memmem`.
    /// When `whole_word` is false, valid for all UTF-8 haystacks; when `whole_word` is true,
    /// valid only for ASCII haystacks (non-ASCII falls back to `Regex` for Unicode `\w`).
    CaseSensitive {
        finder: Box<memmem::Finder<'static>>,
        whole_word: bool,
        first_is_word: bool,
        last_is_word: bool,
    },
    /// Case-insensitive ASCII literal search.
    ///
    /// When `utf8_safe` is true (`!whole_word` and the needle contains neither `k` nor `s`, the
    /// only ASCII letters with non-ASCII Unicode simple case-folding partners `U+212A` and
    /// `U+017F`), this fast path is valid for arbitrary UTF-8 haystacks (including box-drawing
    /// characters, spinners, CJK, and emoji). Otherwise it is used for ASCII haystacks and
    /// non-ASCII haystacks fall back to `Matcher::regex`.
    AsciiCaseInsensitive {
        needle_lower: Box<[u8]>,
        rare_idx: usize,
        rare_lower: u8,
        rare_upper: u8,
        check_idx: usize,
        check_lower: u8,
        utf8_safe: bool,
        whole_word: bool,
        first_is_word: bool,
        last_is_word: bool,
    },
}

/// Regex engine backing `Matcher`: eagerly compiled when `options.regex` is true (or when a
/// literal query is large enough to test `REGEX_SIZE_LIMIT`), lazily compiled on first fallback
/// for ordinary literal queries so `Matcher::new` pays zero regex compilation cost per keystroke.
#[derive(Debug, Clone)]
enum RegexEngine {
    Eager(Regex),
    Lazy { query: Box<str>, options: FindOptions, compiled: Arc<OnceLock<Option<Regex>>> },
}

impl RegexEngine {
    #[inline]
    fn get(&self) -> Option<&Regex> {
        match self {
            Self::Eager(re) => Some(re),
            Self::Lazy { query, options, compiled } => {
                compiled.get_or_init(|| compile_regex(query, *options).ok()).as_ref()
            }
        }
    }
}

/// A compiled query.
#[derive(Debug, Clone)]
pub struct Matcher {
    regex: RegexEngine,
    literal: Option<LiteralFastPath>,
}

/// Bounds a pathological pattern's compiled size, so a pasted regex cannot take the daemon's
/// memory (the `regex` crate's default is 10 MiB; a find needs far less).
const REGEX_SIZE_LIMIT: usize = 2 << 20;

/// Literal queries up to this byte length always fit well inside `REGEX_SIZE_LIMIT`, so regex
/// compilation can be deferred until a non-ASCII haystack actually needs the fallback.
const LAZY_LITERAL_MAX_BYTES: usize = 4096;

fn compile_regex(query: &str, options: FindOptions) -> Result<Regex, FindError> {
    let body = if options.regex { query.to_owned() } else { regex::escape(query) };
    let pattern = if options.whole_word { format!(r"\b(?:{body})\b") } else { body };
    RegexBuilder::new(&pattern)
        .case_insensitive(!options.case_sensitive)
        .size_limit(REGEX_SIZE_LIMIT)
        .build()
        .map_err(|err| FindError::InvalidPattern(err.to_string()))
}

fn select_rare_and_check(needle_lower: &[u8]) -> (usize, usize) {
    let mut rare_idx = 0usize;
    let mut rare_rank = u8::MAX;
    for (i, &b) in needle_lower.iter().enumerate() {
        let r = ascii_byte_rank(b);
        if r < rare_rank {
            rare_rank = r;
            rare_idx = i;
        }
    }
    let mut check_idx = rare_idx;
    let mut check_rank = u8::MAX;
    for (i, &b) in needle_lower.iter().enumerate() {
        if i == rare_idx {
            continue;
        }
        let r = ascii_byte_rank(b);
        if r < check_rank {
            check_rank = r;
            check_idx = i;
        }
    }
    (rare_idx, check_idx)
}

impl Matcher {
    /// Compiles `query`. `Ok(None)` for an empty query, which matches nothing.
    pub fn new(query: &str, options: FindOptions) -> Result<Option<Self>, FindError> {
        if query.is_empty() {
            return Ok(None);
        }
        let literal = if !options.regex {
            let bytes = query.as_bytes();
            let first_is_word = bytes.first().is_some_and(|&b| is_ascii_word(b));
            let last_is_word = bytes.last().is_some_and(|&b| is_ascii_word(b));
            if options.case_sensitive
                || (query.is_ascii() && !bytes.iter().any(u8::is_ascii_alphabetic))
            {
                // ASCII strings without letters (digits, paths, punctuation) have no Unicode
                // case-folding equivalents, so case-insensitive search is identical to SIMD
                // `memmem` even on non-ASCII UTF-8 haystacks.
                if !options.whole_word || query.is_ascii() {
                    Some(LiteralFastPath::CaseSensitive {
                        finder: Box::new(memmem::Finder::new(bytes).into_owned()),
                        whole_word: options.whole_word,
                        first_is_word,
                        last_is_word,
                    })
                } else {
                    None
                }
            } else if query.is_ascii() {
                let needle_lower: Box<[u8]> =
                    query.bytes().map(|b| b.to_ascii_lowercase()).collect();
                let utf8_safe =
                    !options.whole_word && !needle_lower.iter().any(|&b| matches!(b, b'k' | b's'));
                let (rare_idx, check_idx) = select_rare_and_check(&needle_lower);
                needle_lower.get(rare_idx).copied().map(|rare_lower| {
                    let check_lower = needle_lower.get(check_idx).copied().unwrap_or(rare_lower);
                    LiteralFastPath::AsciiCaseInsensitive {
                        rare_idx,
                        rare_lower,
                        rare_upper: rare_lower.to_ascii_uppercase(),
                        check_idx,
                        check_lower,
                        needle_lower,
                        utf8_safe,
                        whole_word: options.whole_word,
                        first_is_word,
                        last_is_word,
                    }
                })
            } else {
                None
            }
        } else {
            None
        };
        let regex = if !options.regex && literal.is_some() && query.len() <= LAZY_LITERAL_MAX_BYTES
        {
            RegexEngine::Lazy { query: query.into(), options, compiled: Arc::new(OnceLock::new()) }
        } else {
            RegexEngine::Eager(compile_regex(query, options)?)
        };
        Ok(Some(Self { regex, literal }))
    }

    /// True when the literal engine handles all UTF-8 haystacks without needing an ASCII check.
    #[inline]
    pub(crate) fn is_utf8_agnostic_literal(&self) -> bool {
        matches!(
            self.literal,
            Some(
                LiteralFastPath::CaseSensitive { whole_word: false, .. }
                    | LiteralFastPath::AsciiCaseInsensitive { utf8_safe: true, .. }
            )
        )
    }

    /// The byte ranges of every non-empty match in `text`, left to right. A pattern that can
    /// match the empty string (`a*`) reports only its non-empty matches, so a find never counts
    /// a highlight with nothing in it.
    pub fn ranges<'t>(&'t self, text: &'t str) -> impl Iterator<Item = (usize, usize)> + 't {
        self.ranges_with_ascii(text, None)
    }

    /// Same as [`Self::ranges`] when the caller already knows whether `text` is pure ASCII,
    /// avoiding redundant full-line `is_ascii()` scans.
    #[inline]
    pub(crate) fn ranges_known_ascii<'t>(
        &'t self,
        text: &'t str,
        known_ascii: bool,
    ) -> impl Iterator<Item = (usize, usize)> + 't {
        self.ranges_with_ascii(text, Some(known_ascii))
    }

    #[inline]
    fn ranges_with_ascii<'t>(
        &'t self,
        text: &'t str,
        known_ascii: Option<bool>,
    ) -> MatchIter<'t, 't> {
        match &self.literal {
            Some(LiteralFastPath::CaseSensitive { finder, whole_word: false, .. }) => {
                MatchIter::CaseSensitive {
                    haystack: text.as_bytes(),
                    finder,
                    whole_word: false,
                    first_is_word: false,
                    last_is_word: false,
                    pos: 0,
                }
            }
            Some(LiteralFastPath::CaseSensitive {
                finder,
                whole_word: true,
                first_is_word,
                last_is_word,
            }) if known_ascii.unwrap_or_else(|| text.is_ascii()) => MatchIter::CaseSensitive {
                haystack: text.as_bytes(),
                finder,
                whole_word: true,
                first_is_word: *first_is_word,
                last_is_word: *last_is_word,
                pos: 0,
            },
            Some(LiteralFastPath::AsciiCaseInsensitive {
                needle_lower,
                rare_idx,
                rare_lower,
                rare_upper,
                check_idx,
                check_lower,
                utf8_safe,
                whole_word,
                first_is_word,
                last_is_word,
            }) if *utf8_safe || known_ascii.unwrap_or_else(|| text.is_ascii()) => {
                MatchIter::AsciiCaseInsensitive {
                    haystack: text.as_bytes(),
                    needle_lower,
                    rare_idx: *rare_idx,
                    rare_lower: *rare_lower,
                    rare_upper: *rare_upper,
                    check_idx: *check_idx,
                    check_lower: *check_lower,
                    whole_word: *whole_word,
                    first_is_word: *first_is_word,
                    last_is_word: *last_is_word,
                    pos: 0,
                }
            }
            _ => match self.regex.get() {
                Some(re) => MatchIter::Regex(re.find_iter(text)),
                None => MatchIter::Empty,
            },
        }
    }
}

enum MatchIter<'m, 't> {
    CaseSensitive {
        haystack: &'t [u8],
        finder: &'m memmem::Finder<'static>,
        whole_word: bool,
        first_is_word: bool,
        last_is_word: bool,
        pos: usize,
    },
    AsciiCaseInsensitive {
        haystack: &'t [u8],
        needle_lower: &'m [u8],
        rare_idx: usize,
        rare_lower: u8,
        rare_upper: u8,
        check_idx: usize,
        check_lower: u8,
        whole_word: bool,
        first_is_word: bool,
        last_is_word: bool,
        pos: usize,
    },
    Regex(regex::Matches<'m, 't>),
    Empty,
}

impl Iterator for MatchIter<'_, '_> {
    type Item = (usize, usize);

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::CaseSensitive {
                haystack,
                finder,
                whole_word,
                first_is_word,
                last_is_word,
                pos,
            } => {
                let needle_len = finder.needle().len();
                while let Some(rest) = haystack.get(*pos..) {
                    let rel = finder.find(rest)?;
                    let start = pos.saturating_add(rel);
                    let end = start.saturating_add(needle_len);
                    if !*whole_word
                        || ascii_word_boundaries(
                            haystack,
                            start,
                            end,
                            *first_is_word,
                            *last_is_word,
                        )
                    {
                        *pos = end;
                        return Some((start, end));
                    }
                    *pos = start.saturating_add(1);
                }
                None
            }
            Self::AsciiCaseInsensitive {
                haystack,
                needle_lower,
                rare_idx,
                rare_lower,
                rare_upper,
                check_idx,
                check_lower,
                whole_word,
                first_is_word,
                last_is_word,
                pos,
            } => {
                let needle_len = needle_lower.len();
                let tail_after_rare = needle_len.saturating_sub(1).saturating_sub(*rare_idx);
                let win_end = haystack.len().checked_sub(tail_after_rare)?;
                while pos.saturating_add(needle_len) <= haystack.len() {
                    let win_start = pos.saturating_add(*rare_idx);
                    let search = haystack.get(win_start..win_end)?;
                    let rel = if rare_lower == rare_upper {
                        memchr::memchr(*rare_lower, search)?
                    } else {
                        memchr::memchr2(*rare_lower, *rare_upper, search)?
                    };
                    let start = pos.saturating_add(rel);
                    let end = start.saturating_add(needle_len);
                    let matched = if needle_len == 1 {
                        true
                    } else {
                        haystack
                            .get(start.saturating_add(*check_idx))
                            .is_some_and(|b| b.to_ascii_lowercase() == *check_lower)
                            && haystack
                                .get(start..end)
                                .is_some_and(|slice| slice.eq_ignore_ascii_case(needle_lower))
                    };
                    if matched
                        && (!*whole_word
                            || ascii_word_boundaries(
                                haystack,
                                start,
                                end,
                                *first_is_word,
                                *last_is_word,
                            ))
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
            Self::Empty => None,
        }
    }
}
