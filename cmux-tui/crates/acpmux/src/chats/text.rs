//! What was said in every chat, held for the chats page's search (`_acpmux/chats_window` with
//! `content: true`; dealbreakers D4): a person finds a chat by a word from its prompts or answers,
//! not only by its title, within a keystroke.
//!
//! `_acpmux/chats_search` reads each chat's transcript per query: seconds over a large history.
//! This index reads each chat's turns once, with the reader `_acpmux/chat_transcript` uses
//! ([`super::transcript_turns`]), keeps their prompts and answers as one text per chat with where
//! each message starts, and reads a chat again only when the chat index says it changed (its
//! `updatedMs` or message count). A query is then one pass over text in memory (ASCII words
//! through a case-blind Aho-Corasick search, any other word as [`Needle::find`] reads it), and its
//! answer is kept until the text changes, so a window that recomputes for an activity change does
//! not search again. Words match as `_acpmux/chats_search`'s do: every word, any case and order,
//! within one message; the hit is the chat's newest such message.
//!
//! A Claude Code or Codex chat is followed (`follow.rs`): after its first read, a change reads only
//! the lines appended since and edits the chat's text from its newest turn on, so a change costs
//! the same in a 1 GB chat as in a small one.
//!
//! Bounded: a chat holds its newest messages up to [`CHAT_BYTES`], and the index holds chats
//! newest first up to [`TOTAL_BYTES`]; an older chat past that is not held, so its words do not
//! find it. One pass over [`TOTAL_BYTES`] stays within a keystroke (`search_bench` prints p95
//! over 2,000 chats).
//!
//! Kept current by one thread the chat service owns ([`super::ChatService::start`]): after the
//! daemon starts it fills the index newest chat first, telling windows every [`BATCH`] chats so
//! matches arrive as they are read, then reads the changed chats after each index change. It ends
//! when the service is dropped (the change channel closes). The text is user data, as the
//! transcripts it is read from: it is saved only to `chat-index/text-v3.data` and its metadata
//! `chat-index/text-v3.bin` (0600), at most every [`SAVE_EVERY`], so a restart does not read every
//! transcript again; chats turned off empty it.
//!
//! A save writes what changed, not every chat: the texts of the chats that changed are appended to
//! the texts file, then the metadata (where each held text is) is written whole. Rewriting every
//! chat's text at each save cost the NIGHTLY's daemon 79 MB per save at 9,539 chats (0.35 MB/s on
//! 2026-12-07, with a few chats changing). The texts file is written anew only when a chat whose
//! text is in it is gone (its text leaves the disk at once, also an older text of it or the text
//! of a chat let go of for room), or when the texts no doc holds outgrow the held ones. A chat gone
//! with no text in the file (one read empty, say) only rewrites the metadata.
//!
//! Served from the saved copy (`text_map.rs`): a chat's text read back, or just saved, is a range
//! of a read-only mapping of that file, not a heap copy, so the daemon's own memory does not hold
//! the text of chats that did not change (goal ram-baseline). A chat's text is copied to the heap
//! only when the chat changes, and served from the file again after the next save. An older
//! build's `chat-index/text-v2.bin` or `chat-index/text-v1.json` is read once, then removed after
//! the first save.
//!
//! At the bound a pass costs what it does below it: an older chat let go of to make room is not a
//! reason to write the saved copy (only a chat gone from the chat index is: its text leaves the
//! disk at once), so the copy is rewritten at most every [`SAVE_EVERY`] however fast newer chats
//! grow; and the first chat past the bound is remembered with its size, so a pass does not read
//! its transcript again only to let it go once more. A save after chats were let go of logs how
//! many and their bytes.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use aho_corasick::{AhoCorasick, Input};
use cmux_chat_index::transcript::Turn;
use cmux_chat_index::{ChatEntry, IndexedChat};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::follow::{self, Follow};
use super::key_text;
use super::search::{Needle, flatten, snippet_around};

#[path = "text_map.rs"]
mod map;
use map::Text;

#[path = "text_held.rs"]
mod held;

/// The most text one chat holds: its newest messages up to this many bytes.
pub const CHAT_BYTES: usize = 256 * 1024;
/// The most text the index holds: chats newest first up to this many bytes.
pub const TOTAL_BYTES: usize = 128 * 1024 * 1024;
/// While filling, windows hear of new text after every this many chats read.
const BATCH: usize = 64;
/// The saved copy is written at most this often while chats change.
const SAVE_EVERY: Duration = Duration::from_secs(600);
/// A row's snippet: at most this many characters, this many of them before the first word.
const ROW_SNIPPET: usize = 96;
const ROW_BEFORE: usize = 24;
const SCHEMA: u32 = 2;
/// Schema 1's docs read as schema 2's: their turns are the transcript's, no message out of the window.
const SCHEMA_V1: u32 = 1;
/// The largest saved copy read back: the most text a run holds, with room for JSON's escapes.
/// A texts file holds at most this too: past it, it is written anew.
const SAVED_BYTES: u64 = 2 * TOTAL_BYTES as u64;
/// The metadata's schema (`text-v3.bin`): [`SCHEMA`]'s docs, their texts in a texts file.
const META_SCHEMA: u32 = 3;
/// Texts no doc holds any more may fill a texts file up to the held texts' bytes, or this many if
/// more, before it is written anew.
const DEAD_FLOOR: u64 = 8 * 1024 * 1024;

/// When a chat's text was read: the chat index's time and message count for it then.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Stamp {
    updated_ms: i64,
    messages: Option<u64>,
}

impl Stamp {
    fn of(entry: &ChatEntry) -> Self {
        Self { updated_ms: entry.updated_ms, messages: entry.message_count }
    }
}

/// What a pass did with one chat (`ChatText::visit`).
enum Visit {
    /// Held: its key, its text's bytes, and whether its text changed.
    Held { key: String, bytes: usize, changed: bool },
    /// Not held: unreadable, or a followed chat with no doc to edit.
    Skip,
    /// Past the bound: the pass ends here.
    Stop,
}

/// A transcript file's size and modified time (None: not there), what tells that it changed.
fn source_stamp(path: &std::path::Path) -> Option<(u64, std::time::SystemTime)> {
    let meta = std::fs::metadata(path).ok()?;
    Some((meta.len(), meta.modified().ok()?))
}

/// One message: where it starts in its chat's text, its turn (among every turn the chat's reader
/// numbered, [`Doc::first_turn`] the transcript's first), and whether it is the answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Message {
    start: u32,
    turn: u32,
    answer: bool,
}

/// One chat's text: its messages oldest first, each flattened (one space for every whitespace
/// run) and ended by a newline, so no word runs across two messages.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Doc {
    stamp: Stamp,
    text: Text,
    messages: Vec<Message>,
    /// The number of `_acpmux/chat_transcript`'s first turn: a message's turn there is its `turn`
    /// less this.
    #[serde(default)]
    first_turn: u32,
    /// Messages before this one are of turns out of the transcript's window: never found, and let
    /// go of when the text passes its bound ([`Doc::bound`]).
    #[serde(default)]
    live: u32,
    /// The text holds a letter that lowercases to ASCII (`İ`, the Kelvin sign): the ASCII
    /// case-blind pass would miss what `Needle` finds there, so this doc takes `Needle`'s.
    #[serde(skip)]
    folds_to_ascii: bool,
    /// The ASCII-lowercased byte trigrams of `text` (a superset: text let go of keeps its bits),
    /// so a query's pass skips a doc that cannot hold one of its words without reading its text.
    #[serde(skip)]
    trigrams: Trigrams,
}

impl Doc {
    #[cfg(test)]
    fn new(stamp: Stamp, turns: &[Turn]) -> Self {
        Self::of_turns(stamp, turns, 0)
    }

    /// The doc of `turns`, numbered from `first_turn`: their newest messages up to [`CHAT_BYTES`].
    fn of_turns(stamp: Stamp, turns: &[Turn], first_turn: u32) -> Self {
        let mut newest_first: Vec<(u32, bool, String)> = Vec::new();
        let mut bytes = 0_usize;
        'turns: for (turn, t) in turns.iter().enumerate().rev() {
            for (answer, text) in [(true, &t.answer), (false, &t.prompt)] {
                let flat = indexed(text);
                if flat.is_empty() {
                    continue;
                }
                bytes = bytes.saturating_add(flat.len() + 1);
                let turn = u32::try_from(turn).unwrap_or(u32::MAX).saturating_add(first_turn);
                if bytes > CHAT_BYTES {
                    // A newest message past the bound alone (a pasted log) keeps its newest
                    // text, so its chat is still found.
                    if newest_first.is_empty() {
                        let tail = newest_tail(&flat, CHAT_BYTES.saturating_sub(1)).to_owned();
                        bytes = tail.len().saturating_add(1);
                        newest_first.push((turn, answer, tail));
                    }
                    break 'turns;
                }
                newest_first.push((turn, answer, flat));
            }
        }
        let mut text = String::with_capacity(bytes);
        let mut messages = Vec::new();
        for (turn, answer, flat) in newest_first.into_iter().rev() {
            let start = u32::try_from(text.len()).unwrap_or(u32::MAX);
            messages.push(Message { start, turn, answer });
            text.push_str(&flat);
            text.push('\n');
        }
        let mut doc = Self {
            stamp,
            text: text.into(),
            messages,
            first_turn,
            live: 0,
            folds_to_ascii: false,
            trigrams: Trigrams::default(),
        };
        doc.read_folds();
        doc
    }

    /// The flags and the trigram set read off the whole text (a new or read back doc).
    fn read_folds(&mut self) {
        self.folds_to_ascii = folds_to_ascii(&self.text);
        self.trigrams = Trigrams::of(&self.text);
    }

    /// A transcript's index stamp may move when its metadata changes even though the searchable
    /// text did not. Such a stamp update must not make the saved copy rewrite every held chat.
    fn same_content(&self, other: &Self) -> bool {
        self.text == other.text
            && self.messages == other.messages
            && self.first_turn == other.first_turn
            && self.live == other.live
            && self.folds_to_ascii == other.folds_to_ascii
    }

    /// Turn `turn` and every one after it are replaced by `turns` (numbered from `turn`), the
    /// window starts at turn `first`, and the text is held to its bound. Costs what the replaced
    /// and added text does, not what the chat holds.
    fn edit(&mut self, turn: u32, turns: &[Turn], first: u32) {
        let cut = self.messages.partition_point(|m| m.turn < turn);
        // A text served from the saved copy is copied only when it changes.
        if let Some(m) = self.messages.get(cut) {
            self.text.to_mut().truncate(m.start as usize);
        }
        self.messages.truncate(cut);
        let appended = self.text.len();
        for (number, t) in (turn..).zip(turns) {
            for (answer, text) in [(false, &t.prompt), (true, &t.answer)] {
                let flat = indexed(text);
                if flat.is_empty() {
                    continue;
                }
                // A text that lost a folding letter keeps the flag: `Needle`'s pass finds all.
                self.folds_to_ascii = self.folds_to_ascii || folds_to_ascii(&flat);
                let start = u32::try_from(self.text.len()).unwrap_or(u32::MAX);
                self.messages.push(Message { start, turn: number, answer });
                let text = self.text.to_mut();
                text.push_str(&flat);
                text.push('\n');
            }
        }
        // The cut text keeps its bits (a superset only lets a doc through to its pass); the added
        // text adds its own, or the set is read again once the text outgrew it (doubling, so the
        // reads cost what the added text does over time).
        if self.trigrams.fits(self.text.len()) {
            self.trigrams
                .add(self.text.as_bytes().get(appended.saturating_sub(2)..).unwrap_or_default());
        } else {
            self.trigrams = Trigrams::of(&self.text);
        }
        self.first_turn = first;
        let live = self.messages.partition_point(|m| m.turn < first);
        self.live = u32::try_from(live).unwrap_or(u32::MAX);
        self.bound();
    }

    /// Past [`CHAT_BYTES`], lets go of the messages out of the window, then of the oldest others
    /// until the newest fit: the messages [`Self::of_turns`] keeps. Moves at most [`CHAT_BYTES`],
    /// however long the chat.
    fn bound(&mut self) {
        let len = self.text.len();
        if len <= CHAT_BYTES {
            return;
        }
        let fits = self.messages.partition_point(|m| len - m.start as usize > CHAT_BYTES);
        let mut keep = fits.max(self.live as usize);
        let mut cut = self.messages.get(keep).map_or(len, |m| m.start as usize);
        // The newest message past the bound alone keeps its newest text, as `of_turns` keeps it.
        if keep == self.messages.len() && self.messages.len() > self.live as usize {
            keep = self.messages.len().saturating_sub(1);
            cut = len.saturating_sub(newest_tail(&self.text, CHAT_BYTES).len());
        }
        self.text.to_mut().drain(..cut);
        self.messages.drain(..keep);
        let cut = u32::try_from(cut).unwrap_or(u32::MAX);
        if let Some(first) = self.messages.first_mut() {
            first.start = first.start.max(cut);
        }
        for message in &mut self.messages {
            message.start -= cut;
        }
        self.live = 0;
    }

    /// Where the window's first message starts.
    fn live_start(&self) -> usize {
        self.messages.get(self.live as usize).map_or(self.text.len(), |m| m.start as usize)
    }

    /// Whether a doc read back holds its bound and its messages start in its text, in order, each on
    /// a character boundary.
    fn is_sound(&self) -> bool {
        self.text.len() <= CHAT_BYTES
            && self.live as usize <= self.messages.len()
            && self.messages.iter().skip(self.live as usize).all(|m| m.turn >= self.first_turn)
            && self.messages.windows(2).all(|pair| matches!(pair, [a, b] if a.start < b.start))
            && self.messages.iter().all(|m| {
                self.text.is_char_boundary(m.start as usize) && (m.start as usize) < self.text.len()
            })
    }

    /// Message `i`'s byte range in `text`, its newline left out.
    fn bounds(&self, i: usize) -> (usize, usize) {
        let start = self.messages.get(i).map_or(self.text.len(), |m| m.start as usize);
        let end = self.messages.get(i + 1).map_or(self.text.len(), |m| m.start as usize);
        (start, end.saturating_sub(1).max(start))
    }

    fn message(&self, i: usize) -> &str {
        let (start, end) = self.bounds(i);
        self.text.get(start..end).unwrap_or_default()
    }

    /// Whether the text may hold `matcher`'s words: false only when the ASCII pass would find
    /// nothing, read off the trigram set without reading the text.
    fn may_hold(&self, matcher: &Matcher) -> bool {
        matcher.ascii.is_none() || self.folds_to_ascii || self.trigrams.may_hold(&matcher.trigrams)
    }

    /// The newest message that holds every word, and how many messages do.
    fn find(&self, needle: &Needle, matcher: &Matcher) -> Option<Matched> {
        self.scan(needle, matcher, false)
    }

    /// Whether some message holds every word: [`Doc::find`] that stops at its first hit, so a
    /// short common word costs one message, not every message holding it.
    fn holds(&self, needle: &Needle, matcher: &Matcher) -> bool {
        self.scan(needle, matcher, true).is_some()
    }

    /// [`Doc::find`]; with `first`, the oldest hit alone (its count 1).
    fn scan(&self, needle: &Needle, matcher: &Matcher, first: bool) -> Option<Matched> {
        let mut found: Option<Matched> = None;
        let mut hit = |i: usize| {
            let message = u32::try_from(i).unwrap_or(u32::MAX);
            let matches = found.map_or(0, |f| f.matches).saturating_add(1);
            found = Some(Matched { message, matches });
        };
        let ascii = matcher.ascii.as_deref().filter(|_| !self.folds_to_ascii);
        if !self.may_hold(matcher) {
            return None;
        }
        let Some((longest, rest)) = ascii.and_then(<[_]>::split_first) else {
            let mut held = (self.live as usize..self.messages.len())
                .filter(|&i| needle.find(self.message(i)).is_some());
            match first {
                true => held.next().into_iter().for_each(hit),
                false => held.for_each(hit),
            }
            return found;
        };
        let mut from = self.live_start();
        if from >= self.text.len() {
            return None;
        }
        while let Some(m) = longest.find(Input::new(self.text.as_str()).range(from..)) {
            let i = self
                .messages
                .partition_point(|msg| msg.start as usize <= m.start())
                .saturating_sub(1);
            let (start, end) = self.bounds(i);
            let text = self.text.get(start..end).unwrap_or_default();
            if rest.iter().all(|word| word.is_match(text)) {
                hit(i);
                if first {
                    break;
                }
            }
            // The next match is in a later message.
            from = end.max(m.end());
            if from >= self.text.len() {
                break;
            }
        }
        found
    }
}

/// Fewer held bytes than this are searched on the calling thread: below it, starting threads
/// costs about what the pass does.
const PAR_MIN_BYTES: usize = 4 * 1024 * 1024;
/// The most threads one pass takes.
const PAR_MAX_THREADS: usize = 8;
/// Docs a thread claims at a time: small enough that one thread left with the largest docs does
/// not hold the pass up, large enough that the shared counter is not contended.
const PAR_CHUNK: usize = 16;

/// `f` over every doc, on up to [`PAR_MAX_THREADS`] threads when they hold at least
/// [`PAR_MIN_BYTES`] of text: a query's first key reads all held text (up to [`TOTAL_BYTES`]),
/// one core's pass over which is most of a keystroke's time. Threads claim [`PAR_CHUNK`] docs
/// at a time, so a few large docs do not leave the rest idle. The order of the results is not
/// the docs' order (the caller collects them into a map).
fn par_filter_map<R: Send>(
    docs: &[(&String, &Arc<Doc>)],
    f: impl Fn(&(&String, &Arc<Doc>)) -> Option<R> + Sync,
) -> Vec<R> {
    let bytes: usize = docs.iter().map(|(_, doc)| doc.text.len()).sum();
    let threads = std::thread::available_parallelism()
        .map_or(1, std::num::NonZeroUsize::get)
        .min(PAR_MAX_THREADS)
        .min(docs.len().div_ceil(PAR_CHUNK));
    if threads <= 1 || bytes < PAR_MIN_BYTES {
        return docs.iter().filter_map(&f).collect();
    }
    let next = std::sync::atomic::AtomicUsize::new(0);
    let work = || {
        let mut out = Vec::new();
        loop {
            let from = next.fetch_add(PAR_CHUNK, std::sync::atomic::Ordering::Relaxed);
            let Some(chunk) = docs.get(from..(from + PAR_CHUNK).min(docs.len())) else {
                break;
            };
            if chunk.is_empty() {
                break;
            }
            out.extend(chunk.iter().filter_map(&f));
        }
        out
    };
    std::thread::scope(|scope| {
        let helpers: Vec<_> = (1..threads).map(|_| scope.spawn(work)).collect();
        let mut out = work();
        for helper in helpers {
            // A panicking `f` panics the caller, as the one-thread pass would.
            out.extend(helper.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic)));
        }
        out
    })
}

/// At most the last `max` bytes of `text`, cut on a character boundary.
/// The most of one message's raw text masked for the index: a pasted log past this is cut to its
/// newest bytes first, as the index keeps only its newest [`CHAT_BYTES`] anyway.
const MASK_RAW_BYTES: usize = 4 * CHAT_BYTES;

/// A message as the index holds it: every secret masked (`secret_scan::mask`, on the raw text,
/// so a label alone on its line still names the value below it), then flattened. The one way
/// text enters a doc, so `chat-index/text-v2.bin` never holds a credential a person pasted
/// (card d-08bd4815d1).
fn indexed(text: &str) -> String {
    let raw = if text.len() > MASK_RAW_BYTES { newest_tail(text, MASK_RAW_BYTES) } else { text };
    flatten(&crate::secret_scan::mask(raw))
}

fn newest_tail(text: &str, max: usize) -> &str {
    let start = (text.len().saturating_sub(max)..=text.len())
        .find(|&at| text.is_char_boundary(at))
        .unwrap_or(text.len());
    text.get(start..).unwrap_or_default()
}

/// Whether `text` holds a letter that lowercases to ASCII (`İ`, the Kelvin sign).
fn folds_to_ascii(text: &str) -> bool {
    !text.is_ascii()
        && text.chars().any(|c| !c.is_ascii() && c.to_lowercase().any(|l| l.is_ascii()))
}

/// The words of a query as one pass looks for them: when every word is ASCII, one case-blind
/// searcher per word, longest first (the rarest likely, so the first pass stops least).
struct Matcher {
    ascii: Option<Vec<AhoCorasick>>,
    /// Every trigram of every ASCII word ([`Trigrams::keys`]; a shorter word's one or two bytes):
    /// a doc missing one holds no hit.
    trigrams: Vec<u32>,
}

impl Matcher {
    fn new(needle: &Needle) -> Self {
        let mut words: Vec<&String> = needle.words().iter().collect();
        if !words.iter().all(|word| word.is_ascii()) {
            return Self { ascii: None, trigrams: Vec::new() };
        }
        let mut trigrams: Vec<u32> = words.iter().flat_map(|word| Trigrams::keys(word)).collect();
        trigrams.sort_unstable();
        trigrams.dedup();
        words.sort_by_key(|word| std::cmp::Reverse(word.len()));
        let ascii = words
            .into_iter()
            .map(|word| AhoCorasick::builder().ascii_case_insensitive(true).build([word.as_str()]))
            .collect::<Result<Vec<_>, _>>()
            .ok();
        Self { ascii, trigrams }
    }
}

/// Fewest and most bits in a doc's trigram set: one bit per byte of text between them, so a
/// 256 KiB doc ([`CHAT_BYTES`]) holds 8 KiB of bits and a short one 128 bytes.
const TRIGRAM_MIN_BITS: usize = 1 << 10;
const TRIGRAM_MAX_BITS: usize = 1 << 16;

/// A one-hash Bloom filter of a text's ASCII-lowercased byte trigrams, and its bytes and byte
/// pairs, so a query's first two keys (a word too short for a trigram) skip a doc too. An ASCII word matched
/// case-blind is a run of bytes whose lowercase is the word's, so each of the word's trigrams is one
/// of the text's: a missing bit proves no match, a set bit proves nothing (the pass confirms it).
#[derive(Clone, Debug, Default)]
struct Trigrams {
    bits: Vec<u64>,
}

impl PartialEq for Trigrams {
    /// Derived from the text, so it never makes two docs differ.
    fn eq(&self, _: &Self) -> bool {
        true
    }
}

impl Eq for Trigrams {}

impl Trigrams {
    fn of(text: &str) -> Self {
        let bits = text.len().next_power_of_two().clamp(TRIGRAM_MIN_BITS, TRIGRAM_MAX_BITS);
        let mut set = Self { bits: vec![0; bits / 64] };
        set.add(text.as_bytes());
        set
    }

    /// The trigram `t` (three bytes) as one number, ASCII letters lowercased.
    fn key(t: &[u8]) -> u32 {
        match t {
            [a, b, c] => {
                u32::from(a.to_ascii_lowercase()) << 16
                    | u32::from(b.to_ascii_lowercase()) << 8
                    | u32::from(c.to_ascii_lowercase())
            }
            _ => 0,
        }
    }

    fn bit(&self, key: u32) -> usize {
        let len = self.bits.len() * 64;
        // Fibonacci hashing: the top bits of the product, as many as the set has.
        (key.wrapping_mul(0x9E37_79B1) >> (32 - len.trailing_zeros())) as usize
    }

    /// What a word of `word`'s bytes needs the set to hold: its trigrams, or (shorter) the word.
    fn keys(word: &str) -> Vec<u32> {
        match word.as_bytes() {
            [] => Vec::new(),
            [a] => vec![Self::one(*a)],
            [a, b] => vec![Self::two(*a, *b)],
            bytes => bytes.windows(3).map(Self::key).collect(),
        }
    }

    /// One byte as a key no trigram's is (trigrams take the low 24 bits).
    fn one(a: u8) -> u32 {
        2 << 24 | u32::from(a.to_ascii_lowercase())
    }

    /// Two bytes as a key no trigram's or byte's is.
    fn two(a: u8, b: u8) -> u32 {
        1 << 24 | u32::from(a.to_ascii_lowercase()) << 8 | u32::from(b.to_ascii_lowercase())
    }

    /// Whether the set was sized for at least `len` bytes of text (or is at its most).
    fn fits(&self, len: usize) -> bool {
        let bits = self.bits.len() * 64;
        bits != 0 && (len <= bits || bits >= TRIGRAM_MAX_BITS)
    }

    fn add(&mut self, bytes: &[u8]) {
        if self.bits.is_empty() {
            return;
        }
        let threes = bytes.windows(3).map(Self::key);
        let twos = bytes.windows(2).filter_map(|t| match *t {
            [a, b] => Some(Self::two(a, b)),
            _ => None,
        });
        let ones = bytes.iter().map(|&a| Self::one(a));
        for key in threes.chain(twos).chain(ones) {
            let bit = self.bit(key);
            if let Some(word) = self.bits.get_mut(bit / 64) {
                *word |= 1 << (bit % 64);
            }
        }
    }

    /// Whether the text may hold every trigram in `keys`; an empty set (never read) may hold any.
    fn may_hold(&self, keys: &[u32]) -> bool {
        self.bits.is_empty()
            || keys.iter().all(|&key| {
                let bit = self.bit(key);
                self.bits.get(bit / 64).is_some_and(|word| word & (1 << (bit % 64)) != 0)
            })
    }
}

/// What a query found in one chat's text: its newest message holding every word, and how many do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Matched {
    message: u32,
    matches: u32,
}

/// What a query found in one chat: the text it searched (so the row's snippet is cut from the same
/// text, however the chat changed since) and what it found there.
#[derive(Clone, Debug)]
pub struct Found {
    doc: Arc<Doc>,
}

/// Every chat's text, and the last query's answer.
pub struct ChatText {
    inner: Mutex<Inner>,
    /// The followed transcripts by chat key (`follow.rs`): only the text thread reads them.
    follows: Mutex<HashMap<String, Follow>>,
    /// Chats whose transcript could not be read, by chat key: the stamp and the file's size and
    /// modified time at that read. While all three are unchanged the chat is not read again, so a
    /// pass after an unrelated index change does not re-read (a store's whole database, say) only
    /// to fail again. Only the text thread uses it.
    unreadable: Mutex<HashMap<String, (Stamp, Option<(u64, std::time::SystemTime)>)>>,
    /// The generation of the text: a window recomputes when it moves.
    changed: tokio::sync::watch::Sender<u64>,
    /// The metadata file; the texts file is beside it ([`Self::data_path`]).
    path: PathBuf,
    /// An older build's saved copy (JSON, the text held on the heap): read when there is no copy
    /// at `path`, and removed after the first save.
    legacy: Option<PathBuf>,
    /// An older build's single-file copy (`text-v2.bin`): read when there is no copy at `path`,
    /// and removed after the first save.
    legacy_v2: Option<PathBuf>,
    /// The texts file the metadata at `path` names. None until a save or a load finds one, and
    /// after a save failed: the next save writes a new one.
    data: Mutex<Option<DataFile>>,
    /// The most text held: [`TOTAL_BYTES`] (tests hold less).
    total: usize,
    /// The title ranker of the query windows, kept across keystrokes (`window.rs`).
    titles: super::window::TitleRanker,
}

#[derive(Default)]
struct Inner {
    docs: HashMap<String, Arc<Doc>>,
    generation: u64,
    /// The last query's words and the generation it was answered at.
    answer: Option<(Vec<String>, u64, Arc<HashMap<String, Found>>)>,
    /// The text changed since it was saved.
    dirty: bool,
    /// Every chat was read once since the daemon started (a query before then may find more later).
    filled: bool,
    saved_at: Option<Instant>,
    /// The first chat past the bound at the last pass, the stamp it was read at and its text's
    /// bytes: while it is unchanged and still does not fit, it is not read again.
    edge: Option<(String, Stamp, usize)>,
    /// Chats let go of to hold the bound since the last save, and their bytes (logged then).
    evicted: (usize, usize),
    /// How many saves were written and their bytes (tests count a pass's writes with it).
    #[cfg(test)]
    saves: (usize, usize),
    /// How many chats passes looked at (tests count a pass's work with it).
    #[cfg(test)]
    visited: usize,
    /// How many docs searches read (tests count a query's work with it).
    #[cfg(test)]
    scanned: usize,
    /// How many of those had their text read: the rest the trigram set ruled out.
    #[cfg(test)]
    read: usize,
}

/// The texts file the saved metadata names (`text-v3.data`).
struct DataFile {
    /// Its id, in its header and in the metadata.
    id: u64,
    /// Its texts' length.
    end: u64,
    /// Every chat with a byte of text in it: a held doc's text, an older text of a held chat, or
    /// the text of a chat let go of for room. When one of them is gone from the chat index the
    /// file is written anew without it.
    on_disk: HashSet<String>,
}

/// The saved copy's metadata as it is written (`text_map.rs`): every held doc but its text,
/// borrowed, and where its text is among the texts of the texts file `data`.
#[derive(Serialize)]
struct Saved<'a> {
    schema: u32,
    data: u64,
    end: u64,
    docs: Vec<SavedDoc<'a>>,
    /// The chats with text in the texts file that no doc names with text: an older text of a
    /// chat, or a chat let go of for room ([`DataFile::on_disk`]).
    dead: Vec<&'a str>,
}

#[derive(Serialize)]
struct SavedDoc<'a> {
    key: &'a str,
    stamp: Stamp,
    messages: &'a [Message],
    first_turn: u32,
    live: u32,
    at: u64,
    len: u32,
}

/// The saved copy's metadata as it is read back (an older build's single file has no `data`).
#[derive(Deserialize)]
struct Meta {
    schema: u32,
    #[serde(default)]
    data: u64,
    #[serde(default)]
    end: u64,
    docs: Vec<MetaDoc>,
    #[serde(default)]
    dead: Vec<String>,
}

#[derive(Deserialize)]
struct MetaDoc {
    key: String,
    stamp: Stamp,
    messages: Vec<Message>,
    first_turn: u32,
    live: u32,
    at: u64,
    len: u32,
}

/// An older build's saved copy (`text-v1.json`) as it is read back.
#[derive(Deserialize)]
struct Loaded {
    schema: u32,
    docs: Vec<(String, Doc)>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl ChatText {
    /// An empty index saved at `path`; [`Self::load`] reads what an earlier run saved.
    pub fn new(path: PathBuf) -> Self {
        Self {
            inner: Mutex::default(),
            follows: Mutex::default(),
            unreadable: Mutex::default(),
            changed: tokio::sync::watch::channel(0).0,
            path,
            legacy: None,
            legacy_v2: None,
            data: Mutex::new(None),
            total: TOTAL_BYTES,
            titles: super::window::TitleRanker::default(),
        }
    }

    /// The title ranker a query window keeps across keystrokes.
    pub(crate) fn titles(&self) -> &super::window::TitleRanker {
        &self.titles
    }

    /// [`Self::new`], reading an older build's JSON copy at `legacy` when `path` holds none.
    pub fn with_legacy(path: PathBuf, legacy: PathBuf) -> Self {
        Self { legacy: Some(legacy), ..Self::new(path) }
    }

    /// This index, reading an older build's single-file copy at `v2` when `path` holds none.
    pub fn with_v2(self, v2: PathBuf) -> Self {
        Self { legacy_v2: Some(v2), ..self }
    }

    /// The texts file beside the metadata file.
    fn data_path(&self) -> PathBuf {
        self.path.with_extension("data")
    }

    /// [`Self::new`] holding at most `total` bytes of text, so a test reaches the bound quickly.
    #[cfg(test)]
    pub(crate) fn with_total(path: PathBuf, total: usize) -> Self {
        Self { total: total.min(TOTAL_BYTES), ..Self::new(path) }
    }

    /// Takes the text an earlier run saved; a missing, damaged or older copy is read past.
    pub fn load(&self) {
        // Not from a lost home (`config::mark_home_lost`): the copy there may be another daemon's.
        if crate::config::refuse_lost_home(&self.path).is_err() {
            return;
        }
        // Only a copy in this layout is current: an older build's is written anew at the first
        // pass, then served from there.
        let (docs, data) = match self.read_mapped() {
            Some((docs, data, whole)) => (docs, Some((data, whole))),
            None => match self.read_v2().or_else(|| self.read_legacy()) {
                Some(docs) => (docs, None),
                None => return,
            },
        };
        // A doc another build wrote, or a damaged one, is left out: each holds its own bound, and
        // every message starts inside its text, in order.
        let mut room = self.total;
        let docs = docs
            .into_iter()
            .filter(|(_, doc)| doc.is_sound())
            .take_while(|(_, doc)| {
                room.checked_sub(doc.text.len()).map(|left| room = left).is_some()
            })
            .map(|(key, mut doc)| {
                doc.read_folds();
                (key, Arc::new(doc))
            })
            .collect();
        let mut inner = lock(&self.inner);
        inner.docs = docs;
        self.publish(&mut inner);
        if let Some((data, whole)) = data {
            *lock(&self.data) = Some(data);
            // Texts past what the metadata names (a run stopped between an append and its
            // metadata) may be a gone chat's: the first pass writes the texts file anew, as its
            // length no longer matches.
            if whole {
                inner.saved_at = Some(Instant::now());
                inner.dirty = false;
            }
        }
    }

    /// The docs of the saved copy at `path`, their texts served from its texts file, that file,
    /// and whether it holds nothing past what the metadata names. None when either file is
    /// missing, damaged, or of another copy. A file past what a run can hold is not read at all:
    /// the memory bound holds from the first byte.
    fn read_mapped(&self) -> Option<(Vec<(String, Doc)>, DataFile, bool)> {
        let meta = open_meta(&self.path)?;
        let map = open_data(&self.data_path())?;
        let texts = map.bytes().len().checked_sub(map::DATA_HEADER)?;
        if meta.data == 0 || map.saved_id() != meta.data || (texts as u64) < meta.end {
            return None;
        }
        let end = meta.end;
        let on_disk = meta
            .docs
            .iter()
            .filter(|doc| doc.len > 0)
            .map(|doc| doc.key.clone())
            .chain(meta.dead)
            .collect();
        let data = DataFile { id: meta.data, end, on_disk };
        let docs = meta.docs.into_iter().filter_map(|doc| {
            if doc.at.checked_add(u64::from(doc.len))? > end {
                return None;
            }
            let text = map.text(map::DATA_HEADER, doc.at, doc.len)?;
            Some(doc_of(doc, text))
        });
        Some((docs.collect(), data, texts as u64 == end))
    }

    /// The docs of an older build's single-file copy, served from it until they are saved anew.
    fn read_v2(&self) -> Option<Vec<(String, Doc)>> {
        let (map, meta, texts) = open_saved(self.legacy_v2.as_deref()?)?;
        let docs = meta.docs.into_iter().filter_map(|doc| {
            let text = map.text(texts, doc.at, doc.len)?;
            Some(doc_of(doc, text))
        });
        Some(docs.collect())
    }

    /// The docs of an older build's JSON copy, held on the heap until they are saved anew.
    fn read_legacy(&self) -> Option<Vec<(String, Doc)>> {
        // A copy past what a run can hold (with room for JSON's escapes) is not read at all.
        let path = self.legacy.as_deref()?;
        crate::config::refuse_lost_home(path)
            .ok()
            .filter(|()| std::fs::metadata(path).is_ok_and(|m| m.len() <= SAVED_BYTES))
            .and_then(|()| std::fs::read(path).ok())
            .and_then(|bytes| serde_json::from_slice::<Loaded>(&bytes).ok())
            .filter(|saved| saved.schema == SCHEMA || saved.schema == SCHEMA_V1)
            .map(|saved| saved.docs)
    }

    /// Serves each doc whose text a save just wrote, still held as it was (the same `Arc`), from
    /// the texts file, its text there checked to read the same: its heap copy, or its range of an
    /// older file, is let go of. The comparison runs outside the lock; the swap holds it only to
    /// replace each doc.
    fn serve_saved(&self, written: &[Written]) {
        if written.is_empty() {
            return;
        }
        let Some(map) = open_data(&self.data_path()) else { return };
        let served: Vec<(&String, &Arc<Doc>, Text)> = written
            .iter()
            .filter_map(|(key, doc, at, len)| {
                let text = map.text(map::DATA_HEADER, *at, *len)?;
                (text == doc.text).then_some((key, doc, text))
            })
            .collect();
        if served.is_empty() {
            return;
        }
        let mut inner = lock(&self.inner);
        for (key, was, text) in served {
            let Some(doc) = inner.docs.get_mut(key).filter(|doc| Arc::ptr_eq(doc, was)) else {
                continue;
            };
            *doc = Arc::new(Doc {
                text,
                messages: was.messages.clone(),
                trigrams: was.trigrams.clone(),
                ..**was
            });
        }
        // The kept answer holds the docs it found: its copies are let go of with it. The text
        // reads the same, so the generation does not move.
        inner.answer = None;
        drop(inner);
        drop(map);
        acpmux_core::memory::release_free_pages();
    }

    /// Moves when the text changes.
    pub fn subscribe(&self) -> tokio::sync::watch::Receiver<u64> {
        self.changed.subscribe()
    }

    fn publish(&self, inner: &mut Inner) {
        inner.generation = inner.generation.wrapping_add(1);
        inner.answer = None;
        inner.dirty = true;
        self.changed.send_replace(inner.generation);
    }

    /// Brings the text up to `chats` (newest first, as the chat index orders them): reads each
    /// chat whose text is missing or older than its entry with `read` (None: unreadable, not
    /// held), up to [`TOTAL_BYTES`], and drops every chat not among them. Blocking; the lock is
    /// never held across a read.
    pub fn update(&self, chats: &[IndexedChat], read: &dyn Fn(&ChatEntry) -> Option<Vec<Turn>>) {
        self.update_with(chats, read, false);
    }

    /// [`Self::update`], with each Claude Code and Codex chat followed (`follow.rs`): read whole
    /// once, then from where its last read ended.
    pub fn follow(&self, chats: &[IndexedChat], read: &dyn Fn(&ChatEntry) -> Option<Vec<Turn>>) {
        self.update_with(chats, read, true);
    }

    /// Brings the text up to one batch of index changes: reads only the chats in `upserted`
    /// (each as the index holds it now) and drops the ones in `removed` (by chat key). False when
    /// the batch cannot stand for a whole pass, so the caller runs [`Self::follow`] over every
    /// chat: before the first pass, with a chat past the bound, or past the bound after it.
    pub fn follow_changes(
        &self,
        upserted: &[IndexedChat],
        removed: &[String],
        read: &dyn Fn(&ChatEntry) -> Option<Vec<Turn>>,
    ) -> bool {
        {
            let inner = lock(&self.inner);
            if !inner.filled || inner.edge.is_some() {
                return false;
            }
        }
        let (mut gone, mut gone_text) = (false, false);
        for key in removed {
            let held = lock(&self.inner).docs.remove(key).is_some();
            let on_disk = self.text_on_disk(key);
            gone |= held || on_disk;
            gone_text |= on_disk;
            lock(&self.follows).remove(key);
            lock(&self.unreadable).remove(key);
        }
        let mut changed = false;
        for chat in upserted {
            // No room bound here: past it, the whole pass below lets the oldest chats go.
            if let Visit::Held { changed: true, .. } = self.visit(chat, usize::MAX, true, read) {
                changed = true;
            }
        }
        let mut inner = lock(&self.inner);
        if changed || gone {
            self.publish(&mut inner);
        }
        let held: usize = inner.docs.values().map(|doc| doc.text.len()).sum();
        if held > self.total {
            return false;
        }
        self.save_if_due(inner, gone, gone_text);
        true
    }

    /// Whether the texts file holds text of the chat `key` (an older text of it included).
    fn text_on_disk(&self, key: &str) -> bool {
        lock(&self.data).as_ref().is_some_and(|data| data.on_disk.contains(key))
    }

    /// One chat of a pass with `room` bytes left: read when its text is missing or older than its
    /// entry, then held while it fits. [`Visit::Stop`] after it set the bound's edge.
    fn visit(
        &self,
        chat: &IndexedChat,
        room: usize,
        following: bool,
        read: &dyn Fn(&ChatEntry) -> Option<Vec<Turn>>,
    ) -> Visit {
        #[cfg(test)]
        {
            lock(&self.inner).visited += 1;
        }
        let key = key_text(&chat.entry.key());
        let stamp = Stamp::of(&chat.entry);
        let (held, has_doc, edge) = {
            let inner = lock(&self.inner);
            let doc = inner.docs.get(&key);
            let edge = inner
                .edge
                .as_ref()
                .filter(|(edge, at, _)| *edge == key && *at == stamp)
                .map(|(_, _, bytes)| *bytes);
            (doc.filter(|doc| doc.stamp == stamp).map(|doc| doc.text.len()), doc.is_some(), edge)
        };
        // The chat that did not fit last pass, unchanged since: while it still does not fit it
        // is not read, only to be let go of again.
        if !has_doc && edge.is_some_and(|bytes| bytes > room) {
            return Visit::Stop;
        }
        let (bytes, changed) = match held {
            Some(bytes) => (bytes, false),
            None => {
                let source = source_stamp(&chat.entry.source_path);
                if lock(&self.unreadable).get(&key) == Some(&(stamp, source)) {
                    return Visit::Skip;
                }
                let family = follow::family(chat.entry.harness).filter(|_| following);
                let Some(edit) = (match family {
                    Some(family) => self.follow_one(&key, family, &chat.entry, has_doc),
                    None => read(&chat.entry).map(|turns| follow::Read::Whole { first: 0, turns }),
                }) else {
                    lock(&self.unreadable).insert(key, (stamp, source));
                    return Visit::Skip;
                };
                lock(&self.unreadable).remove(&key);
                let mut inner = lock(&self.inner);
                match edit {
                    follow::Read::Whole { first, turns } => {
                        let mut doc = Doc::of_turns(stamp, &turns, first);
                        let bytes = doc.text.len();
                        if bytes > room {
                            inner.edge = Some((key, stamp, bytes));
                            return Visit::Stop;
                        }
                        let same = inner.docs.get(&key).filter(|old| old.same_content(&doc));
                        let changed = same.is_none();
                        // Unchanged: still served from the saved copy, not the read's copy.
                        if let Some(old) = same.filter(|old| old.text.is_mapped()) {
                            doc.text = old.text.clone();
                        }
                        inner.docs.insert(key.clone(), Arc::new(doc));
                        (bytes, changed)
                    }
                    follow::Read::Tail { from, first, turns } => {
                        // Edited in place: the kept search answer is let go of first, so it
                        // holds no copy of the doc and the edit copies nothing (a search
                        // still running elsewhere keeps its own copy).
                        let (bytes, changed) = {
                            let Some(doc) = inner.docs.get_mut(&key) else { return Visit::Skip };
                            let doc = Arc::make_mut(doc);
                            let before = doc.clone();
                            doc.stamp = stamp;
                            doc.edit(from, &turns, first);
                            (doc.text.len(), !before.same_content(doc))
                        };
                        if changed {
                            inner.answer = None;
                        }
                        (bytes, changed)
                    }
                }
            }
        };
        if bytes > room {
            lock(&self.inner).edge = Some((key, stamp, bytes));
            return Visit::Stop;
        }
        Visit::Held { key, bytes, changed }
    }

    fn update_with(
        &self,
        chats: &[IndexedChat],
        read: &dyn Fn(&ChatEntry) -> Option<Vec<Turn>>,
        following: bool,
    ) {
        let mut room = self.total;
        let mut kept: HashSet<String> = HashSet::new();
        let mut read_since_publish = 0_usize;
        for chat in chats {
            match self.visit(chat, room, following, read) {
                Visit::Stop => break,
                Visit::Skip => {}
                Visit::Held { key, bytes, changed } => {
                    if changed {
                        read_since_publish += 1;
                        if read_since_publish >= BATCH {
                            self.publish(&mut lock(&self.inner));
                            read_since_publish = 0;
                        }
                    }
                    room -= bytes;
                    kept.insert(key);
                }
            }
        }
        lock(&self.follows).retain(|key, _| kept.contains(key));
        {
            // Only chats still listed keep a note; a pass that stopped at the bound has not
            // looked past it, so its notes stay.
            let mut unreadable = lock(&self.unreadable);
            if !unreadable.is_empty() {
                let listed: HashSet<String> =
                    chats.iter().map(|chat| key_text(&chat.entry.key())).collect();
                unreadable.retain(|key, _| listed.contains(key));
            }
        }
        let mut inner = lock(&self.inner);
        // A chat let go of is either gone from the chat index (deleted, its root removed, chats
        // off) or still listed but past the bound, older than every chat held.
        // Chats with text in the texts file but not held now: let go of for room earlier, or gone.
        let off_disk: Vec<String> = lock(&self.data).as_ref().map_or_else(Vec::new, |data| {
            data.on_disk.iter().filter(|key| !kept.contains(*key)).cloned().collect()
        });
        let listed: HashSet<String> =
            if !off_disk.is_empty() || inner.docs.keys().any(|key| !kept.contains(key)) {
                chats.iter().map(|chat| key_text(&chat.entry.key())).collect()
            } else {
                HashSet::new()
            };
        let gone_text = off_disk.iter().any(|key| !listed.contains(key));
        let (mut gone, mut evicted) = (gone_text, (0_usize, 0_usize));
        inner.docs.retain(|key, doc| {
            if kept.contains(key) {
                return true;
            }
            if listed.contains(key) {
                evicted = (evicted.0 + 1, evicted.1 + doc.text.len());
            } else {
                gone = true;
            }
            false
        });
        inner.evicted = (inner.evicted.0 + evicted.0, inner.evicted.1 + evicted.1);
        let initial_fill = !inner.filled;
        let was_dirty = inner.dirty;
        let content_changed = read_since_publish > 0 || gone || evicted.0 > 0;
        if content_changed || initial_fill {
            inner.filled = true;
            self.publish(&mut inner);
            if !content_changed {
                inner.dirty = was_dirty;
            }
        }
        self.save_if_due(inner, gone, gone_text);
    }

    /// Writes the saved copy when the text changed since and it is due: at once after a chat
    /// went (`gone`), else at most every [`SAVE_EVERY`]. `gone_text`: a chat gone has text in the
    /// texts file, so it is written anew without it.
    fn save_if_due(&self, mut inner: MutexGuard<'_, Inner>, gone: bool, gone_text: bool) {
        // A chat gone leaves the saved copy at once, not at the next timed save: its text is not
        // kept on disk past it. A chat let go of for room is still listed and its transcript still
        // on disk: it waits for the timed save, so at the bound the copy is rewritten at most every
        // [`SAVE_EVERY`], however fast newer chats grow.
        let due = gone || inner.saved_at.is_none_or(|at| at.elapsed() >= SAVE_EVERY);
        if !(inner.dirty && due) {
            return;
        }
        inner.dirty = false;
        inner.saved_at = Some(Instant::now());
        let evicted = std::mem::take(&mut inner.evicted);
        // The docs are shared, not copied: the lock is let go before the write.
        let held: Vec<(String, Arc<Doc>)> =
            inner.docs.iter().map(|(key, doc)| (key.clone(), doc.clone())).collect();
        drop(inner);
        let held_bytes: usize = held.iter().map(|(_, doc)| doc.text.len()).sum();
        // A chat gone takes its text off the disk now: the texts file is written anew without it.
        match self.save(&held, gone_text) {
            Ok((written, texts)) => {
                self.serve_saved(&texts);
                for legacy in [&self.legacy, &self.legacy_v2].into_iter().flatten() {
                    if crate::config::refuse_lost_home(legacy).is_ok()
                        && crate::home_fs::exists_nofollow(legacy)
                    {
                        let _ = crate::home_fs::remove_file(legacy);
                    }
                }
                #[cfg(test)]
                {
                    let mut inner = lock(&self.inner);
                    inner.saves = (inner.saves.0 + 1, inner.saves.1 + written);
                }
                if evicted.0 > 0 {
                    tracing::info!(
                        evicted_chats = evicted.0,
                        evicted_bytes = evicted.1,
                        held_chats = held.len(),
                        held_bytes,
                        written_bytes = written,
                        "chat text: at its bound; the oldest chats were let go of since the last save"
                    );
                }
            }
            Err(error) => {
                // The next save writes a new texts file: this one may hold a partial append.
                *lock(&self.data) = None;
                tracing::warn!(%error, "chat text: not saved");
            }
        }
    }

    /// Writes `held`: the texts not in the current texts file appended to it, then the metadata
    /// naming where every held text is. A new texts file holding only the held texts is written
    /// instead when `anew` (a chat with text in it is gone), when there is none yet or it is not as the metadata
    /// left it, or when the texts no doc holds would outgrow the held ones. The bytes written, and
    /// the docs whose text was written with where it is.
    ///
    /// Not under a lost home (`config::mark_home_lost`), as the chat index saves its own cache: the
    /// home there may be another daemon's now, and the text is user data. Under a held home each
    /// write goes through the folder this daemon locked (`home_fs`), not its path, so a home
    /// replaced after the check passed never gets the text: it lands in the folder that was moved
    /// away, or nowhere. A texts file written anew and the metadata are each whole or not at all (a
    /// synced temporary copy renamed over the file); an append is synced before the metadata that
    /// names it is written.
    fn save(
        &self,
        held: &[(String, Arc<Doc>)],
        anew: bool,
    ) -> anyhow::Result<(usize, Vec<Written>)> {
        let checked = crate::config::refuse_lost_home(&self.path);
        if let Some(hook) = SAVE_CHECKED.get() {
            hook(checked.is_ok());
        }
        checked?;
        let data_path = self.data_path();
        let len_of = |doc: &Doc| u32::try_from(doc.text.len()).unwrap_or(u32::MAX);
        let live: u64 = held.iter().map(|(_, doc)| u64::from(len_of(doc))).sum();
        // The current texts file, when it is still as the last save left it.
        let (current, mut on_disk) = match lock(&self.data).as_ref().filter(|data| {
            !anew
                && crate::home_fs::symlink_metadata(&data_path)
                    .is_ok_and(|m| m.len() == map::DATA_HEADER as u64 + data.end)
        }) {
            Some(data) => (Some((data.id, data.end)), data.on_disk.clone()),
            None => (None, HashSet::new()),
        };
        let mut placed: Vec<(u64, u32)> = Vec::with_capacity(held.len());
        let mut appended: Vec<usize> = Vec::new();
        let mut end = current.map_or(0, |(_, end)| end);
        for (i, (_, doc)) in held.iter().enumerate() {
            let len = len_of(doc);
            match current.and_then(|(id, _)| doc.text.saved_in(id)) {
                Some((at, saved)) if saved == len => placed.push((at, len)),
                _ => {
                    placed.push((end, len));
                    end += u64::from(len);
                    appended.push(i);
                }
            }
        }
        let fits = end - live.min(end) <= live.max(DEAD_FLOOR)
            && map::DATA_HEADER as u64 + end <= SAVED_BYTES;
        let (id, text_bytes) = match current.filter(|_| fits) {
            Some((id, start)) => {
                use std::io::Write as _;
                let mut bytes = Vec::with_capacity(usize::try_from(end - start).unwrap_or(0));
                for &i in &appended {
                    bytes.extend_from_slice(held[i].1.text.as_bytes());
                }
                if !bytes.is_empty() {
                    let mut file =
                        crate::home_fs::OpenOptions::new().append(true).open(&data_path)?;
                    file.write_all(&bytes)?;
                    file.sync_data()?;
                }
                (id, bytes.len())
            }
            None => {
                let (hi, lo) = uuid::Uuid::now_v7().as_u64_pair();
                let id = (hi ^ lo.rotate_left(17)) | 1;
                placed.clear();
                appended = (0..held.len()).collect();
                on_disk.clear();
                end = 0;
                let mut bytes =
                    Vec::with_capacity(map::DATA_HEADER + usize::try_from(live).unwrap_or(0));
                bytes.extend_from_slice(&map::data_header(id));
                for (_, doc) in held {
                    let len = len_of(doc);
                    placed.push((end, len));
                    end += u64::from(len);
                    bytes.extend_from_slice(doc.text.as_bytes());
                }
                crate::home_fs::write_index_file(&data_path, &bytes)?;
                (id, bytes.len())
            }
        };
        on_disk.extend(appended.iter().filter(|&&i| placed[i].1 > 0).map(|&i| held[i].0.clone()));
        let with_text: HashSet<&str> = held
            .iter()
            .zip(&placed)
            .filter(|(_, p)| p.1 > 0)
            .map(|((k, _), _)| k.as_str())
            .collect();
        let mut dead: Vec<&str> =
            on_disk.iter().map(String::as_str).filter(|key| !with_text.contains(key)).collect();
        dead.sort_unstable();
        let docs = held
            .iter()
            .zip(&placed)
            .map(|((key, doc), &(at, len))| SavedDoc {
                key,
                stamp: doc.stamp,
                messages: &doc.messages,
                first_turn: doc.first_turn,
                live: doc.live,
                at,
                len,
            })
            .collect();
        let meta = Saved { schema: META_SCHEMA, data: id, end, docs, dead };
        let meta = map::encode(map::META_MAGIC, &meta, std::iter::empty(), 0)?;
        crate::home_fs::write_index_file(&self.path, &meta)?;
        *lock(&self.data) = Some(DataFile { id, end, on_disk });
        let written = appended
            .into_iter()
            .map(|i| {
                let (key, doc) = &held[i];
                (key.clone(), doc.clone(), placed[i].0, placed[i].1)
            })
            .collect();
        Ok((text_bytes + meta.len(), written))
    }

    /// Reads a followed chat on from its last read (whole when there is none, or no doc to edit).
    /// None: unreadable, not held.
    fn follow_one(
        &self,
        key: &str,
        family: &'static str,
        entry: &ChatEntry,
        has_doc: bool,
    ) -> Option<follow::Read> {
        let mut held = lock(&self.follows).remove(key).filter(|_| has_doc);
        let read = follow::read(&mut held, family, &entry.source_path);
        if let Some(held) = held {
            lock(&self.follows).insert(key.to_owned(), held);
        }
        read
    }

    /// The bytes read from a followed chat's transcript since it was first followed.
    #[cfg(test)]
    pub(crate) fn follow_bytes(&self, key: &str) -> Option<u64> {
        lock(&self.follows).get(key).map(|held| held.bytes_read)
    }

    /// Every held chat whose messages hold every word of `needle`, by chat key. The answer is
    /// kept until the text changes: the same query again is not searched again, and a query that
    /// narrows the last one (each of its words inside one of the new words, as a key typed onto the
    /// query makes it) searches only the chats the last one found. Any text change moves the
    /// generation, so a narrowed search never reads an answer older than the text.
    pub fn search(&self, needle: &Needle) -> Arc<HashMap<String, Found>> {
        let mut inner = lock(&self.inner);
        let now = inner.generation;
        let last = inner.answer.as_ref().filter(|(_, generation, _)| *generation == now);
        if let Some((words, _, found)) = last
            && words.as_slice() == needle.words()
        {
            return found.clone();
        }
        // A message holding every new word holds every old word inside one of them, under either
        // pass (`Doc::find`): the new hits are among the old.
        let narrowed = last
            .filter(|(words, _, _)| {
                words.iter().all(|old| needle.words().iter().any(|new| new.contains(old.as_str())))
            })
            .map(|(_, _, found)| found.clone());
        let matcher = Matcher::new(needle);
        // Whether a chat holds the words, not where: a window reads where (`hit`) only for the
        // rows it shows, so a one-letter query reads one message of each chat, not all of them.
        let search = |key: &String, doc: &Arc<Doc>| {
            doc.holds(needle, &matcher).then(|| (key.clone(), Found { doc: doc.clone() }))
        };
        let docs: Vec<(&String, &Arc<Doc>)> = match &narrowed {
            Some(last) => last.iter().map(|(key, found)| (key, &found.doc)).collect(),
            None => inner.docs.iter().collect(),
        };
        let found: HashMap<String, Found> =
            par_filter_map(&docs, |&(key, doc)| search(key, doc)).into_iter().collect();
        #[cfg(test)]
        {
            inner.scanned += narrowed.as_ref().map_or(inner.docs.len(), |last| last.len());
            let read = match &narrowed {
                Some(last) => last.values().filter(|f| f.doc.may_hold(&matcher)).count(),
                None => inner.docs.values().filter(|doc| doc.may_hold(&matcher)).count(),
            };
            inner.read += read;
        }
        let found = Arc::new(found);
        inner.answer = Some((needle.words().to_vec(), inner.generation, found.clone()));
        found
    }

    /// A row's `match` for what `needle` found in a chat: `{turn, role, snippet,
    /// highlights, matches}`. `turn` indexes `_acpmux/chat_transcript`'s turns, `role` is
    /// `prompt` or `answer`, and `highlights` are the snippet's characters (Unicode scalars) that
    /// are part of a word, as the palette draws a row's matched characters.
    pub fn hit(found: &Found, needle: &Needle) -> Option<Value> {
        let doc = &found.doc;
        let matched = doc.find(needle, &Matcher::new(needle))?;
        let i = matched.message as usize;
        let message = doc.messages.get(i)?;
        let text = doc.message(i);
        let snippet = snippet_around(text, needle.find(text).unwrap_or(0), ROW_BEFORE, ROW_SNIPPET);
        Some(json!({
            "turn": message.turn.saturating_sub(doc.first_turn),
            "role": if message.answer { "answer" } else { "prompt" },
            "highlights": needle.highlights(&snippet),
            "snippet": snippet,
            "matches": matched.matches,
        }))
    }

    /// Every chat was read once since the daemon started: a query's content matches are complete
    /// (before then, more may come as the chats are read).
    pub fn filled(&self) -> bool {
        lock(&self.inner).filled
    }

    /// How many saves were written and how many bytes they wrote.
    #[cfg(test)]
    pub(crate) fn saves(&self) -> (usize, usize) {
        lock(&self.inner).saves
    }

    /// Makes the next save due now, as if [`SAVE_EVERY`] had passed since the last one.
    #[cfg(test)]
    pub(crate) fn make_save_due(&self) {
        lock(&self.inner).saved_at = None;
    }

    /// How many docs searches have read so far.
    #[cfg(test)]
    pub(crate) fn scanned(&self) -> usize {
        lock(&self.inner).scanned
    }

    /// How many docs searches read the text of (past the trigram set) so far.
    #[cfg(test)]
    pub(crate) fn read(&self) -> usize {
        lock(&self.inner).read
    }

    /// How many chats and bytes of text are held.
    pub fn held(&self) -> (usize, usize) {
        let inner = lock(&self.inner);
        (inner.docs.len(), inner.docs.values().map(|doc| doc.text.len()).sum())
    }
}

/// A doc whose text a save wrote: its key, the doc, and where its text is among the texts.
type Written = (String, Arc<Doc>, u64, u32);

/// A doc read back from saved metadata, its text `text`.
fn doc_of(doc: MetaDoc, text: Text) -> (String, Doc) {
    let MetaDoc { key, stamp, messages, first_turn, live, .. } = doc;
    let trigrams = Trigrams::default();
    (key, Doc { stamp, text, messages, first_turn, live, folds_to_ascii: false, trigrams })
}

/// The metadata at `path`: None when it is missing, past what a run can hold, of another layout
/// or schema, or under a lost home.
fn open_meta(path: &Path) -> Option<Meta> {
    crate::config::refuse_lost_home(path).ok()?;
    let file = crate::home_fs::OpenOptions::new().read(true).open(path).ok()?;
    let (_, meta, _) = map::open::<Meta>(&file, SAVED_BYTES, map::META_MAGIC)?;
    (meta.schema == META_SCHEMA).then_some(meta)
}

/// The texts file at `path` mapped: None when it is missing, past what a run can hold, not a
/// texts file, or under a lost home.
fn open_data(path: &Path) -> Option<Arc<map::Map>> {
    crate::config::refuse_lost_home(path).ok()?;
    let file = crate::home_fs::OpenOptions::new().read(true).open(path).ok()?;
    map::open_data(&file, SAVED_BYTES)
}

/// An older build's single-file copy at `path` mapped, with its metadata and where its texts
/// start: None when it is missing, past what a run can hold, of another layout or schema, or under
/// a lost home.
fn open_saved(path: &Path) -> Option<(Arc<map::Map>, Meta, usize)> {
    crate::config::refuse_lost_home(path).ok()?;
    let file = crate::home_fs::OpenOptions::new().read(true).open(path).ok()?;
    map::open::<Meta>(&file, SAVED_BYTES, map::MAGIC).filter(|(_, meta, _)| meta.schema == SCHEMA)
}

/// Test seam: called on the saving thread between a save's home check and its write, with
/// whether the check passed. `tests/lost_home_writes.rs` holds the text thread's save there
/// while it replaces the home, so the order its race depends on is the test's, not the clock's.
// test-hook-allow: one process per test: only tests/lost_home_writes.rs sets it, once, and its
// isolated() runs each test in a process of its own
#[doc(hidden)]
pub static SAVE_CHECKED: std::sync::OnceLock<fn(bool)> = std::sync::OnceLock::new();

#[cfg(all(test, acpmux_tests_rest))]
#[path = "text_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "text_scale_bench_tests.rs"]
mod text_scale_bench;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "follow_tests.rs"]
mod follow_tests;
