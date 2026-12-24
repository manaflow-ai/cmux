//! Search All Windows' corpus: every tab's title and text, searched once per keystroke.
//!
//! The macOS window (`GlobalSearchCorpus.hits`) used to walk every line of every tab on each key:
//! 50 agent tabs hold up to 1.2M lines (4,000 terminal rows plus 20,000 transcript lines each),
//! so each key cost a full pass whatever was typed before. Here each text is stored once as packed
//! lowercased UTF-8 (one buffer, one end offset per line) and searched with `memchr::memmem`. The
//! corpus keeps, per tab, the lines the previous query could still reach. A query that extends it
//! (every previous word is part of a new word) tests only those lines, so the work of a key
//! follows the matches left, not the corpus. A read landing (`apply`) drops only its own tab's
//! lines. RFD 0199 section 9.
//!
//! The answer is the one the Swift scan gave: a tab matches when every word is in its title or
//! in one line of its text (the words its title lacks, or every word when its title has them
//! all). Tabs whose title holds every word come first, then the others in source order, at most
//! `limit`. `tests/global_search.rs` checks every narrowed answer against that scan.

use memchr::memmem;
use std::borrow::Cow;

/// One text of a tab (a transcript, a terminal's history), lowercased, one line after another.
#[derive(Debug, Default, Clone)]
pub struct Text {
    /// Every line, lowercased, each followed by `\n` (a query word never holds whitespace, so no
    /// match spans two lines).
    bytes: Vec<u8>,
    /// Where each line ends in `bytes` (its `\n`).
    ends: Vec<usize>,
}

#[inline]
fn push_lowercase_bytes(out: &mut Vec<u8>, text: &str) {
    if text.is_ascii() {
        let start = out.len();
        out.extend_from_slice(text.as_bytes());
        if let Some(slice) = out.get_mut(start..) {
            slice.make_ascii_lowercase();
        }
    } else {
        out.extend_from_slice(text.to_lowercase().as_bytes());
    }
}

impl Text {
    pub fn new<S: AsRef<str>>(lines: &[S]) -> Self {
        let capacity: usize = lines.iter().map(|line| line.as_ref().len().saturating_add(1)).sum();
        let mut bytes = Vec::with_capacity(capacity);
        let mut ends = Vec::with_capacity(lines.len());
        for line in lines {
            push_lowercase_bytes(&mut bytes, line.as_ref());
            ends.push(bytes.len());
            bytes.push(b'\n');
        }
        Self { bytes, ends }
    }

    pub fn len(&self) -> usize {
        self.ends.len()
    }

    pub fn is_empty(&self) -> bool {
        self.ends.is_empty()
    }

    fn line(&self, index: usize) -> &[u8] {
        let start = index
            .checked_sub(1)
            .and_then(|previous| self.ends.get(previous))
            .map_or(0, |end| end.saturating_add(1));
        let end = self.ends.get(index).copied().unwrap_or(start);
        self.bytes.get(start..end).unwrap_or_default()
    }

    /// The lines holding every finder in `finders`, oldest first: drives the SIMD pass with the
    /// longest needle (fewest false hits, preserving left-to-right order on ties), resumes after
    /// each matched line, and jumps over wide gaps in `ends` via `partition_point`.
    fn lines_with_finders(&self, finders: &[&memmem::Finder<'_>]) -> Vec<usize> {
        let Some(&first_candidate) = finders.first() else {
            return Vec::new();
        };
        let mut best_pos = 0usize;
        let mut first = first_candidate;
        for (pos, &finder) in finders.iter().enumerate().skip(1) {
            if finder.needle().len() > first.needle().len() {
                best_pos = pos;
                first = finder;
            }
        }
        let mut rest_buf: smallvec::SmallVec<[&memmem::Finder<'_>; 8]> =
            smallvec::SmallVec::with_capacity(finders.len().saturating_sub(1));
        for (pos, &finder) in finders.iter().enumerate() {
            if pos != best_pos {
                rest_buf.push(finder);
            }
        }
        let rest = rest_buf.as_slice();
        let mut found: Vec<usize> = Vec::new();
        let mut from = 0usize;
        let mut index = 0usize;
        while let Some(at) = self
            .bytes
            .get(from..)
            .and_then(|tail| first.find(tail))
            .map(|at| at.saturating_add(from))
        {
            if self.ends.get(index.saturating_add(8)).is_some_and(|&end| end < at) {
                if let Some(tail) = self.ends.get(index..) {
                    index = index.saturating_add(tail.partition_point(|&end| end < at));
                }
            } else {
                while self.ends.get(index).is_some_and(|&end| end < at) {
                    index = index.saturating_add(1);
                }
            }
            if rest.is_empty() || {
                let line = self.line(index);
                rest.iter().all(|word| word.find(line).is_some())
            } {
                found.push(index);
            }
            let Some(&end) = self.ends.get(index) else { break };
            from = end.saturating_add(1);
            index = index.saturating_add(1);
        }
        found
    }

    /// The ones of `lines` that hold every one of `words`.
    fn keep(&self, lines: &[usize], words: &[&memmem::Finder<'_>]) -> Vec<usize> {
        lines
            .iter()
            .copied()
            .filter(|&line| {
                let line = self.line(line);
                words.iter().all(|word| word.find(line).is_some())
            })
            .collect()
    }

    /// A reach worth keeping: a list of at most a quarter of the lines. Past that, one pass over
    /// the buffer costs less than a find per listed line, so the next key scans the text whole.
    fn sparse(&self, lines: &[usize]) -> bool {
        lines.len() <= self.len() / 4
    }
}

/// One tab.
#[derive(Debug, Default, Clone)]
struct Document {
    title: Vec<u8>,
    texts: Vec<Text>,
}

/// One tab's match.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Hit {
    /// The tab's place in the corpus.
    pub document: usize,
    /// The text and line of the newest line with the query's words (texts in order, newest
    /// line first), none when the title alone matched.
    pub text: Option<usize>,
    pub line: Option<usize>,
    /// Matching lines in all of the tab's text.
    pub count: usize,
    pub title_matched: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    pub hits: Vec<Hit>,
    /// More tabs matched than `limit`.
    pub limited: bool,
    /// Lines this query tested (the narrowing's work).
    pub lines_scanned: u64,
}

/// The lines the previous query could still reach: per tab, per text, the lines that hold
/// every word of it the tab's title lacks. A line that matches a query extending it is one of
/// them.
#[derive(Debug, Default)]
struct Narrowing {
    words: Vec<String>,
    /// Per tab (`None`: a read landed since), per text (`None`: scan it whole, its reach was
    /// most of it).
    reach: Vec<Option<Vec<Option<Vec<usize>>>>>,
}

/// What Search All Windows looks through, with the previous query's reach.
#[derive(Debug, Default)]
pub struct Corpus {
    documents: Vec<Document>,
    narrowing: Narrowing,
}

/// The query's words: lowercased, split at whitespace.
pub fn words(query: &str) -> Vec<String> {
    if query.is_ascii() {
        query.split_ascii_whitespace().map(str::to_ascii_lowercase).collect()
    } else {
        query.to_lowercase().split_whitespace().map(str::to_owned).collect()
    }
}

fn extends(previous: &[String], words: &[String]) -> bool {
    !previous.is_empty()
        && previous.iter().all(|old| words.iter().any(|new| new.contains(old.as_str())))
}

impl Corpus {
    /// Every tab with its title and no text yet.
    pub fn new<S: AsRef<str>>(titles: &[S]) -> Self {
        let documents = titles
            .iter()
            .map(|title| {
                let raw = title.as_ref();
                let mut lowered = Vec::with_capacity(raw.len());
                push_lowercase_bytes(&mut lowered, raw);
                Document { title: lowered, texts: Vec::new() }
            })
            .collect();
        Self { documents, narrowing: Narrowing::default() }
    }

    pub fn len(&self) -> usize {
        self.documents.len()
    }

    pub fn is_empty(&self) -> bool {
        self.documents.is_empty()
    }

    /// Puts tab `document`'s texts in place (transcript first, as the Swift read orders them).
    /// False when there is no such tab.
    pub fn apply(&mut self, document: usize, texts: Vec<Text>) -> bool {
        let Some(slot) = self.documents.get_mut(document) else { return false };
        slot.texts = texts;
        if let Some(reach) = self.narrowing.reach.get_mut(document) {
            *reach = None;
        }
        true
    }

    /// The tabs matching every word, at most `limit`.
    pub fn hits(&mut self, words: &[String], limit: usize) -> Answer {
        if words.is_empty() {
            self.narrowing = Narrowing::default();
            return Answer { hits: Vec::new(), limited: false, lines_scanned: 0 };
        }
        let narrows = extends(&self.narrowing.words, words);
        let finders: Vec<memmem::Finder<'_>> =
            words.iter().map(|word| memmem::Finder::new(word.as_bytes())).collect();
        let all_finder_refs: Vec<&memmem::Finder<'_>> = finders.iter().collect();
        let mut lacking: Vec<&memmem::Finder<'_>> = Vec::with_capacity(finders.len());
        let mut scanned: u64 = 0;
        let mut titled = Vec::new();
        let mut others = Vec::new();
        let mut reach = Vec::with_capacity(self.documents.len());
        for (index, document) in self.documents.iter().enumerate() {
            lacking.clear();
            for finder in &finders {
                if finder.find(&document.title).is_none() {
                    lacking.push(finder);
                }
            }
            let title_matched = lacking.is_empty();
            let previous = if narrows {
                self.narrowing.reach.get(index).and_then(Option::as_ref)
            } else {
                None
            };
            let mut doc_reach = Vec::with_capacity(document.texts.len());
            let mut count = 0usize;
            let mut best = None;
            for (text_index, text) in document.texts.iter().enumerate() {
                let prior = previous
                    .and_then(|texts| texts.get(text_index))
                    .and_then(Option::as_ref)
                    .filter(|lines| text.sparse(lines));
                // `None`: the title holds every word, so every line is in reach.
                let lines = match (prior, lacking.is_empty()) {
                    (Some(lines), _) => {
                        scanned = scanned.saturating_add(lines.len() as u64);
                        Some(text.keep(lines, &lacking))
                    }
                    (None, false) => {
                        scanned = scanned.saturating_add(text.len() as u64);
                        Some(text.lines_with_finders(&lacking))
                    }
                    (None, true) => None,
                };
                // The title holds every word: the lines that count hold every word too.
                let matched: Cow<'_, [usize]> = match (&lines, title_matched) {
                    (Some(lines), false) => Cow::Borrowed(lines),
                    (Some(lines), true) => {
                        scanned = scanned.saturating_add(lines.len() as u64);
                        Cow::Owned(text.keep(lines, &all_finder_refs))
                    }
                    (None, _) => {
                        scanned = scanned.saturating_add(text.len() as u64);
                        Cow::Owned(text.lines_with_finders(&all_finder_refs))
                    }
                };
                count = count.saturating_add(matched.len());
                if best.is_none() {
                    best = matched.last().map(|&line| (text_index, line));
                }
                doc_reach.push(lines.filter(|lines| text.sparse(lines)));
            }
            let hit = Hit {
                document: index,
                text: best.map(|b| b.0),
                line: best.map(|b| b.1),
                count,
                title_matched,
            };
            if title_matched {
                titled.push(hit);
            } else if best.is_some() {
                others.push(hit);
            }
            reach.push(Some(doc_reach));
        }
        self.narrowing = Narrowing { words: words.to_vec(), reach };
        titled.extend(others);
        let limited = titled.len() > limit;
        titled.truncate(limit);
        Answer { hits: titled, limited, lines_scanned: scanned }
    }
}
