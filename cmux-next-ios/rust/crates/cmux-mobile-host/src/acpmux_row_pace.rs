//! The rows of chats that are not on the phone's screen, at a low rate (2026-12-10).
//!
//! acpmux tells a watcher of every change of every chat with the chat's whole row
//! (`_acpmux/session_changed`, 2 to 12 KB): a status, a turn's start, a usage count, a streamed
//! chunk's preview (kind `row`). A working chat changes several times a second, so a Mac with a
//! few busy chats sent its phone 50 to 170 KB/s of rows, minute after minute, while the phone sat
//! on its Workspaces screen, and everything else on the link waited behind them (Aziz's Mac, about
//! 900 chats, 2026-12-10; the chats' own journals grew by 1.6 KB/s in those minutes).
//!
//! A row is the chat's whole state, not a change to apply: a newer one says all an older one did.
//! So this host sends the row of a chat that is not open on the phone at most once per
//! [`RowPace::every`]. The first change after a quiet spell goes at once; while the chat keeps
//! changing, each newer row replaces the one held, and the held one goes when the interval ends.
//! Nothing is lost: the last state always arrives, at most one interval late.
//!
//! The open chat is a realtime stream (Aziz, 2026-12-11): nothing of it waits, neither its events
//! (never touched here) nor any of its rows. Which chats are open:
//! - a phone that says so (`_cmux/open_chats {sessionIds}`, a request this host answers itself
//!   and never passes to acpmux; sent whenever a chat gains its first reader or loses its last,
//!   and when the link comes up): exactly the chats it names, so two chats side by side are both
//!   open and a chat it left is paced again. A chat it names whose row is held gets that row at
//!   once ([`RowPace::note_hint`]);
//! - a phone that never says (every build before this one): every chat it attached on this
//!   channel (`_acpmux/attach`, until its `_acpmux/detach`, which no phone sends). So no phone in
//!   the field sees its open chat paced.
//!
//! Never held, whatever the chat:
//! - a row whose kind says something happened that a screen or a notification waits on (a turn's
//!   result or error, an ask, a purge, a new chat, the queue): [`held_kind`] lists the kinds that
//!   only refresh the row. Such a row goes at once and takes the place of the one held;
//! - a row whose chat reads differently to a person than the last row sent of it ([`attention`]:
//!   its status, its indicator, its pending asks, its last turn): a turn that ended, one that
//!   needs the user, one that failed, whatever kind the row came as. Feed, Needs You and the
//!   list's running marks follow these;
//! - a row that carries `rowSeq` (to a phone that asked acpmux for row patches,
//!   `sessionChangedDelta`): the next patch builds on exactly that row;
//! - anything that is not a row.
//!
//! It needs nothing from acpmux, so every phone in the field gets it from a Mac with this host.
//! A phone that wants every row opens the channel with `args.rowPaceMs = 0`; another number is
//! the interval.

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

/// What a person reads of a chat without opening it, as one number: a row that differs here
/// from the last one sent of its chat is news (a turn ended, an ask is pending, it failed) and
/// never waits.
fn attention(session: Option<&Value>) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    let field = |value: Option<&Value>| match value {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(text)) => text.clone(),
        Some(other) => other.to_string(),
    };
    let last = session.and_then(|s| s.get("lastTurn"));
    for name in ["status", "indicator", "pendingPermissions"] {
        field(session.and_then(|s| s.get(name))).hash(&mut hasher);
    }
    for name in ["turnId", "status", "endedAt", "errorText"] {
        field(last.and_then(|l| l.get(name))).hash(&mut hasher);
    }
    hasher.finish()
}

/// The phone's request that names its open chats; this host answers it.
pub const OPEN_CHATS: &str = "_cmux/open_chats";
/// The most chats a phone may name open (two side by side and the Chief today).
const OPEN_MOST: usize = 64;
/// Past this many chats, what was last sent of each is forgotten (their next rows wait their turn).
const SHOWN_MOST: usize = 50_000;

/// What a channel's rows cost and saved, for its closing log line.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Stats {
    /// Rows sent (at once or after their interval), and their bytes.
    pub sent: u64,
    pub sent_bytes: u64,
    /// Rows a newer row of the same chat replaced, and their bytes: what the phone was spared.
    pub replaced: u64,
    pub replaced_bytes: u64,
    /// How often the phone said which chats are open, and how many it named last.
    pub told: u64,
    pub open: u64,
}

struct Held {
    due: Instant,
    text: String,
    attention: u64,
}

/// A row notice's chat, kind and what a person reads of it.
struct RowHead {
    /// Its id here, qualified for another machine's.
    chat: String,
    /// Its bare id, as a phone may name it.
    id: String,
    kind: String,
    attention: u64,
}

pub struct RowPace {
    every: Duration,
    /// The chats the phone attached on this channel.
    attached: HashSet<String>,
    /// The chats the phone said are open, once it said so (`_cmux/open_chats`).
    open: Option<HashSet<String>>,
    /// What a person reads of each chat's last sent row ([`attention`]).
    shown: HashMap<String, u64>,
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
            open: None,
            shown: HashMap::new(),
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

    /// The phone's word on which chats are open, when `text` is that request: `Some` (never
    /// passed on to acpmux) with the reply to send it, if it asked for one. A chat named open
    /// whose row is held gets it now: the row is due at `now`.
    pub fn note_hint(&mut self, text: &str, now: Instant) -> Option<Option<String>> {
        if !text.contains(OPEN_CHATS) {
            return None;
        }
        let value = serde_json::from_str::<Value>(text).ok()?;
        if value.get("method").and_then(Value::as_str) != Some(OPEN_CHATS) {
            return None;
        }
        let open: HashSet<String> = value
            .get("params")
            .and_then(|p| p.get("sessionIds"))
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .take(OPEN_MOST)
            .map(str::to_owned)
            .collect();
        for held in self.held.iter_mut().filter(|(chat, _)| open.contains(*chat)).map(|(_, held)| held) {
            held.due = now;
        }
        self.stats.told += 1;
        self.stats.open = open.len() as u64;
        self.open = Some(open);
        Some(
            value
                .get("id")
                .filter(|id| !id.is_null())
                .map(|id| serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {}}).to_string()),
        )
    }

    /// Whether the phone shows this chat now: as it said, else every chat it attached.
    fn is_open(&self, head: &RowHead) -> bool {
        let chats = self.open.as_ref().unwrap_or(&self.attached);
        chats.contains(&head.chat) || chats.contains(&head.id)
    }

    fn shown(&mut self, chat: &str, attention: u64) {
        if self.shown.len() >= SHOWN_MOST && !self.shown.contains_key(chat) {
            self.shown.clear();
        }
        self.shown.insert(chat.to_owned(), attention);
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
        let Some(head) = row_of(&text) else { return Some(text) };
        // The open chat is a realtime stream; so is anything a person would read as news.
        let news = self.shown.get(&head.chat).is_some_and(|shown| *shown != head.attention);
        let waits = held_kind(&head.kind) && !news && !self.is_open(&head);
        let RowHead { chat, attention, .. } = head;
        if !waits {
            // It says all the held row did: now, and the held one never follows it.
            if let Some(held) = self.held.remove(&chat) {
                self.held_bytes = self.held_bytes.saturating_sub(held.text.len());
                self.replaced(held.text.len());
            }
            self.sending(text.len());
            self.shown(&chat, attention);
            self.sent.insert(chat, now);
            return Some(text);
        }
        if let Some(held) = self.held.get_mut(&chat) {
            let old = std::mem::replace(&mut held.text, text);
            held.attention = attention;
            self.held_bytes = self.held_bytes.saturating_sub(old.len()) + held.text.len();
            self.replaced(old.len());
            return None;
        }
        let every = self.every;
        match self.sent.get(&chat) {
            Some(last) if now.saturating_duration_since(*last) < every => {
                self.held_bytes += text.len();
                self.held.insert(chat, Held { due: *last + every, text, attention });
                None
            }
            _ => {
                self.sending(text.len());
                self.shown(&chat, attention);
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
            self.shown(&chat, held.attention);
            self.sent.insert(chat, now);
            out.push(held.text);
        }
        // A chat quiet for an interval starts over: its next row goes at once.
        let every = self.every;
        let held = &self.held;
        self.sent
            .retain(|chat, last| held.contains_key(chat) || now.saturating_duration_since(*last) < every);
        out
    }
}

fn row_of(text: &str) -> Option<RowHead> {
    let value = serde_json::from_str::<Value>(text).ok()?;
    let params = value.get("params")?;
    // A row a patch will build on (`rowSeq`, to a phone that asked for `sessionChangedDelta`):
    // the phone must hold exactly this one, so it is never replaced.
    if params.get("rowSeq").is_some() {
        return None;
    }
    let id = params.get("sessionId").and_then(Value::as_str);
    let chat = params.get("qualifiedSessionId").and_then(Value::as_str).or(id)?.to_owned();
    let kind = params.get("kind").and_then(Value::as_str).unwrap_or_default().to_owned();
    Some(RowHead {
        id: id.unwrap_or(&chat).to_owned(),
        chat,
        kind,
        attention: attention(params.get("session")),
    })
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
        for kind in [
            "permission_request",
            "permission_resolved",
            "purged",
            "created",
            "queue",
            "turn_error",
            "user_message",
        ] {
            assert!(!held_kind(kind), "{kind}");
        }
    }

    fn attach(pace: &mut RowPace, chat: &str) {
        pace.note_request(&format!(
            r#"{{"jsonrpc":"2.0","id":4,"method":"_acpmux/attach","params":{{"sessionId":"{chat}"}}}}"#
        ));
    }

    fn open(pace: &mut RowPace, chats: &[&str], now: Instant) -> Option<Option<String>> {
        pace.note_hint(
            &serde_json::json!({"jsonrpc":"2.0","id":9,"method":OPEN_CHATS,"params":{"sessionIds":chats}})
                .to_string(),
            now,
        )
    }

    /// A row whose chat reads as `status` with `asks` pending asks and last turn `turn`.
    fn state(chat: &str, kind: &str, seq: u64, status: &str, asks: u64, turn: &str) -> String {
        serde_json::json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{"sessionId":chat,"kind":kind,"seq":seq,
            "session":{"sessionId":chat,"status":status,"pendingPermissions":asks,"preview":format!("word {seq}"),
                "lastTurn":{"turnId":turn,"status":"completed"}}}})
        .to_string()
    }

    const HELD_KINDS: [&str; 13] = [
        "row",
        "status",
        "turn_started",
        "usage_stats",
        "process_update",
        "subagents_running",
        "subagents_working",
        "git",
        "commands",
        "tools",
        "config",
        "cold_archive",
        "time_breakdown",
    ];

    #[test]
    fn the_open_chat_is_never_paced() {
        // A phone that never says which chats are open (every build in the field): the chat it
        // attached gets every row of every kind as it comes, 20 a second.
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        attach(&mut pace, "open");
        let mut n = 0;
        for tick in 0..100u64 {
            let now = start + Duration::from_millis(tick * 50);
            for kind in HELD_KINDS {
                n += 1;
                assert_eq!(pace.take(row("open", kind, n), now).as_deref().map(seq), Some(n), "{kind}");
            }
            assert_eq!(pace.due(now), None, "nothing of the open chat is ever held");
        }
        assert_eq!(pace.stats().replaced, 0);
        // Another chat still waits its whole interval.
        assert!(pace.take(row("other", "row", 1), start).is_some());
        assert!(pace.take(row("other", "row", 2), start).is_none());
        assert!(pace.flush(start + Duration::from_millis(2900)).is_empty());
        assert_eq!(pace.flush(start + Duration::from_millis(3000)).len(), 1);
        // The Chief's chat is a chat like any other: attached, so realtime.
        attach(&mut pace, "optchat-home-1");
        for i in 0..20 {
            assert!(pace.take(row("optchat-home-1", "row", i), start).is_some());
        }
        // Detached (no phone sends it today): paced again.
        pace.note_request(
            r#"{"jsonrpc":"2.0","id":5,"method":"_acpmux/detach","params":{"sessionId":"open"}}"#,
        );
        let later = start + Duration::from_secs(60);
        assert!(pace.take(row("open", "row", 9000), later).is_some());
        assert!(pace.take(row("open", "row", 9001), later).is_none(), "detached: a chat like any other");
    }

    #[test]
    fn open_follows_what_the_phone_says_is_on_screen() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        attach(&mut pace, "a");
        attach(&mut pace, "b");
        // The phone shows b only: a, opened earlier, is paced again.
        let reply = open(&mut pace, &["b"], start)
            .flatten()
            .and_then(|text| serde_json::from_str::<Value>(&text).ok());
        assert_eq!(reply, Some(serde_json::json!({"jsonrpc":"2.0","id":9,"result":{}})));
        for i in 0..10 {
            assert!(pace.take(row("b", "row", i), start).is_some());
        }
        assert!(pace.take(row("a", "row", 1), start).is_some());
        assert!(pace.take(row("a", "row", 2), start).is_none());
        // Switching to a mid-stream: its held row goes at once, and it streams from then on.
        let switch = start + Duration::from_millis(400);
        open(&mut pace, &["a"], switch);
        assert_eq!(pace.due(switch), Some(switch));
        assert_eq!(pace.flush(switch).iter().map(|t| seq(t)).collect::<Vec<_>>(), vec![2]);
        for i in 3..10 {
            assert!(pace.take(row("a", "row", i), switch).is_some());
        }
        // b left the screen: paced.
        assert!(pace.take(row("b", "row", 20), switch).is_none());
        // Two chats side by side (iPad, the Duo's inner screen): both open.
        let both = switch + Duration::from_millis(100);
        open(&mut pace, &["a", "b"], both);
        assert_eq!(pace.flush(both).iter().map(|t| seq(t)).collect::<Vec<_>>(), vec![20]);
        for i in 30..40 {
            assert!(pace.take(row("a", "row", i), both).is_some());
            assert!(pace.take(row("b", "row", i), both).is_some());
        }
        // Back on Workspaces: none is open.
        let none = both + Duration::from_secs(10);
        open(&mut pace, &[], none);
        assert!(pace.take(row("a", "row", 50), none).is_some());
        assert!(pace.take(row("a", "row", 51), none).is_none());
        assert!(pace.take(row("b", "row", 50), none).is_some());
        assert!(pace.take(row("b", "row", 51), none).is_none());
        // A chat opened next is attached first and named a moment later: nothing of it waits
        // more than that moment, and the row held meanwhile goes when it is named.
        attach(&mut pace, "c");
        assert!(pace.take(row("c", "row", 1), none).is_some());
        assert!(pace.take(row("c", "row", 2), none).is_none());
        open(&mut pace, &["c"], none);
        assert_eq!(pace.flush(none).iter().map(|t| seq(t)).collect::<Vec<_>>(), vec![2]);
    }

    #[test]
    fn the_phone_s_word_is_answered_here_and_never_reaches_acpmux() {
        let mut pace = RowPace::new(EVERY);
        let now = Instant::now();
        // A notification gets no reply; a request gets an empty result; both are consumed.
        assert_eq!(
            pace.note_hint(
                r#"{"jsonrpc":"2.0","method":"_cmux/open_chats","params":{"sessionIds":[]}}"#,
                now
            ),
            Some(None)
        );
        assert!(open(&mut pace, &["a"], now).is_some_and(|reply| reply.is_some()));
        assert_eq!((pace.stats().told, pace.stats().open), (2, 1));
        // Anything else passes on, also a prompt that quotes the method's name.
        assert_eq!(
            pace.note_hint(
                r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/attach","params":{"sessionId":"a"}}"#,
                now
            ),
            None
        );
        assert_eq!(
            pace.note_hint(
                r#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"text":"_cmux/open_chats"}}"#,
                now
            ),
            None
        );
        assert_eq!(pace.note_hint("_cmux/open_chats not json", now), None);
        // With pacing off it is still consumed, so an older acpmux never sees it.
        let mut off = RowPace::new(Duration::ZERO);
        assert!(open(&mut off, &["a"], now).is_some());
    }

    #[test]
    fn a_chat_that_ends_its_turn_or_needs_the_user_never_waits() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        let at = |ms: u64| start + Duration::from_millis(ms);
        // A chat not open on the phone, working: its rows are paced.
        assert!(pace.take(state("a", "row", 1, "working", 0, "t1"), at(0)).is_some());
        assert!(pace.take(state("a", "row", 2, "working", 0, "t1"), at(100)).is_none());
        assert!(pace.take(state("a", "usage_stats", 3, "working", 0, "t1"), at(200)).is_none());
        // It asks for permission, in a row of a kind that otherwise waits: at once, and the held row never follows.
        assert_eq!(pace.take(state("a", "row", 4, "working", 1, "t1"), at(300)).as_deref().map(seq), Some(4));
        assert_eq!(pace.due(at(300)), None);
        // Answered: at once.
        assert_eq!(pace.take(state("a", "row", 5, "working", 0, "t1"), at(400)).as_deref().map(seq), Some(5));
        // More of the same turn: paced.
        assert!(pace.take(state("a", "row", 6, "working", 0, "t1"), at(500)).is_none());
        // The turn ends (status, as a `status` row): at once.
        assert_eq!(pace.take(state("a", "status", 7, "idle", 0, "t1"), at(600)).as_deref().map(seq), Some(7));
        assert!(pace.flush(at(10_000)).is_empty(), "the row held before the turn ended never follows it");
        // The next turn starts within the interval: at once (the list's running mark).
        assert_eq!(
            pace.take(state("a", "turn_started", 8, "working", 0, "t1"), at(10_100)).as_deref().map(seq),
            Some(8)
        );
        // A new last turn (finished or failed), whatever kind carries it: at once.
        assert_eq!(
            pace.take(state("a", "row", 9, "working", 0, "t2"), at(10_200)).as_deref().map(seq),
            Some(9)
        );
        // What only refreshes the row still waits, and the held row's own state is what counts
        // as sent once it goes.
        assert!(pace.take(state("a", "row", 10, "working", 0, "t2"), at(10_300)).is_none());
        assert_eq!(pace.flush(at(13_200)).len(), 1);
        assert!(pace.take(state("a", "row", 11, "working", 0, "t2"), at(13_300)).is_none());
        // Kinds that say something happened never wait either.
        for kind in ["permission_request", "permission_resolved", "turn_result", "turn_error", "queue"] {
            assert!(pace.take(state("a", kind, 12, "working", 0, "t2"), at(13_400)).is_some(), "{kind}");
        }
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
        assert!(
            pace.take(peer.to_owned(), start).is_some(),
            "another machine's chat of the same id is its own"
        );
    }

    #[test]
    fn a_row_a_patch_builds_on_is_never_held() {
        let mut pace = RowPace::new(EVERY);
        let start = Instant::now();
        let based = |seq: u64| {
            format!(
                r#"{{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{{"sessionId":"a","kind":"row","seq":{seq},"rowSeq":{seq}}}}}"#
            )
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
        assert_eq!(
            RowPace::for_channel(&serde_json::json!({"rowPaceMs": 500})).every(),
            Duration::from_millis(500)
        );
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
                format!(
                    r#"{{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{{"sessionId":"{chat}","kind":"row","seq":{seq},"pad":"{pad}"}}}}"#
                )
            };
            assert!(pace.take(big(1), start).is_some());
            assert!(pace.take(big(2), start).is_none());
        }
        assert_eq!(pace.due(start), Some(start));
        assert_eq!(pace.flush(start).len(), 400);
    }
}
