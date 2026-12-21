//! What each chat's harness spends and holds (`SessionSummary.usageStats`), read
//! from the harness's own records (Leo, 2026-10-30: "that visibility into
//! huge-blue guys was (and is?) pretty bad i feel like we can make more
//! improvements to acpmux/cmux-next"): four deputies ran plain Claude Code with
//! no autocompact cap for hours, at 290-330k tokens of context a call and 67-90
//! subagents each, and nothing in acpmux showed it.
//!
//! - Claude Code: the chat's transcript (`<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<cwd>/<sid>.jsonl`),
//!   whose `assistant` lines carry each API call's `usage` (several lines share one
//!   `message.id` and its usage: counted once) and whose `compact_boundary` lines mark
//!   compactions; and its subagents' own transcripts (`<sid>/subagents/agent-*.jsonl`),
//!   one per spawn, with a `.meta.json` that says `finished` once it ends.
//! - Codex: the rollout (`<CODEX_HOME or ~/.codex>/sessions/YYYY/MM/DD/rollout-*-<sid>.jsonl`):
//!   `token_count` events (`last_token_usage`, `model_context_window`), `compacted`
//!   items, and `spawn_agent` calls. A Codex child runs in its own thread, so its spend is
//!   its own rollout's, not the parent's.
//!
//! Cheap and incremental: a [`Tracker`] keeps each file's read offset and reads only
//! what was appended since, in bounded steps; a first read takes at most the newest
//! [`FIRST_READ_BYTES`]. A count is unknown (null), never a lower number, until the reads
//! cover the whole day: a first read cut short after the day began, a backlog left for the
//! next refresh, or a file that could not be read. Lines that cannot carry usage are skipped
//! before they are parsed. Spend is kept in minute buckets for the last day, so the 24-hour and
//! one-hour sums need no rescan. Cost is the model catalog's list price for the
//! tokens (USD per million), null when no model of the window has a price.
//!
//! A tracker outlives its daemon ([`Tracker::save_if_due`], [`Tracker::load`]): its offsets,
//! coverage and minute buckets are saved to the daemon's state folder and read back by the next
//! daemon, which reads on from where the last one stopped. Before this, each restart started
//! every chat over from its newest [`FIRST_READ_BYTES`], so a chat whose newest 256 MiB cover less
//! than a day read as unmetered (`no_counters`) for up to a day after each of the several restarts
//! an hour a build rollout makes (2026-11-28).

use crate::protocol::session::{Autocompact, UsageStats};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

const MINUTE_MS: u64 = 60_000;
pub(crate) const HOUR_MS: u64 = 60 * MINUTE_MS;
pub const DAY_MS: u64 = 24 * HOUR_MS;
/// The most of a file a first read takes: its newest bytes.
pub const FIRST_READ_BYTES: u64 = 256 << 20;
/// The most one refresh reads of one file; the rest waits for the next refresh.
const READ_STEP_BYTES: u64 = 64 << 20;
/// A Claude subagent that never said `finished` and whose transcript has not
/// changed for this long has died with its process: it is not counted live.
const LIVE_QUIET_MS: u64 = 30 * MINUTE_MS;
/// How long a transcript that was not found is left before it is looked for again.
const LOOK_AGAIN_MS: u64 = 5 * MINUTE_MS;
/// Message ids remembered per file to count a streamed message's usage once.
const RECENT_IDS: usize = 64;

/// List prices of one model, USD per million tokens (the catalog's `cost`).
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Prices {
    pub input: f64,
    pub output: f64,
    pub cache_read: f64,
    pub cache_write: f64,
}

/// What the model catalog says of each model a harness may name: its prices and context window.
#[derive(Debug, Clone, Default)]
pub struct Models(HashMap<String, (Option<Prices>, Option<u64>)>);

impl Models {
    /// The catalog's prices and windows by model id; first-party entries first.
    pub fn from_catalog(catalog: &crate::catalog::Catalog) -> Self {
        antigravity::models_from_catalog(catalog)
    }

    /// Adds `id` (a catalog key's model part); the first entry of an id wins.
    pub fn add(&mut self, id: &str, prices: Option<Prices>, window: Option<u64>) {
        self.0.entry(id.to_ascii_lowercase()).or_insert((prices, window));
    }

    fn get(&self, model: &str) -> Option<&(Option<Prices>, Option<u64>)> {
        antigravity::model_lookup(&self.0, model)
    }

    fn prices(&self, model: &str) -> Option<Prices> {
        self.get(model)?.0
    }

    fn window(&self, model: &str) -> Option<u64> {
        self.get(model)?.1
    }
}

/// What the hub knows of one chat: enough to find its harness's records.
#[derive(Debug, Clone, Default)]
pub struct Source {
    /// `claude`, `codex`, or `antigravity`; any other family has no records read here.
    pub family: String,
    pub agent_session_id: String,
    pub cwd: PathBuf,
    /// Unix ms the chat was created: where a Codex rollout is looked for first.
    pub created_at: u64,
    /// The argv this daemon last started its harness with; None when it never did (an
    /// adopted, watched or revived chat), so its launcher and autocompact are unknown.
    pub argv: Option<Vec<String>>,
    /// The env its harness starts with (profile, preset, chat store, the chat's own).
    pub env: BTreeMap<String, String>,
    /// No turn ran here, or every one ended with its agent gone before it answered (Claude Code
    /// and Codex write their transcript before any model call), and it carries no conversation
    /// from elsewhere (not adopted, watched, resumed or forked): none found means it spent nothing.
    pub unprompted: bool,
}

impl Source {
    /// The harness's own home: `CLAUDE_CONFIG_DIR` / `CODEX_HOME`, else `~/.claude` / `~/.codex`.
    fn home(&self) -> Option<PathBuf> {
        let (var, dir) = match self.family.as_str() {
            "claude" => ("CLAUDE_CONFIG_DIR", ".claude"),
            "codex" => ("CODEX_HOME", ".codex"),
            _ => return None,
        };
        let set = self.env.get(var).cloned().or_else(|| std::env::var(var).ok());
        match set.filter(|d| !d.is_empty()) {
            Some(dir) => Some(PathBuf::from(dir)),
            None => dirs::home_dir().map(|h| h.join(dir)),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Bucket {
    tokens: u64,
    by_model: BTreeMap<String, u64>,
    cache_read_by_model: BTreeMap<String, u64>,
    cost_usd: f64,
    priced: bool,
    compactions: u64,
    spawns: u64,
    /// Model calls, and of them the ones with a list price (`cost_usd` is theirs).
    calls: u64,
    priced_calls: u64,
    /// The calls' prompt tokens: what the cache served, and what it did not (input and writes).
    prompt_read: u64,
    prompt_rest: u64,
}

/// Of the day's prompt tokens (input, cache reads and cache writes), the share the prompt cache
/// served, to four places (0.9431); None with no prompt tokens. A higher share is a cheaper call:
/// a cache read costs a tenth of fresh input, and a 5-minute cache that goes cold between calls
/// writes the whole prompt again.
fn cache_read_share(day: &Bucket) -> Option<f64> {
    let total = day.prompt_read.saturating_add(day.prompt_rest);
    (total > 0).then(|| (day.prompt_read as f64 / total as f64 * 10_000.0).round() / 10_000.0)
}

/// One file read so far.
#[derive(Debug, Default, Serialize, Deserialize)]
struct Tail {
    path: PathBuf,
    offset: u64,
    /// Message ids already counted (Claude streams one message over several lines).
    recent: VecDeque<String>,
    /// Codex's running total at the last `token_count`, which repeats on rate-limit updates.
    last_total: Option<u64>,
    /// Since when (unix ms) what was read covers the file: 0 from its start; None before a read,
    /// or when a first read began mid-file at a line with no time.
    covered_from: Option<u64>,
    /// The newest time (unix ms) of a record that should have counted but could not be read
    /// (not JSON, no time, no token counts, longer than a read step): a count whose window
    /// holds it is unknown until the window starts after it.
    lost_at: Option<u64>,
    /// The read stopped inside a line longer than a read step: the next drops the rest of it.
    in_long_line: bool,
}

impl Tail {
    /// Since when (unix ms) what was read covers the file with nothing lost: 0 from its start;
    /// None before a read. A window that starts at or after it is known in full.
    fn covered_since(&self) -> Option<u64> {
        self.covered_from.map(|from| from.max(self.lost_at.unwrap_or(0)))
    }

    /// Drops the message ids kept to tell repeats: a finished subagent is never read again, so
    /// they only weigh on every save. A coordinator chat with hundreds of finished subagents kept
    /// 64 ids each, half of its 770 KB tracker, rewritten whole once a minute while it ran.
    fn forget_ids(&mut self) {
        self.recent = VecDeque::new();
    }

    /// A record that should have counted could not be read: `at` is its time, else now.
    fn lose(&mut self, at: u64) {
        self.lost_at = Some(self.lost_at.map_or(at, |lost| lost.max(at)));
    }

    /// A record was seen: a later one with the same key is its duplicate ([`classify`]).
    fn remember(&mut self, key: &Key) {
        match key {
            Key::Message(id) if !self.recent.iter().any(|seen| seen == id) => {
                if self.recent.len() == RECENT_IDS {
                    self.recent.pop_front();
                }
                self.recent.push_back(id.clone());
            }
            Key::Total(total) => self.last_total = Some(*total),
            Key::Message(_) | Key::None => {}
        }
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct Subagent {
    tail: Tail,
    /// Its first record was read and counted as a spawn.
    spawned: bool,
    /// It said `finished` and was read to its end: never read again.
    done: bool,
    live: bool,
}

/// The running state for one chat: offsets, the day's minute buckets, the last call's context.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Tracker {
    main: Option<Tail>,
    look_again_at: u64,
    subagents: HashMap<PathBuf, Subagent>,
    minutes: BTreeMap<u64, Bucket>,
    model: Option<String>,
    context_tokens: Option<u64>,
    /// When the call `context_tokens` comes from was made: an older one read later never replaces it.
    context_at: u64,
    context_window: Option<u64>,
    /// The newest call older than the window a read passed over, parsed at the read's end.
    #[serde(skip)]
    old_context: Option<Vec<u8>>,
    /// Since when (unix ms) the last refresh's reads cover every file, each read to its end:
    /// None when one was not. A count whose window starts before it is lower than the truth,
    /// so it reads as unknown; the previous UTC hour needs only that hour covered, not the day.
    covered_since: Option<u64>,
    /// When the chat's transcript was last written, while only its compressed copy is found
    /// (`FILE.jsonl.zst`): leo-workspace `tools/transcript_hygiene.py` compresses a transcript in
    /// place, keeping its mtime, only once its session is closed and the file is a day old or more.
    /// No call was made since, so the counts are known, and zero, from then on. Before this, such
    /// a closed chat had no stats at all and its machine's spend read as unmetered (2026-11-27).
    archived_since: Option<u64>,
    /// The most a first read takes and the most one refresh reads, per file (tests set them).
    #[serde(skip)]
    limits: Option<(u64, u64)>,
    /// When it was last saved or loaded, and what it had read then ([`Tracker::mark`]).
    #[serde(skip)]
    saved: Option<(u64, Mark)>,
}

/// The version of a saved tracker: one saved by a build with another reads as none, and the chat
/// is read over from its newest [`FIRST_READ_BYTES`], as before trackers were saved.
const SAVED_VERSION: u32 = 1;
/// The least time between two saves of one tracker. A save is whole (offsets and the buckets they
/// filled, together), so one older than the last read only makes the next daemon read again the
/// lines read since.
const SAVE_EVERY_MS: u64 = MINUTE_MS;

/// What a tracker has read: unchanged, a save would write what is saved.
type Mark = (Option<u64>, usize, u64, usize, Option<u64>);

#[derive(Serialize)]
struct SavedRef<'a> {
    version: u32,
    tracker: &'a Tracker,
}

#[derive(Deserialize)]
struct Saved {
    version: u32,
    tracker: Tracker,
}

impl Tracker {
    /// The tracker saved at `path` ([`Self::save_if_due`]); None when there is none, or it is
    /// not one this build reads. Its files are read on from its offsets: one that shrank since
    /// is read over from its start ([`read_new`]).
    pub fn load(path: &Path) -> Option<Tracker> {
        let bytes = std::fs::read(path).ok()?;
        let saved: Saved = serde_json::from_slice(&bytes).ok()?;
        let mut tracker = (saved.version == SAVED_VERSION).then_some(saved.tracker)?;
        tracker.saved = Some((0, tracker.mark()));
        Some(tracker)
    }

    /// Saves the tracker to `path` when it read anything since its last save and that save is
    /// [`SAVE_EVERY_MS`] old: written to a temporary file beside it, then renamed over it, so a
    /// reader finds the last whole save or this one. Returns whether it wrote.
    pub fn save_if_due(&mut self, path: &Path, now: u64) -> bool {
        let mark = self.mark();
        if let Some((at, saved)) = &self.saved
            && (*saved == mark || now < at.saturating_add(SAVE_EVERY_MS))
        {
            return false;
        }
        let Ok(bytes) = serde_json::to_vec(&SavedRef { version: SAVED_VERSION, tracker: self })
        else {
            return false;
        };
        // `home_fs::write` fills a new copy beside it and renames it over, through the held home;
        // a failed write leaves the last save and no copy behind.
        let written = path.parent().is_some_and(|dir| crate::home_fs::create_dirs(dir).is_ok())
            && crate::home_fs::write(path, &bytes).is_ok();
        if !written {
            return false;
        }
        self.saved = Some((now, mark));
        true
    }

    /// What it has read: the main file's offset, the subagents found, their offsets summed, the
    /// finished ones, and when the compressed copy was written.
    fn mark(&self) -> Mark {
        let agents = self.subagents.values();
        (
            self.main.as_ref().map(|t| t.offset),
            self.subagents.len(),
            agents.clone().fold(0_u64, |sum, a| sum.wrapping_add(a.tail.offset)),
            agents.filter(|a| a.done).count(),
            self.archived_since,
        )
    }

    /// Reads what the chat's harness appended since the last refresh and returns the stats as
    /// of `now`; None while its transcript is not found, plain or compressed.
    pub fn refresh(&mut self, source: &Source, now: u64, models: &Models) -> Option<UsageStats> {
        // The file this tracker read is gone (compressed in place to FILE.jsonl.zst, or moved):
        // start over as a new tracker would, locating it again. Holding the dead path left every
        // count null for as long as the daemon ran, so the chat read as unmetered
        // (2026-11-28: a closed chat's transcript compressed under its tracker).
        // The minutes it counted go too: a moved file is read again from its start, never twice.
        if self.main.as_ref().is_some_and(|t| !t.path.exists()) {
            *self = Tracker { limits: self.limits, ..Tracker::default() };
        }
        if self.main.is_none() && now >= self.look_again_at {
            match locate(source, ".jsonl", now) {
                Some(path) => {
                    self.main = Some(Tail { path, ..Tail::default() });
                    self.archived_since = None;
                }
                None => {
                    self.look_again_at = now.saturating_add(LOOK_AGAIN_MS);
                    self.archived_since =
                        locate(source, ".jsonl.zst", now).and_then(|p| modified_ms(&p));
                }
            }
        }
        let family = source.family.as_str();
        let limits = self.limits.unwrap_or((FIRST_READ_BYTES, READ_STEP_BYTES));
        if let Some(mut tail) = self.main.take() {
            if family == "antigravity" {
                self.refresh_antigravity(&mut tail, source, limits, now, models);
            } else {
                let codex = family == "codex";
                let read = read_new(&mut tail, limits, now, |line, tail| {
                    if codex {
                        self.codex_line(line, tail, now, models);
                    } else {
                        self.claude_line(line, tail, now, true, models);
                    }
                });
                self.covered_since = tail.covered_since().filter(|_| read);
                if !codex {
                    self.settle_context(&mut tail, now, models);
                    let subagents =
                        self.claude_subagents(&tail.path, &source.agent_session_id, now, models);
                    self.covered_since = later(self.covered_since, subagents);
                }
            }
            self.main = Some(tail);
        }
        let cutoff = now.saturating_sub(DAY_MS);
        self.minutes = self.minutes.split_off(&cutoff.saturating_sub(cutoff % MINUTE_MS));
        let window =
            self.context_window.or_else(|| self.model.as_deref().and_then(|m| models.window(m)));
        if self.main.is_none() {
            self.covered_since = Some(self.archived_since?);
        }
        Some(self.stats(source, now, window))
    }

    /// The stats a tracker loaded from its save ([`Self::load`]) gives as of `now` without
    /// reading a transcript: only while every file it read is still the length it read it to,
    /// so nothing was written since and its counts are the truth (a compressed copy found at the
    /// save counts the same, nothing having been written since). None when a file grew, shrank
    /// or went, or none was found: the pass reads those. A daemon's first read on a host too
    /// loaded for its first pass to finish in time answered every row with no `usageStats`, so
    /// every chat on it read as unmetered (2026-11-29, 43 chats of one host).
    pub fn settled(&mut self, source: &Source, now: u64, models: &Models) -> Option<UsageStats> {
        let read_to_end = |path: &Path, offset: u64| {
            std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.len() == offset)
        };
        match &self.main {
            Some(tail) => {
                if !read_to_end(&tail.path, tail.offset)
                    || !self.subagents.iter().all(|(path, a)| read_to_end(path, a.tail.offset))
                {
                    return None;
                }
            }
            None => {
                self.archived_since?;
            }
        }
        let cutoff = now.saturating_sub(DAY_MS);
        self.minutes = self.minutes.split_off(&cutoff.saturating_sub(cutoff % MINUTE_MS));
        if self.main.is_none() {
            self.covered_since = self.archived_since;
        }
        let window =
            self.context_window.or_else(|| self.model.as_deref().and_then(|m| models.window(m)));
        Some(self.stats(source, now, window))
    }

    /// What the chat spent in each UTC hour its minute buckets keep (the last day): the hour's
    /// start (unix ms) -> (tokens by model, cache reads by model). A purge keeps it after the
    /// chat and its tracker go (`hub/purged_spend.rs`).
    pub fn hours(&self) -> BTreeMap<u64, (BTreeMap<String, u64>, BTreeMap<String, u64>)> {
        let mut hours = BTreeMap::<u64, (BTreeMap<String, u64>, BTreeMap<String, u64>)>::new();
        for (minute, b) in &self.minutes {
            let (tokens, cache_reads) = hours.entry(minute - minute % HOUR_MS).or_default();
            for (into, from) in [(tokens, &b.by_model), (cache_reads, &b.cache_read_by_model)] {
                for (model, n) in from {
                    let total = into.entry(model.clone()).or_default();
                    *total = total.saturating_add(*n);
                }
            }
        }
        hours
    }

    /// Since when (unix ms) the last refresh's reads cover every file: a window that starts at
    /// or after it is known in full ([`Self::hours`] of an earlier one are lower than the truth).
    pub fn known_since(&self) -> Option<u64> {
        self.covered_since
    }

    /// The model of the chat's newest call, as its transcript names it.
    pub fn model(&self) -> Option<&str> {
        self.model.as_deref()
    }

    fn stats(&self, source: &Source, now: u64, window: Option<u64>) -> UsageStats {
        let covers = |since: u64| self.covered_since.is_some_and(|from| from <= since);
        let complete = covers(now.saturating_sub(DAY_MS));
        let known = |n: u64| complete.then_some(n);
        let rolling_from = now.saturating_sub(HOUR_MS);
        let hour_known = covers(rolling_from.saturating_sub(rolling_from % MINUTE_MS));
        let (mut day, mut hour_spawns, mut priced) = (Bucket::default(), 0_u64, false);
        let mut hourly = BTreeMap::<String, u64>::new();
        let mut cache_read_hourly = BTreeMap::<String, u64>::new();
        let mut previous_hour = BTreeMap::<String, u64>::new();
        let mut cache_read_previous_hour = BTreeMap::<String, u64>::new();
        let hour_start = now - now % HOUR_MS;
        let previous = hour_start.saturating_sub(HOUR_MS)..hour_start;
        let previous_known = covers(previous.start);
        for (minute, b) in &self.minutes {
            day.tokens = day.tokens.saturating_add(b.tokens);
            day.cost_usd += b.cost_usd;
            day.compactions = day.compactions.saturating_add(b.compactions);
            day.spawns = day.spawns.saturating_add(b.spawns);
            day.calls = day.calls.saturating_add(b.calls);
            day.priced_calls = day.priced_calls.saturating_add(b.priced_calls);
            day.prompt_read = day.prompt_read.saturating_add(b.prompt_read);
            day.prompt_rest = day.prompt_rest.saturating_add(b.prompt_rest);
            priced |= b.priced;
            let rolling = minute.saturating_add(MINUTE_MS) > now.saturating_sub(HOUR_MS);
            if rolling {
                hour_spawns = hour_spawns.saturating_add(b.spawns);
            }
            for (included, totals, cache_read_totals) in [
                (rolling, &mut hourly, &mut cache_read_hourly),
                (previous.contains(minute), &mut previous_hour, &mut cache_read_previous_hour),
            ] {
                if included {
                    for (model, tokens) in &b.by_model {
                        let total = totals.entry(model.clone()).or_default();
                        *total = total.saturating_add(*tokens);
                    }
                    for (model, tokens) in &b.cache_read_by_model {
                        let total = cache_read_totals.entry(model.clone()).or_default();
                        *total = total.saturating_add(*tokens);
                    }
                }
            }
        }
        let (autocompact, autocompact_cap) = autocompact(source);
        // Codex's children are not in its rollout: the hub fills them in (`hub/usage_view.rs`).
        let live = (matches!(source.family.as_str(), "claude" | "antigravity") && complete)
            .then(|| self.subagents.values().filter(|s| s.live).count() as u64);
        UsageStats {
            launcher: source.argv.as_deref().and_then(launcher),
            autocompact,
            autocompact_cap,
            context_tokens: self.context_tokens,
            context_window: window,
            compactions24h: known(day.compactions),
            subagents_live: live,
            subagents1h: hour_known.then_some(hour_spawns),
            subagents24h: known(day.spawns),
            tokens24h: known(day.tokens),
            tokens_by_model1h: hour_known.then_some(hourly),
            cache_read_by_model1h: hour_known.then_some(cache_read_hourly),
            tokens_by_model_previous_utc_hour: previous_known.then_some(previous_hour),
            cache_read_by_model_previous_utc_hour: previous_known
                .then_some(cache_read_previous_hour),
            // Rounded to the cent's hundredth: a sum of list prices, not a bill.
            cost_usd24h: (complete && priced).then(|| (day.cost_usd * 10_000.0).round() / 10_000.0),
            calls24h: known(day.calls),
            cache_read_share24h: cache_read_share(&day).filter(|_| complete),
            cost_per_call_usd24h: (complete && day.priced_calls > 0)
                .then(|| (day.cost_usd / day.priced_calls as f64 * 1e8).round() / 1e8),
            updated_at: now,
        }
    }

    fn bucket(&mut self, at: u64, now: u64) -> Option<&mut Bucket> {
        (at.saturating_add(DAY_MS) > now)
            .then(|| self.minutes.entry(at.saturating_sub(at % MINUTE_MS)).or_default())
    }

    fn claude_line(&mut self, line: &[u8], tail: &mut Tail, now: u64, main: bool, models: &Models) {
        if !(contains(line, b"\"assistant\"") || main && contains(line, b"compact_boundary")) {
            return escaped_kind(Harness::Claude { main }, line, tail, now);
        }
        // A line older than the window counts for nothing but, if it is the newest call, the
        // context: kept unparsed until the read ends (`settle_context`), as most of a long
        // chat's lines are, so its first read parses only the last day.
        if let Some(at) = quick_timestamp(line).filter(|at| at.saturating_add(DAY_MS) <= now) {
            // What `parse_claude_line` takes as a call: a main-loop assistant line with usage and
            // a real model (an API error Claude Code makes up names `<synthetic>`).
            let reply = contains(line, b"\"type\":\"assistant\"")
                && contains(line, b"\"input_tokens\"")
                && !contains(line, b"\"model\":\"<");
            // Seen, so a later untimed line of the same message is its duplicate, not lost.
            if reply && let Some(id) = quick_message_id(line) {
                tail.remember(&Key::Message(id));
            }
            if main && reply && !contains(line, b"\"isSidechain\":true") && at >= self.context_at {
                self.old_context = Some(line.to_vec());
            }
            return;
        }
        self.parse_claude_line(line, tail, now, main, models);
    }

    /// The newest old call a read passed over (`claude_line`) as the chat's context, unless a
    /// newer one was read.
    fn settle_context(&mut self, tail: &mut Tail, now: u64, models: &Models) {
        if let Some(line) = self.old_context.take() {
            // Its id is remembered already (`claude_line`): it is the call, not a repeat of it.
            let class = classify(Harness::Claude { main: true }, &line, &Tail::default());
            self.take(class, tail, now, models);
        }
    }

    fn parse_claude_line(
        &mut self,
        line: &[u8],
        tail: &mut Tail,
        now: u64,
        main: bool,
        models: &Models,
    ) {
        let class = classify(Harness::Claude { main }, line, tail);
        self.take(class, tail, now, models);
    }

    fn codex_line(&mut self, line: &[u8], tail: &mut Tail, now: u64, models: &Models) {
        let wanted = [&b"token_count"[..], b"\"compacted\"", b"spawn_agent", b"turn_context"];
        if !wanted.iter().any(|w| contains(line, w)) {
            return escaped_kind(Harness::Codex, line, tail, now);
        }
        let class = classify(Harness::Codex, line, tail);
        self.take(class, tail, now, models);
    }

    /// Applies one record's [`classify`]: what it counts goes in the day's buckets, what it
    /// should have counted and could not makes the day unknown (`Tail::lose`).
    fn take(&mut self, class: Class, tail: &mut Tail, now: u64, models: &Models) {
        let (at, counts) = match class {
            Class::Uncountable | Class::Duplicate => return,
            Class::Model { model } => return self.model = Some(model),
            Class::Lost { at, key } => {
                tail.remember(&key);
                return tail.lose(at.unwrap_or(now));
            }
            Class::Counted { at, counts } => (at, counts),
        };
        match counts {
            Counts::Compaction => {
                if let Some(b) = self.bucket(at, now) {
                    b.compactions = b.compactions.saturating_add(1);
                }
            }
            Counts::Spawn => {
                if let Some(b) = self.bucket(at, now) {
                    b.spawns = b.spawns.saturating_add(1);
                }
            }
            Counts::Tokens(t) => {
                tail.remember(&t.key);
                if let Some(window) = t.window {
                    self.context_window = Some(window);
                }
                if let Some(context) = t.context.filter(|_| at >= self.context_at) {
                    if t.model.is_some() {
                        self.model = t.model.clone();
                    }
                    self.context_tokens = Some(context);
                    self.context_at = at;
                }
                let model = t.model.clone().or_else(|| self.model.clone()).unwrap_or_default();
                let cost = models.prices(&model).map(|p| t.cost(&p));
                if let Some(b) = self.bucket(at, now) {
                    b.tokens = b.tokens.saturating_add(t.total);
                    let model_key = if model.is_empty() { "unknown".into() } else { model };
                    let total = b.by_model.entry(model_key.clone()).or_default();
                    *total = total.saturating_add(t.total);
                    let cache_read = b.cache_read_by_model.entry(model_key).or_default();
                    *cache_read = cache_read.saturating_add(t.cache_read);
                    b.calls = b.calls.saturating_add(1);
                    b.prompt_read = b.prompt_read.saturating_add(t.cache_read);
                    b.prompt_rest =
                        b.prompt_rest.saturating_add(t.input).saturating_add(t.cache_write);
                    if let Some(cost) = cost {
                        b.cost_usd += cost;
                        b.priced = true;
                        b.priced_calls = b.priced_calls.saturating_add(1);
                    }
                }
            }
        }
    }

    /// Claude Code's subagents: one transcript per spawn beside the chat's
    /// (`<sid>/subagents/agent-*.jsonl`); its spend is the chat's too.
    /// Since when every subagent's transcript read covers it, each read to its end (0 with none;
    /// None when one was not read whole).
    fn claude_subagents(
        &mut self,
        main: &Path,
        sid: &str,
        now: u64,
        models: &Models,
    ) -> Option<u64> {
        let dir = main.parent().map(|d| d.join(sid).join("subagents"))?;
        let entries = match std::fs::read_dir(&dir) {
            Ok(entries) => entries,
            // A chat that never started one.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Some(0),
            Err(_) => return None,
        };
        let limits = self.limits.unwrap_or((FIRST_READ_BYTES, READ_STEP_BYTES));
        let mut covered = Some(0);
        for entry in entries {
            let Ok(entry) = entry else {
                covered = None;
                continue;
            };
            let path = entry.path();
            if path.extension().is_none_or(|e| e != "jsonl") {
                continue;
            }
            let mut agent = self.subagents.remove(&path).unwrap_or_default();
            if agent.done {
                // A save from before this kept a finished subagent's ids: drop them here too.
                agent.tail.forget_ids();
                self.subagents.insert(path, agent);
                continue;
            }
            let modified = modified_ms(&path).unwrap_or(0);
            let finished = std::fs::read(path.with_extension("meta.json"))
                .ok()
                .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
                .is_some_and(|meta| meta.get("finished").and_then(Value::as_bool) == Some(true));
            if agent.tail.path.as_os_str().is_empty() {
                agent.tail.path = path.clone();
                // Older than the window: nothing in it counts; never read.
                if modified.saturating_add(DAY_MS) <= now {
                    agent.done = true;
                    self.subagents.insert(path, agent);
                    continue;
                }
            }
            let mut tail = std::mem::take(&mut agent.tail);
            let mut first = None;
            let read = read_new(&mut tail, limits, now, |line, tail| {
                if first.is_none() && !agent.spawned {
                    first = serde_json::from_slice::<Value>(line).ok().and_then(|r| timestamp(&r));
                }
                self.claude_line(line, tail, now, false, models);
            });
            if !agent.spawned
                && let Some(at) = first.or(Some(modified)).filter(|&at| at > 0)
            {
                agent.spawned = true;
                if let Some(b) = self.bucket(at, now) {
                    b.spawns = b.spawns.saturating_add(1);
                }
            }
            covered = later(covered, tail.covered_since().filter(|_| read));
            agent.tail = tail;
            agent.live = !finished && modified.saturating_add(LIVE_QUIET_MS) > now;
            agent.done = finished && read;
            if agent.done {
                agent.tail.forget_ids();
            }
            self.subagents.insert(path, agent);
        }
        covered
    }
}

/// Two reads' coverage together: the later start, or None when either is unknown.
fn later(a: Option<u64>, b: Option<u64>) -> Option<u64> {
    Some(a?.max(b?))
}

/// Which records a transcript has, and the parse that reads them.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Harness {
    /// Claude Code; `main`: the chat's own transcript, not a subagent's.
    Claude {
        main: bool,
    },
    Codex,
}

/// What one transcript record is to the usage counts ([`classify`]).
#[derive(Debug, Clone, PartialEq)]
enum Class {
    /// Carries nothing to count: another kind of record, a reply Claude Code made up
    /// (`<synthetic>`), a rate-limit update, a subagent's compaction.
    Uncountable,
    /// Repeats one already counted: a streamed message's other lines, a repeated Codex total.
    Duplicate,
    /// Should count but cannot be read: not JSON, no time, no token counts. Its time, when known,
    /// and what tells a repeat of it (a later line of the same message is a duplicate of it).
    Lost { at: Option<u64>, key: Key },
    /// Counts at `at`.
    Counted { at: u64, counts: Counts },
    /// Names the model the Codex calls after it ran on (a timed turn context): no count.
    Model { model: String },
}

#[derive(Debug, Clone, PartialEq)]
enum Counts {
    Compaction,
    Spawn,
    Tokens(Tokens),
}

impl Counts {
    /// What tells a repeat of it: only a model call has one.
    fn key(&self) -> Key {
        match self {
            Counts::Tokens(t) => t.key.clone(),
            Counts::Compaction | Counts::Spawn => Key::None,
        }
    }
}

/// One model call's tokens.
#[derive(Debug, Clone, PartialEq)]
struct Tokens {
    /// The model it names (Claude); Codex's comes from its turn context.
    model: Option<String>,
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
    /// Of `cache_write`, the hour-long writes (billed at twice the input price).
    cache_write_1h: u64,
    /// What the day's count adds.
    total: u64,
    /// The chat's context after the call; None for a subagent's call.
    context: Option<u64>,
    /// The context window the harness reported.
    window: Option<u64>,
    /// What tells a repeat of it.
    key: Key,
}

#[derive(Debug, Clone, PartialEq)]
enum Key {
    Message(String),
    Total(u64),
    None,
}

impl Tokens {
    fn cost(&self, p: &Prices) -> f64 {
        let write_5m = self.cache_write.saturating_sub(self.cache_write_1h);
        (self.input as f64 * p.input
            + self.output as f64 * p.output
            + self.cache_read as f64 * p.cache_read
            + write_5m as f64 * p.cache_write
            + self.cache_write_1h as f64 * p.input * 2.0)
            / 1e6
    }
}

/// A record's `"timestamp":"…"` found without parsing the line: Claude Code writes it on
/// every line, after the message, so the last one is the record's own.
fn quick_timestamp(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"\"timestamp\":\"";
    let rest = line.get(memchr::memmem::rfind(line, KEY)?..)?.strip_prefix(KEY)?;
    let len = memchr::memchr(b'"', rest)?;
    crate::clock_text::rfc3339_ms(std::str::from_utf8(rest.get(..len)?).ok()?)
}

/// A Claude reply's message id found without parsing the line (`"id":"msg_…"`, as the API
/// names them); None when the line names none.
fn quick_message_id(line: &[u8]) -> Option<String> {
    const KEY: &[u8] = b"\"id\":\"msg_";
    // From `msg_`, the id's own start.
    let rest = line.get(memchr::memmem::find(line, KEY)?..)?.strip_prefix(b"\"id\":\"")?;
    let len = memchr::memchr(b'"', rest)?;
    String::from_utf8(rest.get(..len)?.to_vec()).ok()
}

/// A record's field, `Null` when it has none: `record[key]` without the index (the panic ratchet).
fn field<'a>(record: &'a Value, key: &str) -> &'a Value {
    const NULL: &Value = &Value::Null;
    record.get(key).unwrap_or(NULL)
}

/// A line the parse's byte pre-filter passed over that is a counted kind written escaped
/// (`"\u0061ssistant"`; Claude Code and Codex never write one): the day it falls in is lost
/// (unknown), never a count of 0. Only a line with an escape, within the day, is parsed.
fn escaped_kind(harness: Harness, line: &[u8], tail: &mut Tail, now: u64) {
    let at = quick_timestamp(line);
    if !contains(line, b"\\u") || at.is_some_and(|at| at.saturating_add(DAY_MS) <= now) {
        return;
    }
    let Ok(record) = serde_json::from_slice::<Value>(line) else { return };
    let (kind, payload) =
        (field(&record, "type").as_str().unwrap_or_default(), field(&record, "payload"));
    let counted = match harness {
        Harness::Claude { main } => {
            kind == "assistant"
                || main && kind == "system" && field(&record, "subtype") == "compact_boundary"
        }
        Harness::Codex => {
            kind == "compacted"
                || kind == "event_msg" && field(payload, "type") == "token_count"
                || kind == "response_item" && field(payload, "name") == "spawn_agent"
        }
    };
    if counted {
        tail.lose(timestamp(&record).unwrap_or(now));
    }
}

fn timestamp(record: &Value) -> Option<u64> {
    record
        .get("timestamp")
        .or_else(|| record.get("created_at"))
        .and_then(Value::as_str)
        .and_then(crate::clock_text::rfc3339_ms)
}

fn modified_ms(path: &Path) -> Option<u64> {
    let modified = std::fs::metadata(path).ok()?.modified().ok()?;
    let since = modified.duration_since(std::time::UNIX_EPOCH).ok()?;
    u64::try_from(since.as_millis()).ok()
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    memchr::memmem::find(hay, needle).is_some()
}

/// The proleptic Gregorian date of a day count since 1970-01-01.
pub(crate) fn civil_from_days(days: u64) -> (i64, u32, u32) {
    // A day of a unix-ms time (at most ~2.1e11) always fits an i64.
    crate::clock_text::civil_from_days(i64::try_from(days).unwrap_or(i64::MAX))
}

#[path = "usage_stats_antigravity.rs"]
mod antigravity;
#[path = "usage_stats_locate.rs"]
mod locate;
#[path = "usage_stats_read.rs"]
mod read;
#[path = "usage_stats_window.rs"]
mod window;

use locate::locate;
use read::{classify, read_new};
use window::flag;
pub use window::{autocompact, claude_autocompact_unset, launcher};

#[cfg(all(test, acpmux_tests_rest))]
#[path = "usage_stats_tests.rs"]
mod tests;
