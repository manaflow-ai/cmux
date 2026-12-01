//! The daemon's log keeps a line that repeats, not every repeat.
//!
//! A few call sites filled the log. One profile of a laggy laptop (2026-11-30) had a 15 MB
//! `daemon.log` plus 34 MB rotated the same day. In its last 20,000 lines one Connect ticket
//! warning came 2,773 times, the silence budget lines about 3,000, a flapping peer's link lines
//! (open, connected, ready, disconnected, restarting) about 3,500, a reader's byte bound 506 and
//! an agent launch's missing credential 649. Each of those lines was formatted, queued and
//! written, and it buried the lines around it.
//!
//! Now [`Repeats`] lets each call site (and, for a line with a `peer` field, each peer) log at
//! most [`Policy::burst`] lines a [`Policy::window`] (5 lines a 5 minutes: past the first five,
//! about a line a minute). It holds back the rest and counts them.
//! When that call site logs again after the window, or when any line comes after the window,
//! one line at the held-back lines' level says how many were held back and quotes the first
//! one. A held-back line is never formatted. `ACPMUX_LOG_REPEATS=off` turns it off;
//! `ACPMUX_LOG_REPEATS=N` lets N lines through a window.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::hash::{Hash as _, Hasher as _};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use tracing::callsite::Identifier;
use tracing::field::{Field, Visit};
use tracing::{Event, Level, Subscriber};
use tracing_subscriber::layer::{Context, Layer};

/// How many lines a call site may log in a window before the rest are held back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Policy {
    pub burst: u32,
    pub window: Duration,
}

impl Default for Policy {
    fn default() -> Self {
        Self { burst: 5, window: Duration::from_secs(300) }
    }
}

impl Policy {
    /// The policy `ACPMUX_LOG_REPEATS` names: `None` when it says `off` (or `0`).
    pub fn from_env() -> Option<Self> {
        Self::parse(std::env::var("ACPMUX_LOG_REPEATS").ok().as_deref())
    }

    fn parse(value: Option<&str>) -> Option<Self> {
        match value.map(str::trim) {
            None | Some("") => Some(Self::default()),
            Some("off" | "0") => None,
            Some(n) => match n.parse::<u32>() {
                Ok(burst) => Some(Self { burst, ..Self::default() }),
                Err(_) => Some(Self::default()),
            },
        }
    }
}

/// The lines an entry holds back in its current window.
#[derive(Debug, Default)]
struct Held {
    count: u64,
    /// The first held-back line's message and level.
    first: Option<(String, Level)>,
}

#[derive(Debug)]
struct Entry {
    started: Instant,
    seen: u32,
    held: Held,
    /// Where the line is logged, for the summary.
    site: &'static str,
    /// The `peer` field's value, for the summary.
    peer: Option<String>,
}

/// What one call site and peer logs under.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Key {
    site: Identifier,
    /// A hash of the `peer` field's value: no allocation for a line already seen.
    peer: Option<u64>,
}

fn peer_hash(peer: &str) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    peer.hash(&mut hasher);
    hasher.finish()
}

/// What [`Repeats::admit`] decided for one line.
#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    Let,
    /// Held back; the caller hands the line's message over only for the first one a window.
    Hold {
        first: bool,
    },
}

#[derive(Debug, Default)]
struct State {
    entries: HashMap<Key, Entry>,
    next_sweep: Option<Instant>,
    /// Lines held back since the start, by call site and peer: `perfSlots.logRepeaters`.
    totals: HashMap<Key, Total>,
}

/// One call site's (and peer's) held-back lines since the daemon started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Total {
    pub site: &'static str,
    pub peer: Option<String>,
    pub held: u64,
}

/// The most call sites (and peers) [`Repeats::top`] keeps totals for; past it a new one is
/// counted only in `daemon.log.suppressed`, so the map stays bounded whatever logs.
pub const TOTALS_CAP: usize = 256;

/// The counts, for a report: lines let through, lines held back, summaries said.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Counts {
    pub let_through: u64,
    pub held: u64,
    pub summaries: u64,
}

/// Where summary lines go: the log's writer (`log_sink::Sink::write_line`) in the daemon.
pub type Out = Arc<dyn Fn(Vec<u8>) + Send + Sync>;

/// The per-call-site limiter: a `tracing_subscriber` layer whose `event_enabled` holds a repeat
/// back before any layer formats it.
pub struct Repeats {
    policy: Policy,
    state: Mutex<State>,
    let_through: AtomicU64,
    held: AtomicU64,
    summaries: AtomicU64,
    out: Out,
}

impl Repeats {
    pub fn new(policy: Policy, out: Out) -> Arc<Self> {
        Arc::new(Self {
            policy,
            state: Mutex::default(),
            let_through: AtomicU64::new(0),
            held: AtomicU64::new(0),
            summaries: AtomicU64::new(0),
            out,
        })
    }

    /// This limiter's held-back lines are the ones [`say_pending`] says and [`counts`] reports.
    pub fn install(self: &Arc<Self>) {
        let _ = INSTALLED.set(self.clone());
    }

    pub fn counts(&self) -> Counts {
        Counts {
            let_through: self.let_through.load(Ordering::Relaxed),
            held: self.held.load(Ordering::Relaxed),
            summaries: self.summaries.load(Ordering::Relaxed),
        }
    }

    /// Decides one line of `site` (for `peer`) at `now`. The summaries of windows that ended
    /// are said first, in order, before the caller logs the line.
    pub fn admit(
        &self,
        site: &Identifier,
        name: &'static str,
        peer: Option<&str>,
        now: Instant,
    ) -> Verdict {
        let mut said = Vec::new();
        let verdict = {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.next_sweep.is_none_or(|due| now >= due) {
                self.sweep(&mut state, now, &mut said);
                state.next_sweep = Some(now + self.policy.window);
            }
            let key = Key { site: site.clone(), peer: peer.map(peer_hash) };
            let entry = state.entries.entry(key).or_insert_with(|| Entry {
                started: now,
                seen: 0,
                held: Held::default(),
                site: name,
                peer: peer.map(str::to_owned),
            });
            if now.saturating_duration_since(entry.started) >= self.policy.window {
                if let Some(line) = summary(entry, self.policy.window) {
                    said.push(line);
                }
                entry.started = now;
                entry.seen = 0;
                entry.held = Held::default();
            }
            entry.seen = entry.seen.saturating_add(1);
            if entry.seen <= self.policy.burst {
                Verdict::Let
            } else {
                entry.held.count += 1;
                let first = entry.held.count == 1;
                let total = if state.totals.len() < TOTALS_CAP {
                    Some(state.totals.entry(key_of(site, peer)).or_insert_with(|| Total {
                        site: name,
                        peer: peer.map(str::to_owned),
                        held: 0,
                    }))
                } else {
                    state.totals.get_mut(&key_of(site, peer))
                };
                if let Some(total) = total {
                    total.held = total.held.saturating_add(1);
                }
                Verdict::Hold { first }
            }
        };
        self.say(said);
        match verdict {
            Verdict::Let => self.let_through.fetch_add(1, Ordering::Relaxed),
            Verdict::Hold { .. } => {
                crate::perf_slots::slot::LOG_SUPPRESSED.add(1);
                self.held.fetch_add(1, Ordering::Relaxed)
            }
        };
        verdict
    }

    /// The `n` call sites (and peers) that held back the most lines since the start, most first.
    pub fn top(&self, n: usize) -> Vec<Total> {
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let mut totals: Vec<Total> = state.totals.values().cloned().collect();
        totals.sort_by(|a, b| b.held.cmp(&a.held).then_with(|| a.site.cmp(b.site)));
        totals.truncate(n);
        totals
    }

    /// Keeps the first held-back line's message for its window's summary.
    pub fn note_first(&self, site: &Identifier, peer: Option<&str>, level: Level, message: String) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let key = Key { site: site.clone(), peer: peer.map(peer_hash) };
        if let Some(entry) = state.entries.get_mut(&key) {
            entry.held.first.get_or_insert((message, level));
        }
    }

    /// Says the summary of every window that ended by `now` and forgets idle call sites.
    fn sweep(&self, state: &mut State, now: Instant, said: &mut Vec<Vec<u8>>) {
        let window = self.policy.window;
        state.entries.retain(|_, entry| {
            if now.saturating_duration_since(entry.started) < window {
                return true;
            }
            if let Some(line) = summary(entry, window) {
                said.push(line);
            }
            false
        });
    }

    /// Says every summary held so far, whatever its window: before the daemon exits.
    pub fn say_all(&self) {
        let mut said = Vec::new();
        {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            for entry in state.entries.values_mut() {
                if let Some(line) = summary(entry, self.policy.window) {
                    said.push(line);
                }
                entry.held = Held::default();
            }
        }
        self.say(said);
    }

    fn say(&self, said: Vec<Vec<u8>>) {
        if said.is_empty() {
            return;
        }
        self.summaries.fetch_add(said.len() as u64, Ordering::Relaxed);
        for line in said {
            (self.out)(line);
        }
    }
}

/// The line that says how many of `entry`'s lines its window held back, in the log's own format.
fn summary(entry: &Entry, window: Duration) -> Option<Vec<u8>> {
    if entry.held.count == 0 {
        return None;
    }
    let (message, level) =
        entry.held.first.clone().unwrap_or_else(|| (String::from("(no message)"), Level::INFO));
    use tracing_subscriber::fmt::time::{FormatTime, SystemTime};
    let mut line = String::new();
    let _ = SystemTime.format_time(&mut tracing_subscriber::fmt::format::Writer::new(&mut line));
    let peer = entry.peer.as_deref().map(|p| format!(" peer={p}")).unwrap_or_default();
    let _ = writeln!(
        line,
        " {level:>5}{peer} held back {} more lines like this in {}s ({}; it logged more than {} a window): {}",
        entry.held.count,
        window.as_secs(),
        entry.site,
        entry.seen.saturating_sub(u32::try_from(entry.held.count).unwrap_or(u32::MAX)),
        clip(&message),
    );
    Some(line.into_bytes())
}

/// The most of a held-back line's message a summary quotes.
const QUOTE_CHARS: usize = 240;

fn clip(message: &str) -> String {
    let one_line = message.replace('\n', " ");
    match one_line.char_indices().nth(QUOTE_CHARS) {
        Some((at, _)) => format!("{}...", &one_line[..at]),
        None => one_line,
    }
}

/// A line's `peer` field, written into a buffer the thread reuses.
struct PeerInto<'a>(&'a mut String, bool);

impl Visit for PeerInto<'_> {
    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "peer" {
            self.0.push_str(value);
            self.1 = true;
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if field.name() == "peer" {
            let _ = write!(self.0, "{value:?}");
            self.1 = true;
        }
    }
}

/// A line's message, for the first held-back line of a window.
#[derive(Default)]
struct MessageOf(Option<String>);

impl Visit for MessageOf {
    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.0 = Some(value.to_owned());
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if field.name() == "message" {
            self.0 = Some(format!("{value:?}"));
        }
    }
}

thread_local! {
    static PEER: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}

fn site_name(event: &Event<'_>) -> &'static str {
    let meta = event.metadata();
    meta.module_path().or(meta.file()).unwrap_or_else(|| meta.name())
}

/// The layer: put it outermost (`subscriber.with(layer)`), so a line it holds back reaches no
/// other layer.
pub struct RepeatLayer(pub Arc<Repeats>);

impl<S: Subscriber> Layer<S> for RepeatLayer {
    fn event_enabled(&self, event: &Event<'_>, _ctx: Context<'_, S>) -> bool {
        if event.metadata().fields().field("peer").is_none() {
            return self.decide(event, None);
        }
        PEER.with(|buf| match buf.try_borrow_mut() {
            Ok(mut buf) => {
                buf.clear();
                let mut into = PeerInto(&mut buf, false);
                event.record(&mut into);
                let found = into.1;
                self.decide(event, found.then_some(buf.as_str()))
            }
            // A line logged while this thread decides another (a `Debug` impl that logs).
            Err(_) => true,
        })
    }
}

impl RepeatLayer {
    fn decide(&self, event: &Event<'_>, peer: Option<&str>) -> bool {
        let meta = event.metadata();
        let site = meta.callsite();
        match self.0.admit(&site, site_name(event), peer, Instant::now()) {
            Verdict::Let => true,
            Verdict::Hold { first } => {
                if first {
                    let mut message = MessageOf::default();
                    event.record(&mut message);
                    self.0.note_first(&site, peer, *meta.level(), message.0.unwrap_or_default());
                }
                false
            }
        }
    }
}

static INSTALLED: OnceLock<Arc<Repeats>> = OnceLock::new();

/// Says the installed limiter's held-back counts now: the daemon calls it before its last flush.
pub fn say_pending() {
    if let Some(repeats) = INSTALLED.get() {
        repeats.say_all();
    }
}

fn key_of(site: &Identifier, peer: Option<&str>) -> Key {
    Key { site: site.clone(), peer: peer.map(peer_hash) }
}

/// `perfSlots.logRepeaters` in `daemon status`: the call sites that held back the most lines
/// since the daemon started, as `[{site, peer, held}]`; empty with the limiter off.
pub fn repeaters(n: usize) -> serde_json::Value {
    let top = INSTALLED.get().map(|repeats| repeats.top(n)).unwrap_or_default();
    serde_json::Value::Array(
        top.into_iter()
            .map(|t| serde_json::json!({"site": t.site, "peer": t.peer, "held": t.held}))
            .collect(),
    )
}

/// The installed limiter's counts, if one is installed.
pub fn counts() -> Option<Counts> {
    INSTALLED.get().map(|repeats| repeats.counts())
}

/// `gauges.log` in `daemon status` (and `cmux app perf doctor`'s daemon row): what the log wrote
/// and what the limiter held back since the daemon started. Two reads a window apart give the
/// log's lines and bytes a minute.
pub fn status() -> serde_json::Value {
    let written = crate::log_sink::written();
    let counts = counts();
    serde_json::json!({
        "linesWritten": written.map(|w| w.0),
        "bytesWritten": written.map(|w| w.1),
        "linesDropped": written.map(|w| w.2),
        "repeats": counts.map(|c| serde_json::json!({
            "on": true,
            "letThrough": c.let_through,
            "heldBack": c.held,
            "summaries": c.summaries,
        })).unwrap_or_else(|| serde_json::json!({"on": false})),
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "log_repeats_tests.rs"]
mod tests;
