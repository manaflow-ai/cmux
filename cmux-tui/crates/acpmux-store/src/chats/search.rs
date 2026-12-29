//! What `_acpmux/chats_search` looks for in a chat's turns (HQ#5333): every word of the query,
//! in any case and order, within one prompt or one answer. The hit is the chat's newest such
//! message, with a snippet of the text around the first word.

use cmux_chat_index::transcript::Turn;
use serde_json::{Value, json};

/// A query longer than this many characters is refused.
pub const MAX_QUERY: usize = 256;
/// A snippet holds at most this many characters of the message (plus an ellipsis on each side).
pub const SNIPPET: usize = 160;
/// How many of the snippet's characters come before the first word, when the text has them.
const BEFORE: usize = 48;

/// The words of a query, lowercased, each once.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Needle {
    words: Vec<String>,
}

impl Needle {
    /// The query's words; an error for a query with none or one past [`MAX_QUERY`].
    pub fn parse(query: &str) -> Result<Self, String> {
        if query.chars().count() > MAX_QUERY {
            return Err(format!("query is longer than {MAX_QUERY} characters"));
        }
        let mut words: Vec<String> = Vec::new();
        for word in query.split_whitespace().map(fold) {
            if !words.contains(&word) {
                words.push(word);
            }
        }
        Self::of_words(words)
    }

    /// The plain words of a query with operators (`terms.rs`, a quoted phrase one word, already
    /// lowercased); an error for none or for more than [`MAX_QUERY`] characters in all.
    pub fn of_words(words: Vec<String>) -> Result<Self, String> {
        let words: Vec<String> = words.iter().map(|word| fold(word)).collect();
        if words.iter().map(|word| word.chars().count()).sum::<usize>() > MAX_QUERY {
            return Err(format!("query is longer than {MAX_QUERY} characters"));
        }
        if words.is_empty() {
            return Err("query has no words; list chats with _acpmux/chats".to_owned());
        }
        Ok(Self { words })
    }

    /// The character index in `text` where the first of the words starts, when `text` holds
    /// them all; None otherwise.
    pub fn find(&self, text: &str) -> Option<usize> {
        // The character map is built only for a text that holds every word.
        if !self.holds_all(text, false) {
            return None;
        }
        let folded = Folded::new(text);
        let mut first: Option<usize> = None;
        for word in &self.words {
            let at = folded.find(word)?;
            first = Some(first.map_or(at, |f| f.min(at)));
        }
        first
    }

    /// False when `flatten(text)` cannot hold every word, read without the copies [`Needle::find`]
    /// makes (the flattened text, its folding and a character index per byte, about 10 bytes
    /// written per byte read). A search over many messages calls it first and pays for those
    /// copies only on a message that may match. A host-wide search of 114 chats here (2026-11-27)
    /// spent its 1.5 s building them for messages that matched nothing.
    ///
    /// Exact for a word with no whitespace, which is every word [`Needle::parse`] makes: folding
    /// is per character and never turns whitespace into a non-space or back, and `flatten` only
    /// joins whitespace runs, so such a word is in the folded flattened text iff it is in the
    /// folded text. A word holding whitespace (a quoted phrase, `terms.rs`) is left to `find`.
    pub fn may_match(&self, text: &str) -> bool {
        self.holds_all(text, true)
    }

    /// Whether the folded `text` holds every word; a word holding whitespace passes when
    /// `spaced_pass`.
    fn holds_all(&self, text: &str, spaced_pass: bool) -> bool {
        let folded: std::borrow::Cow<'_, str> = if text.is_ascii() {
            if text.bytes().any(|b| b.is_ascii_uppercase()) {
                text.to_ascii_lowercase().into()
            } else {
                text.into()
            }
        } else {
            text.chars().flat_map(fold_char).collect::<String>().into()
        };
        self.words.iter().all(|word| {
            (spaced_pass && word.contains(char::is_whitespace)) || folded.contains(word.as_str())
        })
    }

    /// The query's words, lowercased.
    pub fn words(&self) -> &[String] {
        &self.words
    }

    /// The character indexes in `text` of every character that is part of one of the words, in
    /// order: what a row draws emphasized (the palette's highlight positions count characters).
    pub fn highlights(&self, text: &str) -> Vec<usize> {
        let folded = Folded::new(text);
        let mut at = Vec::new();
        for word in &self.words {
            for (start, matched) in folded.text.match_indices(word.as_str()) {
                let bytes = folded
                    .origin
                    .get(start..start.saturating_add(matched.len()))
                    .unwrap_or_default();
                at.extend_from_slice(bytes);
            }
        }
        at.sort_unstable();
        at.dedup();
        at
    }
}

/// `word` folded as [`Folded`] folds the text it is looked for in.
fn fold(word: &str) -> String {
    word.chars().flat_map(fold_char).collect()
}

/// A character's lowercase, with a final sigma (`ς`) as `σ`: `Σ` lowers to `σ` alone and to `ς`
/// at a word's end (`str::to_lowercase`), so `ΟΣ`, `ος` and `οσ` all find each other.
fn fold_char(c: char) -> impl Iterator<Item = char> {
    c.to_lowercase().map(|lower| if lower == 'ς' { 'σ' } else { lower })
}

/// `text` lowercased, with the character index in `text` of each of its bytes, since lowercasing
/// may change a character's length.
struct Folded {
    text: String,
    origin: Vec<usize>,
}

impl Folded {
    fn new(text: &str) -> Self {
        let mut folded = String::with_capacity(text.len());
        let mut origin = Vec::with_capacity(text.len());
        for (i, c) in text.chars().enumerate() {
            for lower in fold_char(c) {
                folded.push(lower);
                origin.extend(std::iter::repeat_n(i, lower.len_utf8()));
            }
        }
        Self { text: folded, origin }
    }

    fn find(&self, word: &str) -> Option<usize> {
        self.text.find(word).and_then(|at| self.origin.get(at).copied())
    }
}

/// A chat's newest message that holds every word.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hit {
    /// The turn's index in the chat's turns, oldest first (`_acpmux/chat_transcript`'s `turns`).
    pub turn: usize,
    /// `prompt` or `answer`.
    pub role: &'static str,
    pub snippet: String,
    /// How many of the chat's prompts and answers hold every word.
    pub matches: usize,
}

impl Hit {
    pub fn to_value(&self, chat: Value) -> Value {
        json!({
            "chat": chat,
            "turn": self.turn,
            "role": self.role,
            "snippet": self.snippet,
            "matches": self.matches,
        })
    }
}

/// The newest message of `turns` that holds every word of `needle`.
pub fn find(needle: &Needle, turns: &[Turn]) -> Option<Hit> {
    let mut hit: Option<Hit> = None;
    let mut matches = 0_usize;
    for (turn, t) in turns.iter().enumerate() {
        for (role, text) in [("prompt", &t.prompt), ("answer", &t.answer)] {
            if !needle.may_match(text) {
                continue;
            }
            let flat = flatten(text);
            let Some(at) = needle.find(&flat) else { continue };
            matches = matches.saturating_add(1);
            // A later message is newer: the last one found is the hit.
            hit = Some(Hit { turn, role, snippet: snippet(&flat, at), matches: 0 });
        }
    }
    hit.map(|hit| Hit { matches, ..hit })
}

/// `text` with every run of whitespace one space.
pub fn flatten(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// At most [`SNIPPET`] characters of `text` around character `at`, with an ellipsis on a side
/// where text was left out.
pub fn snippet(text: &str, at: usize) -> String {
    snippet_around(text, at, BEFORE, SNIPPET)
}

/// At most `size` characters of `text` around character `at`, `before` of them before it when
/// the text has them, with an ellipsis on a side where text was left out.
pub fn snippet_around(text: &str, at: usize, before: usize, size: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    let len = chars.len();
    let mut start = at.saturating_sub(before);
    let end = len.min(start.saturating_add(size));
    // Near the end, the snippet holds more of what comes before.
    start = start.min(end.saturating_sub(size));
    let mut out = String::new();
    if start > 0 {
        out.push('…');
    }
    out.extend(chars.get(start..end).unwrap_or_default());
    if end < len {
        out.push('…');
    }
    out
}

#[cfg(test)]
#[path = "search_tests.rs"]
mod tests;
