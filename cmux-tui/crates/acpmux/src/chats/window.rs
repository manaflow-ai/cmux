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
    let subtitle = cwd.map(|cwd| match under_home(cwd, home) {
        Some(rest) => format!("~{rest}"),
        None => cwd.to_owned(),
    });
    let mut keywords = vec![harness.to_owned()];
    keywords.extend(cwd.map(str::to_owned));
    cmux_palette_ranker::Entry {
        title: title.filter(|t| !t.is_empty()).unwrap_or(untitled).to_owned(),
        keywords,
        subtitle,
        frecency_key: Some(format!("chat:{key}")),
        ..Default::default()
    }
}

/// What follows `home` in `cwd` when `cwd` is `home` or a folder in it (`""` or `"/rest"`): the
/// part a subtitle shows after `~`.
fn under_home<'a>(cwd: &'a str, home: Option<&str>) -> Option<&'a str> {
    let rest = cwd.strip_prefix(home.filter(|home| !home.is_empty())?)?;
    (rest.is_empty() || rest.starts_with('/')).then_some(rest)
}

/// A chat's rank entry read in place from the index: what [`rank_entry`] would build, so a
/// keystroke compares it with the installed entry without building one (at 11,000 chats a
/// keystroke built ~100,000 strings only to find them equal to the installed ones).
struct RankView<'a> {
    harness: &'static str,
    session_id: &'a str,
    title: Option<&'a str>,
    untitled: &'a str,
    cwd: Option<&'a str>,
    home: Option<&'a str>,
}

impl<'a> RankView<'a> {
    fn of(chat: &'a IndexedChat, untitled: &'a str, home: Option<&'a str>) -> Self {
        let entry = &chat.entry;
        Self {
            harness: entry.harness.id(),
            session_id: &entry.session_id,
            title: entry.title.as_deref(),
            untitled,
            cwd: entry.cwd.as_deref(),
            home,
        }
    }

    fn build(&self) -> cmux_palette_ranker::Entry {
        rank_entry(
            &chat_key(self.harness, self.session_id),
            self.title,
            self.untitled,
            self.cwd,
            self.harness,
            self.home,
        )
    }

    /// Whether `entry` is what [`RankView::build`] makes (every field `rank_entry` sets; it
    /// leaves the rest default).
    fn is(&self, entry: &cmux_palette_ranker::Entry) -> bool {
        let title = self.title.filter(|t| !t.is_empty()).unwrap_or(self.untitled);
        let subtitle = match (entry.subtitle.as_deref(), self.cwd) {
            (None, None) => true,
            (Some(subtitle), Some(cwd)) => match under_home(cwd, self.home) {
                Some(rest) => subtitle.strip_prefix('~') == Some(rest),
                None => subtitle == cwd,
            },
            _ => false,
        };
        let key = entry
            .frecency_key
            .as_deref()
            .and_then(|key| key.strip_prefix("chat:"))
            .and_then(|key| key.strip_prefix(self.harness))
            .and_then(|key| key.strip_prefix(':'));
        entry.title == title
            && subtitle
            && key == Some(self.session_id)
            && entry.keywords.len() == 1 + usize::from(self.cwd.is_some())
            && entry.keywords.first().map(String::as_str) == Some(self.harness)
            && entry.keywords.get(1).map(String::as_str) == self.cwd
    }
}

/// A chat's key text ([`key_text`]) from its parts, without cloning its session id first.
fn chat_key(harness: &str, session_id: &str) -> String {
    let mut key = String::with_capacity(harness.len() + 1 + session_id.len());
    write_key(&mut key, harness, session_id);
    key
}

/// Writes a chat's key text into `buf`, so a walk reuses one buffer for every chat.
fn write_key(buf: &mut String, harness: &str, session_id: &str) {
    buf.clear();
    buf.push_str(harness);
    buf.push(':');
    buf.push_str(session_id);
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
    indexes(cmux_palette_ranker::rank_request(&request))
}

/// The ranked rows' entry indexes, in the ranker's order.
fn indexes(sections: Vec<cmux_palette_ranker::RankedSection>) -> Vec<usize> {
    let mut order = Vec::with_capacity(sections.iter().map(|s| s.rows.len()).sum());
    for section in sections {
        order.extend(section.rows.into_iter().map(|row| row.index));
    }
    order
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
/// The ranker holds the only copy of a window's entries (`Ranker::installed_entries`): a keystroke
/// compares the chats with them in place and builds entries only when they differ.
#[derive(Default)]
pub struct TitleRanker {
    held: std::sync::Mutex<HashMap<String, cmux_palette_ranker::Ranker>>,
}

/// The windows a [`TitleRanker`] keeps a ranker for; a new window past it clears the rest.
pub(crate) const TITLE_RANKER_WINDOWS: usize = 8;

fn same_entries(a: &[cmux_palette_ranker::Entry], b: &[cmux_palette_ranker::Entry]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b).all(|(a, b)| {
            a.title == b.title
                && a.keywords == b.keywords
                && a.subtitle == b.subtitle
                && a.frecency_key == b.frecency_key
        })
}

impl TitleRanker {
    /// [`ranked`], reusing what `window`'s last call installed when `entries` are the same.
    pub fn rank(
        &self,
        window: &str,
        query: &str,
        entries: Vec<cmux_palette_ranker::Entry>,
        history: Option<(f64, cmux_palette_ranker::Frecency)>,
    ) -> Vec<usize> {
        self.rank_with(
            window,
            query,
            move |held| match held {
                Some(held) if same_entries(held, &entries) => None,
                _ => Some(entries),
            },
            history,
        )
    }

    /// [`TitleRanker::rank`] that builds entries only when `window`'s installed ones are not the
    /// same: `entries` gets the installed entries (None when there are none) and answers None when
    /// they are the ones to rank, or the entries to install.
    fn rank_with(
        &self,
        window: &str,
        query: &str,
        entries: impl FnOnce(
            Option<&[cmux_palette_ranker::Entry]>,
        ) -> Option<Vec<cmux_palette_ranker::Entry>>,
        history: Option<(f64, cmux_palette_ranker::Frecency)>,
    ) -> Vec<usize> {
        let mut windows = self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !windows.contains_key(window) && windows.len() >= TITLE_RANKER_WINDOWS {
            windows.clear();
        }
        let (installed, fresh) = match windows.get(window).and_then(|r| r.installed_entries()) {
            Some((version, held)) => (Some(version), entries(Some(held))),
            None => (None, entries(None)),
        };
        let version = match (installed, fresh) {
            (Some(version), None) => version,
            (installed, fresh) => {
                let version = installed.map_or(0, |version| version + 1);
                let mut ranker = cmux_palette_ranker::Ranker::new();
                ranker.install(version, fresh.unwrap_or_default());
                windows.insert(window.to_owned(), ranker);
                version
            }
        };
        let Some(h) = windows.get(window) else { return Vec::new() };
        let held = h.installed_entries().map_or(0, |(_, entries)| entries.len());
        let count = i64::try_from(held).unwrap_or(i64::MAX);
        let (now, frecency) =
            history.map_or((None, None), |(now, frecency)| (Some(now), Some(frecency)));
        let request = cmux_palette_ranker::RankRequest {
            operation: "rank".to_owned(),
            version: Some(version),
            query: Some(query.to_owned()),
            frecency,
            now,
            row_limit: Some(count),
            highlight_limit: Some(0),
            ..Default::default()
        };
        indexes(h.rank(&request).unwrap_or_default())
    }

    /// The version `window`'s ranker installed, if it holds one.
    #[cfg(test)]
    pub(crate) fn version(&self, window: &str) -> Option<i64> {
        let windows = self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        windows.get(window)?.installed_entries().map(|(version, _)| version)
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
    let home = home.as_deref();
    // The walk allocates no string per chat: a chat's key is written into one buffer, and only
    // for the exclusions and folds that read it; a row's key is made for a row shown.
    let mut key = String::new();
    let mut candidates: Vec<&IndexedChat> = Vec::new();
    let mut folded = HashSet::new();
    for chat in index.newest_first() {
        if !spec.filter.matches(chat) {
            continue;
        }
        if !spec.exclude.is_empty() || spec.top_level {
            write_key(&mut key, chat.entry.harness.id(), &chat.entry.session_id);
            if spec.exclude.contains(key.as_str()) {
                continue;
            }
            if spec.top_level && activity.has_parent(&key) {
                // Every one: one that unfolds counts in `total` (`WindowState::shows_activity_of`).
                folded.insert(key.clone());
                continue;
            }
        }
        candidates.push(chat);
    }
    let untitled = spec.untitled.as_str();
    let build = || {
        candidates.iter().map(|chat| RankView::of(chat, untitled, home).build()).collect::<Vec<_>>()
    };
    let history = spec.history.as_ref().map(|h| (h.now, h.frecency.clone()));
    let order = match text {
        // The entries the window's last keystroke installed are compared with the chats in
        // place; they are built again only when a chat changed (renamed, added, filtered).
        Some(text) => text.titles().rank_with(
            &spec.window,
            query,
            |held| match held {
                Some(held)
                    if held.len() == candidates.len()
                        && candidates
                            .iter()
                            .zip(held)
                            .all(|(chat, e)| RankView::of(chat, untitled, home).is(e)) =>
                {
                    None
                }
                _ => Some(build()),
            },
            history,
        ),
        None => ranked(query, build(), history),
    };
    let row_key = |chat: &IndexedChat| chat_key(chat.entry.harness.id(), &chat.entry.session_id);
    let mut total = order.len();
    let mut rows: Vec<Row> = order
        .iter()
        .take(spec.filter.limit)
        .filter_map(|&i| candidates.get(i))
        .map(|chat| (row_key(chat), row_value(chat, activity)))
        .collect();
    let needle = text.filter(|_| spec.content).zip(Needle::of_words(spec.words.clone()).ok());
    let mut filling = false;
    if let Some((text, needle)) = needle {
        filling = !text.filled();
        let found = text.search(&needle);
        let mut titled = vec![false; candidates.len()];
        for &i in &order {
            if let Some(t) = titled.get_mut(i) {
                *t = true;
            }
        }
        // The candidates are in the index's order: newest first.
        for (i, chat) in candidates.iter().enumerate() {
            if titled.get(i).copied().unwrap_or(false) {
                continue;
            }
            write_key(&mut key, chat.entry.harness.id(), &chat.entry.session_id);
            let Some(hit) = found.get(key.as_str()) else { continue };
            total += 1;
            if rows.len() >= spec.filter.limit {
                continue;
            }
            let mut value = row_value(chat, activity);
            if let (Some(said), Some(object)) = (ChatText::hit(hit, &needle), value.as_object_mut())
            {
                object.insert("match".into(), said);
            }
            rows.push((key.clone(), value));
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
