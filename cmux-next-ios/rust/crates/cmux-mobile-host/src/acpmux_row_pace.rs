//! The other chats' rows to a phone, at a low rate (2026-12-10).
//!
//! acpmux tells a watcher of every change of every chat with the chat's whole row
//! (`_acpmux/session_changed`, 2 to 12 KB): a status, a turn's start, a usage count, a streamed
//! chunk's preview (kind `row`). A working chat changes several times a second, so a Mac with a
//! few busy chats sent its phone 50 to 170 KB/s of rows, minute after minute, while the phone sat
//! on its Workspaces screen, and everything else on the link waited behind them (Aziz's Mac, about
//! 900 chats, 2026-12-10; the chats' own journals grew by 1.6 KB/s in those minutes).
//!
//! A row is the chat's whole state, not a change to apply: a newer one says all an older one did.
//! So this host sends a chat's row at most once per [`RowPace::every`]. The first change after a
//! quiet spell goes at once; while the chat keeps changing, each newer row replaces the one held,
//! and the held one goes when the interval ends. Nothing is lost: the last state always arrives,
//! at most one interval late.
//!
//! A chat the phone attached (`_acpmux/attach`, until its `_acpmux/detach`) streams as before:
//! its events are never touched, and its rows that open or end a turn or change its status go at
//! once. Only its rows that refresh counters while it works ([`attached_held_kind`]: a chunk's
//! preview, usage, running commands) go at most once per [`ATTACHED_EVERY`]. The phone never
//! detaches, so every chat opened since the channel began counts as attached; each such row is
//! the chat's whole detail, tens of KB on a long chat, one per record of a running turn.
//!
//! Never held:
//! - a row whose kind says something happened that a screen or a notification waits on (a turn's
//!   result or error, an ask, a purge, a new chat, the queue): [`held_kind`] lists the kinds that
//!   only refresh the row. Such a row goes at once and takes the place of the one held;
//! - a row that carries `rowSeq` (to a phone that asked acpmux for row patches,
//!   `sessionChangedDelta`): the next patch builds on exactly that row;
//! - anything that is not a row.
//!
//! It needs nothing from the phone or from acpmux, so every phone in the field gets it from a Mac
//! with this host. A phone that wants every row (a screen that draws a live preview of chats it
//! did not attach) opens the channel with `args.rowPaceMs = 0`; another number is the interval.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use serde_json::Value;

/// A chat's row at most once per this, unless the phone or the environment says otherwise.
pub const DEFAULT_EVERY: Duration = Duration::from_millis(3000);
/// The longest interval a phone may ask for.
const MOST: Duration = Duration::from_secs(30);
/// Past this many bytes of held rows, all of them go now (a Mac with thousands of busy chats).
const HELD_BYTES_MOST: usize = 2 << 20;
/// How acpmux starts every row notice (acpmux `server/outbound.rs`): what is not one is never parsed.
const ROW_PREFIX: &str = r#"{"jsonrpc":"2.0","method":"_acpmux/session_changed""#;

/// Whether a row of this kind only refreshes what a list shows of the chat, so the next row of
/// the chat can stand in for it. Every other kind goes at once.
pub fn held_kind(kind: &str) -> bool {
    matches!(
        kind,
        "row"
            | "status"
            | "turn_started"
            | "usage_stats"
            | "process_update"
            | "subagents_running"
            | "subagents_working"
            | "git"
            | "commands"
            | "tools"
            | "config"
            | "cold_archive"
            | "time_breakdown"
    )
}

/// An attached chat's rows of these kinds at most once per this.
pub const ATTACHED_EVERY: Duration = Duration::from_millis(1000);

/// The kinds of an attached chat's rows that wait: counters that move while it works. Its
/// status and its turn's start go at once, so the open chat's running state never lags.
pub fn attached_held_kind(kind: &str) -> bool {
    held_kind(kind) && !matches!(kind, "status" | "turn_started")
}

/// What a channel's rows cost and saved, for its closing log line.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Stats {
    /// Rows sent (at once or after their interval), and their bytes.
    pub sent: u64,
    pub sent_bytes: u64,
    /// Rows a newer row of the same chat replaced, and their bytes: what the phone was spared.
    pub replaced: u64,
    pub replaced_bytes: u64,
}

struct Held {
    due: Instant,
    text: String,
}

pub struct RowPace {
    every: Duration,
    /// The chats the phone attached on this channel.
    attached: HashSet<String>,
    /// When each chat's row last went.
    sent: HashMap<String, Instant>,
    held: HashMap<String, Held>,
    held_bytes: usize,
    stats: Stats,
}

impl RowPace {
    pub fn new(every: Duration) -> Self {
        Self {
            every: every.min(MOST),
            attached: HashSet::new(),
            sent: HashMap::new(),
            held: HashMap::new(),
            held_bytes: 0,
            stats: Stats::default(),
        }
    }

    /// The pace of a channel opened with `args`: its `rowPaceMs`, else `CMUX_MOBILE_ROW_PACE_MS`,
    /// else [`DEFAULT_EVERY`]. 0 sends every row as it comes.
    pub fn for_channel(args: &Value) -> Self {
        let asked = args.get("rowPaceMs").and_then(Value::as_u64);
        let env = std::env::var("CMUX_MOBILE_ROW_PACE_MS").ok().and_then(|v| v.parse::<u64>().ok());
        Self::new(asked.or(env).map_or(DEFAULT_EVERY, Duration::from_millis))
    }

    pub fn every(&self) -> Duration {
        self.every
    }

    pub fn stats(&self) -> Stats {
        self.stats
    }

    /// A request the phone sent: an attach or a detach says which chats it shows.
    pub fn note_request(&mut self, text: &str) {
        if self.every.is_zero() || !(text.contains("_acpmux/attach") || text.contains("_acpmux/detach")) {
            return;
        }
        let Ok(value) = serde_json::from_str::<Value>(text) else { return };
        let requests = match &value {
            Value::Array(items) => items.iter().collect::<Vec<_>>(),
            other => vec![other],
        };
        for request in requests {
            let Some(session) =
                request.get("params").and_then(|p| p.get("sessionId")).and_then(Value::as_str)
            else {
                continue;
            };
            match request.get("method").and_then(Value::as_str) {
                Some("_acpmux/attach") => {
                    self.attached.insert(session.to_owned());
                    // Its row held from before the attach is older than the attach's reply.
                    if let Some(held) = self.held.remove(session) {
                        self.held_bytes = self.held_bytes.saturating_sub(held.text.len());
                        self.replaced(held.text.len());
                    }
                }
                Some("_acpmux/detach") => {
                    self.attached.remove(session);
                }
                _ => {}
            }
        }
    }

    fn replaced(&mut self, bytes: usize) {
        self.stats.replaced += 1;
        self.stats.replaced_bytes += bytes as u64;
    }

    fn sending(&mut self, bytes: usize) {
        self.stats.sent += 1;
        self.stats.sent_bytes += bytes as u64;
    }

    /// A message from acpmux for the phone: `Some` to send it now, `None` when it is a row that
    /// waits for its chat's interval ([`Self::flush`] gives it back).
    pub fn take(&mut self, text: String, now: Instant) -> Option<String> {
        if self.every.is_zero() || !text.starts_with(ROW_PREFIX) {
            return Some(text);
        }
        let Some((chat, kind)) = row_of(&text) else { return Some(text) };
        let attached = self.attached.contains(&chat);
        let every = if attached { self.every.min(ATTACHED_EVERY) } else { self.every };
        let waits = if attached { attached_held_kind(&kind) } else { held_kind(&kind) };
        if !waits {
            // It says all the held row did, and something a screen waits on: now.
            if let Some(held) = self.held.remove(&chat) {
                self.held_bytes = self.held_bytes.saturating_sub(held.text.len());
                self.replaced(held.text.len());
            }
            self.sending(text.len());
            self.sent.insert(chat, now);
            return Some(text);
        }
        if let Some(held) = self.held.get_mut(&chat) {
            let old = std::mem::replace(&mut held.text, text);
            self.held_bytes = self.held_bytes.saturating_sub(old.len()) + held.text.len();
            self.replaced(old.len());
            return None;
        }
        match self.sent.get(&chat) {
            Some(last) if now.saturating_duration_since(*last) < every => {
                self.held_bytes += text.len();
                self.held.insert(chat, Held { due: *last + every, text });
                None
            }
            _ => {
                self.sending(text.len());
                self.sent.insert(chat, now);
                Some(text)
            }
        }
    }

    /// When the next held row is due: now when too much is held.
    pub fn due(&self, now: Instant) -> Option<Instant> {
        if self.held_bytes > HELD_BYTES_MOST {
            return Some(now);
        }
        self.held.values().map(|held| held.due).min()
    }

    /// The held rows that are due, oldest first (all of them when too much is held).
    pub fn flush(&mut self, now: Instant) -> Vec<String> {
        let all = self.held_bytes > HELD_BYTES_MOST;
        let mut due: Vec<(Instant, String)> = self
            .held
            .iter()
            .filter(|(_, held)| all || held.due <= now)
            .map(|(chat, held)| (held.due, chat.clone()))
            .collect();
        due.sort();
        let mut out = Vec::with_capacity(due.len());
        for (_, chat) in due {
            let Some(held) = self.held.remove(&chat) else { continue };
            self.held_bytes = self.held_bytes.saturating_sub(held.text.len());
            self.sending(held.text.len());
            self.sent.insert(chat, now);
            out.push(held.text);
        }
        // A chat quiet for an interval starts over: its next row goes at once.
        let every = self.every;
        let held = &self.held;
        self.sent.retain(|chat, last| held.contains_key(chat) || now.saturating_duration_since(*last) < every);
        out
    }
}

/// A row notice's chat (its id here, qualified for another machine's) and its kind.
fn row_of(text: &str) -> Option<(String, String)> {
    let value = serde_json::from_str::<Value>(text).ok()?;
    let params = value.get("params")?;
    // A row a patch will build on (`rowSeq`, to a phone that asked for `sessionChangedDelta`):
    // the phone must hold exactly this one, so it is never replaced.
    if params.get("rowSeq").is_some() {
        return None;
    }
    let chat = params
        .get("qualifiedSessionId")
        .or_else(|| params.get("sessionId"))
        .and_then(Value::as_str)?
        .to_owned();
    let kind = params.get("kind").and_then(Value::as_str).unwrap_or_default().to_owned();
    Some((chat, kind))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(chat: &str, kind: &str, seq: u64) -> String {
        format!(
            r#"{{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{{"sessionId":"{chat}","kind":"{kind}","recordKind":"{kind}","seq":{seq},"session":{{"sessionId":"{chat}","preview":"word {seq}"}}}}}}"#
        )
    }

    fn seq(text: &str) -> u64 {
        serde_json::from_str::<Value>(text).unwrap()["params"]["seq"].as_u64().unwrap()
    }

    const EVERY: Duration = Duration::from_millis(3000);

    #[test]
    fn a_streaming_chat_sends_one_row_an_interval_and_always_its_last() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        let mut sent = Vec::new();
        // 20 rows a second for 10 s, as a chat whose agent streams text.
        for i in 0..200u64 {
            let now = start + Duration::from_millis(i * 50);
            sent.extend(pace.flush(now).iter().map(|t| seq(t)));
            if let Some(text) = pace.take(row("a", "row", i), now) {
                sent.push(seq(&text));
            }
        }
        let end = start + Duration::from_secs(14);
        assert_eq!(pace.due(end).map(|at| at <= end), Some(true));
        sent.extend(pace.flush(end).iter().map(|t| seq(t)));
        assert_eq!(sent.first(), Some(&0), "the first change goes at once");
        assert_eq!(sent.last(), Some(&199), "the last state always arrives");
        assert!(sent.len() <= 5, "one row an interval, not 200: {sent:?}");
        assert!(sent.windows(2).all(|w| w.first() < w.last()), "in order: {sent:?}");
        let stats = pace.stats();
        assert_eq!(stats.sent + stats.replaced, 200);
        assert_eq!(pace.due(end), None, "nothing is left held");
    }

    #[test]
    fn a_quiet_chat_s_change_goes_at_once() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        assert!(pace.take(row("a", "status", 1), start).is_some());
        let later = start + Duration::from_secs(4);
        assert!(pace.flush(later).is_empty());
        assert!(pace.take(row("a", "status", 2), later).is_some());
    }

    #[test]
    fn a_turn_s_result_goes_at_once_and_replaces_the_held_row() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        assert!(pace.take(row("a", "row", 1), start).is_some());
        assert!(pace.take(row("a", "row", 2), start + Duration::from_millis(100)).is_none());
        let done = pace.take(row("a", "turn_result", 3), start + Duration::from_millis(200));
        assert_eq!(done.as_deref().map(seq), Some(3));
        // The older row never follows the newer one.
        assert!(pace.flush(start + Duration::from_secs(10)).is_empty());
        for kind in ["permission_request", "permission_resolved", "purged", "created", "queue", "turn_error", "user_message"] {
            assert!(!held_kind(kind), "{kind}");
        }
    }

    #[test]
    fn the_attached_chat_s_status_goes_at_once_and_its_counters_once_a_second() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        pace.note_request(r#"{"jsonrpc":"2.0","id":4,"method":"_acpmux/attach","params":{"sessionId":"open"}}"#);
        for i in 0..10 {
            assert!(pace.take(row("open", "status", i), start).is_some());
            assert!(pace.take(row("open", "turn_started", i), start).is_some());
        }
        // Counters: the first at once, then one a second, the last always.
        let at = start + Duration::from_secs(5);
        assert!(pace.take(row("open", "row", 20), at).is_some());
        assert!(pace.take(row("open", "usage_stats", 21), at).is_none());
        assert!(pace.take(row("open", "row", 22), at + Duration::from_millis(500)).is_none());
        assert!(pace.flush(at + Duration::from_millis(900)).is_empty());
        let due = pace.flush(at + Duration::from_millis(1000));
        assert_eq!(due.iter().map(|t| seq(t)).collect::<Vec<_>>(), vec![22]);
        // Another chat waits the whole interval.
        assert!(pace.take(row("other", "row", 1), at).is_some());
        assert!(pace.take(row("other", "row", 2), at).is_none());
        assert!(pace.flush(at + Duration::from_millis(2900)).is_empty());
        assert_eq!(pace.flush(at + Duration::from_millis(3000)).len(), 1);
        pace.note_request(r#"{"jsonrpc":"2.0","id":5,"method":"_acpmux/detach","params":{"sessionId":"open"}}"#);
        let later = at + Duration::from_secs(10);
        assert!(pace.take(row("open", "status", 30), later).is_some());
        assert!(pace.take(row("open", "status", 31), later).is_none(), "detached: a chat like any other");
    }

    #[test]
    fn chats_are_paced_apart_and_what_is_not_a_row_passes() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        assert!(pace.take(row("a", "row", 1), start).is_some());
        assert!(pace.take(row("b", "row", 1), start).is_some());
        assert!(pace.take(row("a", "row", 2), start).is_none());
        let event = r#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"a"}}"#;
        assert_eq!(pace.take(event.to_owned(), start).as_deref(), Some(event));
        let reply = r#"{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}"#;
        assert_eq!(pace.take(reply.to_owned(), start).as_deref(), Some(reply));
        let peer = r#"{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{"sessionId":"a","qualifiedSessionId":"mac2:a","kind":"row","seq":9}}"#;
        assert!(pace.take(peer.to_owned(), start).is_some(), "another machine's chat of the same id is its own");
    }

    #[test]
    fn a_row_a_patch_builds_on_is_never_held() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        let based = |seq: u64| {
            format!(r#"{{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{{"sessionId":"a","kind":"row","seq":{seq},"rowSeq":{seq}}}}}"#)
        };
        for i in 0..5 {
            assert!(pace.take(based(i), start).is_some());
        }
        let patch = r#"{"jsonrpc":"2.0","method":"_acpmux/session_patch","params":{"sessionId":"a","rowSeq":6,"baseRowSeq":5,"patch":{}}}"#;
        assert!(pace.take(patch.to_owned(), start).is_some());
    }

    #[test]
    fn zero_sends_every_row() {
        let mut pace = RowPace::new(Duration::ZERO);
        let start = Instant::now();
        for i in 0..5 {
            assert!(pace.take(row("a", "row", i), start).is_some());
        }
        assert_eq!(pace.due(start), None);
        assert_eq!(RowPace::for_channel(&serde_json::json!({"rowPaceMs": 0})).every(), Duration::ZERO);
        assert_eq!(RowPace::for_channel(&serde_json::json!({"rowPaceMs": 500})).every(), Duration::from_millis(500));
        assert_eq!(RowPace::for_channel(&serde_json::json!({"rowPaceMs": 999_999})).every(), MOST);
    }

    #[test]
    fn too_much_held_goes_now() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        let pad = "x".repeat(8 << 10);
        for i in 0..400 {
            let chat = format!("c{i}");
            let big = |seq: u64| {
                format!(r#"{{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{{"sessionId":"{chat}","kind":"row","seq":{seq},"pad":"{pad}"}}}}"#)
            };
            assert!(pace.take(big(1), start).is_some());
            assert!(pace.take(big(2), start).is_none());
        }
        assert_eq!(pace.due(start), Some(start));
        assert_eq!(pace.flush(start).len(), 400);
    }
}
