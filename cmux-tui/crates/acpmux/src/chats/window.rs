//! `_acpmux/chats_window`: a client's visible window over the chat index (P-RUST, 2026-10-30).
//!
//! acpmux owns the chat list a client shows: the order, the filter, the exclusions and the paging.
//! A client names a window and its spec and gets the window's rows; after each index or activity
//! change it gets a row diff: the window's keys in order and only the rows whose value changed,
//! with the next revision. A client never holds the whole index (the Mac app's whole-index mirror
//! copied and compared every chat on the main thread per change: hangs of 570 to 1,148 ms).
//!
//! Pure: the server keeps one [`WindowState`] per window and connection (`server/chat_windows.rs`).

use std::collections::{HashMap, HashSet};

use cmux_chat_index::{ChatIndex, IndexedChat};
use serde_json::{Value, json};

use super::search::Needle;
use super::text::ChatText;
use super::{ChatActivity, ChatQuery, chat_value, key_text, parse_key};

#[cfg(test)]
thread_local! {
    /// How many row values this thread built: the cost a window's tests count.
    static VALUES_BUILT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// How many row values this thread built so far (tests count a window's work with it).
#[cfg(test)]
pub(crate) fn values_built() -> usize {
    VALUES_BUILT.with(std::cell::Cell::get)
}

/// A chat's row value as `_acpmux/chats` sends it, with its activity: the costly part of a row
/// (the entry serialized, the activity fields cloned), so a window builds it only for a row it
/// shows.
fn row_value(chat: &IndexedChat, activity: &ChatActivity) -> Value {
    #[cfg(test)]
    VALUES_BUILT.with(|n| n.set(n.get() + 1));
    let mut value = chat_value(chat);
    activity.decorate(&mut value);
    value
}

/// What a window shows: `{window, gen?, query?, harness?, folder?, account?, limit?, topLevel?,
/// exclude?, keys?}`. `gen` is the client's generation of the window's spec: acpmux keeps the
/// highest it saw and echoes it in every message, so requests that run out of order never leave a
/// window on an older spec. With `keys`, exactly those chats in that order (a pinned list); with a
/// `query`, the chats the palette's own ranker (`cmux-palette-ranker`: match tiers, typos, every word
/// anywhere) finds in their title, folder and harness, best match first, and the `total` that
/// matched; otherwise the newest chats the filter passes, none of `exclude`, at most `limit`.
/// `untitled` is the title a chat with none shows (the client's own word, so a query finds it).
/// `history` is the client's choice history as JSON text, `{now, frecency}` in the palette
/// ranker's own shape (`cmux_palette_ranker::Frecency`, keys `chat:<key>`), so a chat the person
/// chose before ranks as it did in the palette. `count` makes a no-query window report the
/// `total` of chats it could show, so a client can say how many more there are. `content` makes a
/// query window also find chats by what was said in them (`text.rs`: every word of the query in
/// one prompt or answer): after the chats its ranker found, the other chats that hold the words,
/// newest first, each row with `match: {turn, role, snippet, highlights, matches}`, all counted in
/// `total`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowSpec {
    pub window: String,
    /// The client's generation of this window's spec (0 from a client that sends none).
    pub generation: u64,
    filter: ChatQuery,
    /// Leaves out a chat another chat's agent started (`parent`): it folds under that chat.
    top_level: bool,
    exclude: HashSet<String>,
    keys: Option<Vec<String>>,
    /// The typed query, ranked by the palette ranker (the filter's own substring text is off).
    query: Option<String>,
    /// The query's plain words, a quoted phrase one: what a `content` window looks for.
    words: Vec<String>,
    untitled: String,
    /// The client's choice history, parsed once when the spec is read.
    history: Option<ParsedHistory>,
    count: bool,
    /// A query also finds chats by what was said in them.
    content: bool,
}

/// The client's choice history: the palette ranker's frecency and the clock it is read at.
#[derive(serde::Deserialize)]
struct History {
    now: f64,
    frecency: cmux_palette_ranker::Frecency,
}

/// A spec's history, parsed once. Two specs are equal when the client sent the same text (the
/// parsed form has no equality of its own: floats and maps).
#[derive(Clone, Debug)]
struct ParsedHistory {
    text: String,
    now: f64,
    frecency: cmux_palette_ranker::Frecency,
}

impl PartialEq for ParsedHistory {
    fn eq(&self, other: &Self) -> bool {
        self.text == other.text
    }
}

impl Eq for ParsedHistory {}

impl WindowSpec {
    pub fn from_params(params: &Value) -> Result<Self, String> {
        let window = params
            .get("window")
            .and_then(Value::as_str)
            .filter(|w| !w.is_empty())
            .ok_or("window must be a non-empty string")?
            .to_owned();
        let mut filter = ChatQuery::from_params(params)?;
        // The query's words are ranked (`rank`), not the filter's substring match; its operators
        // (`since:7d`, `harness:codex`, `in:cmux`, `-word`; `terms.rs`) stay in the filter, and a
        // query of operators alone lists the newest chats they pass.
        let words = std::mem::take(&mut filter.terms.words);
        let query = Some(words.join(" "))
            .filter(|q| !q.is_empty())
            .map(|q| q.chars().take(512).collect::<String>());
        let untitled = params
            .get("untitled")
            .and_then(Value::as_str)
            .map(|u| u.chars().take(64).collect())
            .unwrap_or_default();
        let strings = |name: &str| -> Result<Option<Vec<String>>, String> {
            match params.get(name) {
                None | Some(Value::Null) => Ok(None),
                Some(Value::Array(items)) => items
                    .iter()
                    .map(|item| item.as_str().map(str::to_owned))
                    .collect::<Option<Vec<_>>>()
                    .map(Some)
                    .ok_or_else(|| format!("{name} must be an array of chat keys")),
                Some(_) => Err(format!("{name} must be an array of chat keys")),
            }
        };
        let top_level = match params.get("topLevel") {
            None | Some(Value::Null) => false,
            Some(Value::Bool(on)) => *on,
            Some(_) => return Err("topLevel must be true or false".to_owned()),
        };
        let generation = match params.get("gen") {
            None | Some(Value::Null) => 0,
            Some(value) => value.as_u64().ok_or("gen must be a non-negative number")?,
        };
        let history = match params.get("history") {
            None | Some(Value::Null) => None,
            Some(Value::String(text)) => {
                let history = serde_json::from_str::<History>(text)
                    .map_err(|e| format!("history must be {{now, frecency}} JSON: {e}"))?;
                Some(ParsedHistory {
                    text: text.clone(),
                    now: history.now,
                    frecency: history.frecency,
                })
            }
            Some(_) => return Err("history must be a JSON string".to_owned()),
        };
        let flag = |name: &str| match params.get(name) {
            None | Some(Value::Null) => Ok(false),
            Some(Value::Bool(on)) => Ok(*on),
            Some(_) => Err(format!("{name} must be true or false")),
        };
        let count = flag("count")?;
        let content = flag("content")?;
        Ok(Self {
            window,
            generation,
            filter,
            top_level,
            exclude: strings("exclude")?.unwrap_or_default().into_iter().collect(),
            keys: strings("keys")?,
            query,
            words,
            untitled,
            history,
            count,
            content,
        })
    }
}

/// One row: the chat's key and its value as `_acpmux/chats` sends it (with its activity).
pub type Row = (String, Value);

/// A window's rows now, and whether more chats pass its filter past them.
#[derive(Clone, Debug, Default)]
pub struct WindowRows {
    pub rows: Vec<Row>,
    pub has_more: bool,
    /// How many chats matched the query (a query window only), so a client can say that more
    /// match than it shows.
    pub total: Option<usize>,
    /// A query window that searches what was said, before every chat was read once: more chats may
    /// match as they are read, so a client keeps the query open until this goes false.
    pub filling: bool,
    /// The chats a walk read but shows no row of: those a `topLevel` walk left out for their
    /// `parent` (one whose parent goes would take a row, or past the page make `hasMore` true)
    /// and the first chat past the page (folded, it may make `hasMore` false); a window that
    /// ranks a query or counts its total keeps every chat it folded and no other. Their activity
    /// recomputes the window ([`WindowState::shows_activity_of`]). Not shown, so not compared.
    pub folded: HashSet<String>,
}

impl PartialEq for WindowRows {
    fn eq(&self, other: &Self) -> bool {
        self.rows == other.rows
            && self.has_more == other.has_more
            && self.total == other.total
            && self.filling == other.filling
    }
}

fn home_relative_suffix<'a>(cwd: &'a str, home: Option<&str>) -> Option<&'a str> {
    let home = home.filter(|h| !h.is_empty())?;
    cwd.strip_prefix(home).filter(|rest| rest.is_empty() || rest.starts_with('/'))
}

fn write_key_text(buf: &mut String, harness: &str, session_id: &str) {
    buf.clear();
    buf.push_str(harness);
    buf.push(':');
    buf.push_str(session_id);
}

/// One chat as the palette ranker reads it: what the palette's chats page showed and searched
/// (its title, its folder with `~` for the home folder, and the harness and folder as keywords),
/// and its frecency key (`chat:<key>`, the palette row's id the choice history is kept under).
pub fn rank_entry(
    key: &str,
    title: Option<&str>,
    untitled: &str,
    cwd: Option<&str>,
    harness: &str,
    home: Option<&str>,
) -> cmux_palette_ranker::Entry {
    let subtitle = cwd.map(|cwd| match home_relative_suffix(cwd, home) {
        Some(rest) => {
            let mut out = String::with_capacity(1 + rest.len());
            out.push('~');
            out.push_str(rest);
            out
        }
        None => cwd.to_owned(),
    });
    let mut keywords = Vec::with_capacity(1 + usize::from(cwd.is_some()));
    keywords.push(harness.to_owned());
    if let Some(cwd) = cwd {
        keywords.push(cwd.to_owned());
    }
    let mut frecency_key = String::with_capacity(5 + key.len());
    frecency_key.push_str("chat:");
    frecency_key.push_str(key);
    cmux_palette_ranker::Entry {
        title: title.filter(|t| !t.is_empty()).unwrap_or(untitled).to_owned(),
        keywords,
        subtitle,
        frecency_key: Some(frecency_key),
        ..Default::default()
    }
}

/// The indexes of `entries` the palette ranker finds for `query`, best match first, all of them,
/// with the client's choice history (`frecency` at `now`) as the palette ranked with it.
pub fn ranked(
    query: &str,
    entries: Vec<cmux_palette_ranker::Entry>,
    history: Option<(f64, cmux_palette_ranker::Frecency)>,
) -> Vec<usize> {
    let count = i64::try_from(entries.len()).unwrap_or(i64::MAX);
    let request = rank_request(query, Some(entries), count, history);
    // Every entry is in section 0, so this is the ranker's own order; kept stable by position.
    let mut rows = Vec::new();
    for section in cmux_palette_ranker::rank_request(&request) {
        rows.reserve(section.rows.len());
        rows.extend(section.rows.into_iter().map(|row| row.index));
    }
    rows
}

/// A request for every one of `count` entries the query finds, without highlights.
fn rank_request(
    query: &str,
    entries: Option<Vec<cmux_palette_ranker::Entry>>,
    count: i64,
    history: Option<(f64, cmux_palette_ranker::Frecency)>,
) -> cmux_palette_ranker::RankRequest {
    let (now, frecency) =
        history.map_or((None, None), |(now, frecency)| (Some(now), Some(frecency)));
    cmux_palette_ranker::RankRequest {
        operation: "rank".to_owned(),
        query: Some(query.to_owned()),
        frecency,
        now,
        row_limit: Some(count),
        highlight_limit: Some(0),
        entries,
        ..Default::default()
    }
}

/// The palette ranker with the last keystroke's entries installed, so the next keystroke ranks
/// without folding every title again and, when it extends the query, scores only the chats the
/// shorter query could still lead to (`cmux_palette_ranker::Ranker`). A keystroke that finds
/// other entries (a chat renamed, added, filtered differently) installs them first. Each query
/// window keeps its own (keyed by `spec.window`), so two windows open at once (the sidebar and the
/// palette) do not install over each other on every update; past [`TITLE_RANKER_WINDOWS`] windows
/// it starts over.
#[derive(Default)]
pub struct TitleRanker {
    held: std::sync::Mutex<HashMap<String, Held>>,
}

/// The windows a [`TitleRanker`] keeps a ranker for; a new window past it clears the rest.
pub(crate) const TITLE_RANKER_WINDOWS: usize = 8;

struct Held {
    version: i64,
    entry_count: usize,
    /// Exact length-prefixed packed representation of the installed entries' ranked fields
    /// (`title`, `keywords`, `subtitle`, `frecency_key`). One contiguous buffer avoids retaining a
    /// duplicate `Vec<Entry>` and lets warm keystrokes verify identity in a single zero-allocation
    /// pass over borrowed chat fields.
    signature: Vec<u8>,
    ranker: cmux_palette_ranker::Ranker,
}

fn push_u32(out: &mut Vec<u8>, v: usize) {
    out.extend_from_slice(&(u32::try_from(v).unwrap_or(u32::MAX)).to_le_bytes());
}

fn push_str(out: &mut Vec<u8>, s: &str) {
    push_u32(out, s.len());
    out.extend_from_slice(s.as_bytes());
}

fn push_opt_str(out: &mut Vec<u8>, s: Option<&str>) {
    match s {
        Some(s) => {
            out.push(1);
            push_str(out, s);
        }
        None => out.push(0),
    }
}

fn encode_entries_signature(entries: &[cmux_palette_ranker::Entry]) -> Vec<u8> {
    let est_bytes: usize = 4 + entries
        .iter()
        .map(|e| {
            16 + e.title.len()
                + e.keywords.iter().map(|k| 4 + k.len()).sum::<usize>()
                + e.subtitle.as_ref().map_or(0, |s| 4 + s.len())
                + e.frecency_key.as_ref().map_or(0, |s| 4 + s.len())
        })
        .sum::<usize>();
    let mut out = Vec::with_capacity(est_bytes);
    push_u32(&mut out, entries.len());
    for entry in entries {
        push_str(&mut out, &entry.title);
        push_u32(&mut out, entry.keywords.len());
        for kw in &entry.keywords {
            push_str(&mut out, kw);
        }
        push_opt_str(&mut out, entry.subtitle.as_deref());
        push_opt_str(&mut out, entry.frecency_key.as_deref());
    }
    out
}

struct SigCursor<'a>(&'a [u8]);

impl<'a> SigCursor<'a> {
    fn take_u8(&mut self) -> Option<u8> {
        let (&first, rest) = self.0.split_first()?;
        self.0 = rest;
        Some(first)
    }

    fn take_u32(&mut self) -> Option<usize> {
        let (head, rest) = self.0.split_at_checked(4)?;
        self.0 = rest;
        Some(u32::from_le_bytes([head[0], head[1], head[2], head[3]]) as usize)
    }

    fn expect_str(&mut self, s: &str) -> bool {
        let Some(len) = self.take_u32() else { return false };
        if len != s.len() {
            return false;
        }
        let Some((head, rest)) = self.0.split_at_checked(len) else { return false };
        self.0 = rest;
        head == s.as_bytes()
    }

    fn expect_parts(&mut self, parts: &[&str]) -> bool {
        let total: usize = parts.iter().map(|p| p.len()).sum();
        let Some(len) = self.take_u32() else { return false };
        if len != total {
            return false;
        }
        let Some((mut head, rest)) = self.0.split_at_checked(len) else { return false };
        self.0 = rest;
        for part in parts {
            let bytes = part.as_bytes();
            let Some((seg, next)) = head.split_at_checked(bytes.len()) else { return false };
            if seg != bytes {
                return false;
            }
            head = next;
        }
        true
    }

    #[cfg(all(test, acpmux_tests_rest))]
    fn expect_opt_str(&mut self, s: Option<&str>) -> bool {
        match (self.take_u8(), s) {
            (Some(0), None) => true,
            (Some(1), Some(s)) => self.expect_str(s),
            _ => false,
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
fn matches_entries_signature(sig: &[u8], entries: &[cmux_palette_ranker::Entry]) -> bool {
    let mut cur = SigCursor(sig);
    if cur.take_u32() != Some(entries.len()) {
        return false;
    }
    for entry in entries {
        if !cur.expect_str(&entry.title) || cur.take_u32() != Some(entry.keywords.len()) {
            return false;
        }
        for kw in &entry.keywords {
            if !cur.expect_str(kw) {
                return false;
            }
        }
        if !cur.expect_opt_str(entry.subtitle.as_deref())
            || !cur.expect_opt_str(entry.frecency_key.as_deref())
        {
            return false;
        }
    }
    cur.0.is_empty()
}

fn matches_chats_signature(
    sig: &[u8],
    candidates: &[&IndexedChat],
    untitled: &str,
    home: Option<&str>,
) -> bool {
    let mut cur = SigCursor(sig);
    if cur.take_u32() != Some(candidates.len()) {
        return false;
    }
    for chat in candidates {
        let entry = &chat.entry;
        let title = entry.title.as_deref().filter(|t| !t.is_empty()).unwrap_or(untitled);
        let harness = entry.harness.id();
        let cwd = entry.cwd.as_deref();
        if !cur.expect_str(title) || cur.take_u32() != Some(1 + usize::from(cwd.is_some())) {
            return false;
        }
        if !cur.expect_str(harness) {
            return false;
        }
        if let Some(cwd) = cwd
            && !cur.expect_str(cwd)
        {
            return false;
        }
        match cwd {
            None => {
                if cur.take_u8() != Some(0) {
                    return false;
                }
            }
            Some(cwd) => {
                if cur.take_u8() != Some(1) {
                    return false;
                }
                let ok = match home_relative_suffix(cwd, home) {
                    Some(rest) => cur.expect_parts(&["~", rest]),
                    None => cur.expect_str(cwd),
                };
                if !ok {
                    return false;
                }
            }
        }
        if cur.take_u8() != Some(1)
            || !cur.expect_parts(&["chat:", harness, ":", &entry.session_id])
        {
            return false;
        }
    }
    cur.0.is_empty()
}

fn run_installed_rank(
    held: &Held,
    query: &str,
    history: Option<(f64, cmux_palette_ranker::Frecency)>,
) -> Vec<usize> {
    let count = i64::try_from(held.entry_count).unwrap_or(i64::MAX);
    let (now, frecency) =
        history.map_or((None, None), |(now, frecency)| (Some(now), Some(frecency)));
    let request = cmux_palette_ranker::RankRequest {
        operation: "rank".to_owned(),
        version: Some(held.version),
        query: Some(query.to_owned()),
        frecency,
        now,
        row_limit: Some(count),
        highlight_limit: Some(0),
        ..Default::default()
    };
    let mut rows = Vec::new();
    for section in held.ranker.rank(&request).unwrap_or_default() {
        rows.reserve(section.rows.len());
        rows.extend(section.rows.into_iter().map(|row| row.index));
    }
    rows
}

impl TitleRanker {
    /// [`ranked`], reusing what `window`'s last call installed when `entries` are the same.
    #[cfg(all(test, acpmux_tests_rest))]
    pub fn rank(
        &self,
        window: &str,
        query: &str,
        entries: Vec<cmux_palette_ranker::Entry>,
        history: Option<(f64, cmux_palette_ranker::Frecency)>,
    ) -> Vec<usize> {
        let mut windows = self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !windows.contains_key(window) && windows.len() >= TITLE_RANKER_WINDOWS {
            windows.clear();
        }
        let hit =
            windows.get(window).is_some_and(|h| matches_entries_signature(&h.signature, &entries));
        if !hit {
            let version = windows.get(window).map_or(0, |h| h.version + 1);
            let entry_count = entries.len();
            let signature = encode_entries_signature(&entries);
            let mut ranker = cmux_palette_ranker::Ranker::new();
            ranker.install(version, entries);
            windows.insert(window.to_owned(), Held { version, entry_count, signature, ranker });
        }
        let Some(h) = windows.get(window) else { return Vec::new() };
        run_installed_rank(h, query, history)
    }

    /// [`Self::rank`] directly over borrowed [`IndexedChat`] candidates: on a cache hit (the warm
    /// keystroke path), verifies the candidate list against the packed signature without
    /// allocating any [`cmux_palette_ranker::Entry`] structs or per-chat strings.
    fn rank_chats(
        &self,
        window: &str,
        query: &str,
        candidates: &[&IndexedChat],
        untitled: &str,
        home: Option<&str>,
        history: Option<(f64, cmux_palette_ranker::Frecency)>,
    ) -> Vec<usize> {
        let mut windows = self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !windows.contains_key(window) && windows.len() >= TITLE_RANKER_WINDOWS {
            windows.clear();
        }
        let hit = windows
            .get(window)
            .is_some_and(|h| matches_chats_signature(&h.signature, candidates, untitled, home));
        if !hit {
            let version = windows.get(window).map_or(0, |h| h.version + 1);
            let mut key_buf = String::with_capacity(64);
            let mut entries = Vec::with_capacity(candidates.len());
            for chat in candidates {
                let entry = &chat.entry;
                write_key_text(&mut key_buf, entry.harness.id(), &entry.session_id);
                entries.push(rank_entry(
                    &key_buf,
                    entry.title.as_deref(),
                    untitled,
                    entry.cwd.as_deref(),
                    entry.harness.id(),
                    home,
                ));
            }
            let entry_count = entries.len();
            let signature = encode_entries_signature(&entries);
            let mut ranker = cmux_palette_ranker::Ranker::new();
            ranker.install(version, entries);
            windows.insert(window.to_owned(), Held { version, entry_count, signature, ranker });
        }
        let Some(h) = windows.get(window) else { return Vec::new() };
        run_installed_rank(h, query, history)
    }
}

/// The rows of `spec` in `index`: one walk of the index in its order (newest first) that stops
/// once the window is full and one more chat passes; a value is built only for a chat the filter
/// and the exclusions pass.
pub fn rows(
    spec: &WindowSpec,
    index: &ChatIndex,
    activity: &ChatActivity,
    text: Option<&ChatText>,
) -> WindowRows {
    let decorated = |chat: &IndexedChat| row_value(chat, activity);
    if let Some(keys) = &spec.keys {
        let rows = keys
            .iter()
            .filter_map(|text| {
                let chat = index.get(&parse_key(text)?)?;
                Some((text.clone(), decorated(chat)))
            })
            .collect();
        return WindowRows { rows, ..WindowRows::default() };
    }
    if let Some(query) = &spec.query {
        return ranked_rows(spec, query, index, activity, text);
    }
    let mut window = WindowRows::default();
    // The index's kept order: a window that stops at its page reads the page, not every chat.
    for chat in index.newest_first() {
        if !spec.filter.matches(chat) {
            continue;
        }
        let key = key_text(&chat.entry.key());
        if spec.exclude.contains(&key) {
            continue;
        }
        if spec.top_level && activity.has_parent(&key) {
            // Past the page too: one that unfolds there makes `hasMore` true.
            window.folded.insert(key);
            continue;
        }
        if window.rows.len() == spec.filter.limit {
            window.has_more = true;
            if !spec.count {
                // The first chat past the page: folding it may make `hasMore` false.
                window.folded.insert(key);
                break;
            }
            // Counted only: no value is built for a chat past the page.
            *window.total.get_or_insert(window.rows.len()) += 1;
            continue;
        }
        window.rows.push((key, decorated(chat)));
    }
    if spec.count {
        window.total.get_or_insert(window.rows.len());
    }
    window
}

/// A query window: every chat the filter and the exclusions pass, ranked by the palette ranker,
/// then (with `content`) the others whose text holds the query's words, newest first; the first
/// `limit` of them and the total that matched. The ranker reads each chat's cheap rank entry; a
/// row value (the entry serialized, its activity cloned) is built only for a row the window
/// shows, so a keystroke builds at most `limit` of them however many chats match.
// perf-hot: 150ms chats-window-query (p95 per keystroke over 2,000 chats)
fn ranked_rows(
    spec: &WindowSpec,
    query: &str,
    index: &ChatIndex,
    activity: &ChatActivity,
    text: Option<&ChatText>,
) -> WindowRows {
    let home = dirs::home_dir().map(|home| home.to_string_lossy().trim_end_matches('/').to_owned());
    let mut candidates: Vec<&IndexedChat> = Vec::new();
    let mut folded = HashSet::new();
    let need_key = !spec.exclude.is_empty() || spec.top_level;
    let mut key_buf = String::with_capacity(if need_key || spec.content { 64 } else { 0 });
    for chat in index.newest_first() {
        if !spec.filter.matches(chat) {
            continue;
        }
        if need_key {
            write_key_text(&mut key_buf, chat.entry.harness.id(), &chat.entry.session_id);
            if spec.exclude.contains(&key_buf) {
                continue;
            }
            if spec.top_level && activity.has_parent(&key_buf) {
                // Every one: one that unfolds counts in `total` (`WindowState::shows_activity_of`).
                folded.insert(key_buf.clone());
                continue;
            }
        }
        candidates.push(chat);
    }
    let history = spec.history.as_ref().map(|h| (h.now, h.frecency.clone()));
    let order = match text {
        Some(text) => text.titles().rank_chats(
            &spec.window,
            query,
            &candidates,
            &spec.untitled,
            home.as_deref(),
            history,
        ),
        None => {
            let mut entries = Vec::with_capacity(candidates.len());
            for chat in &candidates {
                let entry = &chat.entry;
                write_key_text(&mut key_buf, entry.harness.id(), &entry.session_id);
                entries.push(rank_entry(
                    &key_buf,
                    entry.title.as_deref(),
                    &spec.untitled,
                    entry.cwd.as_deref(),
                    entry.harness.id(),
                    home.as_deref(),
                ));
            }
            ranked(query, entries, history)
        }
    };
    let mut total = order.len();
    let mut rows: Vec<Row> = order
        .iter()
        .take(spec.filter.limit)
        .filter_map(|&i| candidates.get(i).copied())
        .map(|chat| (key_text(&chat.entry.key()), row_value(chat, activity)))
        .collect();
    let needle = text.filter(|_| spec.content).zip(Needle::of_words(spec.words.clone()).ok());
    let mut filling = false;
    if let Some((text, needle)) = needle {
        filling = !text.filled();
        let found = text.search(&needle);
        if !found.is_empty() {
            let mut titled = vec![false; candidates.len()];
            for i in order {
                if let Some(slot) = titled.get_mut(i) {
                    *slot = true;
                }
            }
            // The candidates are in the index's order: newest first.
            for (i, chat) in candidates.iter().enumerate() {
                if titled[i] {
                    continue;
                }
                write_key_text(&mut key_buf, chat.entry.harness.id(), &chat.entry.session_id);
                let Some(hit) = found.get(key_buf.as_str()) else { continue };
                total += 1;
                if rows.len() >= spec.filter.limit {
                    continue;
                }
                let mut value = row_value(chat, activity);
                if let (Some(said), Some(object)) =
                    (ChatText::hit(hit, &needle), value.as_object_mut())
                {
                    object.insert("match".into(), said);
                }
                rows.push((key_buf.clone(), value));
            }
        }
    }
    WindowRows { rows, has_more: total > spec.filter.limit, total: Some(total), filling, folded }
}

/// What a window last sent its client, so the next message is a diff against it.
#[derive(Debug)]
pub struct WindowState {
    pub spec: WindowSpec,
    revision: u64,
    /// None until the window's first message: that one sends every row.
    sent: Option<WindowRows>,
    /// When the first tag its last rows read expires (`ChatActivity::expires_at`): past it, any
    /// activity change recomputes the window, as every one did before activity was skipped.
    expires_at: Option<u64>,
}

impl WindowState {
    /// A new window, or a window whose spec changed: its next message sends every row. The
    /// revision goes on from `revision`, so a client never takes an older message for a newer.
    pub fn new(spec: WindowSpec, revision: u64) -> Self {
        Self { spec, revision, sent: None, expires_at: None }
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The expiry of the activity the window's rows were read with (`expires_at`).
    pub fn read_with(&mut self, activity: &ChatActivity) {
        self.expires_at = activity.expires_at();
    }

    /// Whether an activity record of `kind` on a session that continues chat `chat` (None: a
    /// session with no indexed chat) may change what this window shows, so its connection's
    /// windows are recomputed (`server/chat_windows.rs`). A chat's activity changes its own row
    /// (its `attention`, `preview`, `parent`) and, in a `topLevel` window, whether it is folded
    /// under its parent; never the index order or the filter. So a window recomputes for a chat
    /// it shows, names as a row's parent, folded or read past its page, and for a `tags` or
    /// `purged` record (a parent's tags or its going decide whether its children fold). A
    /// `topLevel` window that ranks a query or counts its total reads every chat's fold, and
    /// keeps every chat it folded: there a chat counts when `folds_now` (whether it folds under
    /// a parent now) says its fold moved, or the window shows it or names it as a row's parent.
    /// Before, every status, turn and permission record of any session recomputed every window
    /// of every connection: with ~3,000 chats, each read the whole index; and a ranked or counted
    /// window still recomputed on every record of any chat (Leo 2026-11-04: "never ...
    /// acceptable ... linear time growth degradation").
    pub fn shows_activity_of(
        &self,
        chat: Option<&str>,
        kind: &str,
        folds_now: &mut dyn FnMut() -> bool,
    ) -> bool {
        let Some(sent) = &self.sent else { return true };
        if matches!(kind, "tags" | "purged")
            || self.expires_at.is_some_and(|at| crate::store::now_ms() >= at)
        {
            return true;
        }
        let Some(chat) = chat else { return false };
        let shown = || {
            sent.rows.iter().any(|(key, value)| {
                key == chat || value.get("parent").and_then(Value::as_str) == Some(chat)
            })
        };
        if self.spec.top_level && (self.spec.query.is_some() || self.spec.count) {
            // `folded` holds every chat it folded (`rows`, `ranked_rows`), so a fold that stays
            // moves no row and no `total`.
            return sent.folded.contains(chat) != folds_now() || shown();
        }
        sent.folded.contains(chat) || shown()
    }

    /// The `_acpmux/chats_window_changed` params that bring the client from what it was sent to
    /// `next`, or None when it shows nothing new. The first message is `full` (every row); every
    /// later one is a diff: the window's keys in order and the rows whose value changed.
    pub fn next(&mut self, next: WindowRows) -> Option<Value> {
        let keys: Vec<&str> = next.rows.iter().map(|(key, _)| key.as_str()).collect();
        let message = match &self.sent {
            None => {
                let rows: Vec<&Value> = next.rows.iter().map(|(_, value)| value).collect();
                json!({"full": true, "keys": keys, "rows": rows})
            }
            Some(sent) => {
                if *sent == next {
                    // Nothing to send, but which chats fold within the page may have changed: a
                    // later activity change of one of them must still recompute the window.
                    if let Some(sent) = self.sent.as_mut() {
                        sent.folded = next.folded;
                    }
                    return None;
                }
                let before: HashMap<&str, &Value> =
                    sent.rows.iter().map(|(key, value)| (key.as_str(), value)).collect();
                let changed: Vec<&Value> = next
                    .rows
                    .iter()
                    .filter(|(key, value)| before.get(key.as_str()) != Some(&value))
                    .map(|(_, value)| value)
                    .collect();
                json!({"full": false, "keys": keys, "rows": changed})
            }
        };
        self.revision = self.revision.saturating_add(1);
        let mut message = message;
        if let Some(object) = message.as_object_mut() {
            object.insert("window".into(), json!(self.spec.window));
            object.insert("gen".into(), json!(self.spec.generation));
            object.insert("revision".into(), json!(self.revision));
            object.insert("hasMore".into(), json!(next.has_more));
            if let Some(total) = next.total {
                object.insert("total".into(), json!(total));
            }
            if next.filling {
                object.insert("filling".into(), json!(true));
            }
        }
        self.sent = Some(next);
        Some(message)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "window_scale_tests.rs"]
mod scale_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "window_tests.rs"]
mod tests;
