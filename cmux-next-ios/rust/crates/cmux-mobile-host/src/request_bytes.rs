//! What each request on a `daemon` or `acpmux` channel cost the link: the bytes the
//! Mac sent back for it, by method.
//!
//! The traffic meters (`traffic.rs`) count bytes per service only, so a reconnect
//! minute that sent 17 MB of `chat` could not say whether a resend or a live stream
//! filled it. A [`RequestBytes`] per channel pairs each phone request (`id`,
//! `method`) with the reply lines that carry its `id`, and counts lines with no
//! request (notifications, daemon events) under their own `method` or `event`.
//!
//! It logs:
//! - one `request bytes` line for any single reply of [`BIG_REPLY`] bytes or more,
//!   as it goes out, with its method, the request's age and whether it came in the
//!   channel's first [`OPENING`] (a reconnect's catch-up);
//! - one `channel bytes` line when the channel ends: the [`TOP`] methods by bytes
//!   sent, with counts, split into the opening and the rest.
//!
//! Bytes are what crossed the link (after compression where the channel uses it).
//! Parsing reads only `id`, `method` and `event` and skips every other field
//! without allocating it.

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde::de::IgnoredAny;

/// A single reply this large is logged on its own.
pub const BIG_REPLY: u64 = 256 * 1024;
/// The start of a channel that counts as its catch-up after a link-up.
pub const OPENING: Duration = Duration::from_secs(60);
/// Methods named in the closing line.
pub const TOP: usize = 8;
/// Requests remembered at once; past it the oldest unanswered are forgotten.
const MAX_PENDING: usize = 4096;

#[derive(Deserialize)]
struct Head<'a> {
    #[serde(default)]
    id: Option<serde_json::Value>,
    #[serde(borrow, default)]
    method: Option<&'a str>,
    #[serde(borrow, default)]
    event: Option<&'a str>,
    #[serde(default, rename = "params")]
    _params: Option<IgnoredAny>,
}

fn head(line: &[u8]) -> Option<(Option<String>, Option<String>)> {
    let head: Head<'_> = serde_json::from_slice(line).ok()?;
    let id = head.id.and_then(|id| match id {
        serde_json::Value::String(s) => Some(s),
        serde_json::Value::Number(n) => Some(n.to_string()),
        _ => None,
    });
    Some((id, head.method.or(head.event).map(str::to_owned)))
}

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Tally {
    pub count: u64,
    pub bytes: u64,
}

#[derive(Default)]
struct State {
    pending: HashMap<String, (String, Instant)>,
    opening: HashMap<String, Tally>,
    later: HashMap<String, Tally>,
}

/// What a reply was for ([`RequestBytes::tag`]).
pub struct ReplyTag {
    name: String,
    asked: Option<Instant>,
}

/// One channel's account ([`RequestBytes::request`], [`RequestBytes::reply`]).
pub struct RequestBytes {
    service: &'static str,
    device: String,
    opened: Instant,
    state: Mutex<State>,
}

impl RequestBytes {
    pub fn new(service: &'static str, device: &str) -> Self {
        Self { service, device: device.to_owned(), opened: Instant::now(), state: Mutex::default() }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A line the phone sent (one JSON request or notification).
    pub fn request(&self, line: &[u8]) {
        let Some((Some(id), Some(method))) = head(line) else { return };
        let mut state = self.lock();
        if state.pending.len() >= MAX_PENDING
            && let Some(oldest) =
                state.pending.iter().min_by_key(|(_, (_, at))| *at).map(|(id, _)| id.clone())
        {
            state.pending.remove(&oldest);
        }
        state.pending.insert(id, (method, Instant::now()));
    }

    /// A line the Mac sent the phone: `parse` is its JSON, `wire` the bytes it took on
    /// the link (the compressed frame's length where the channel compresses).
    pub fn reply(&self, parse: &[u8], wire: usize) {
        let tag = self.tag(parse);
        self.count(tag, wire);
    }

    /// What a reply line is for: its request's method (taking the request off the
    /// pending list), else its own `method` or `event`. Read before the line is
    /// compressed and moved; [`RequestBytes::count`] adds its bytes after.
    pub fn tag(&self, parse: &[u8]) -> ReplyTag {
        let (id, method) = head(parse).unwrap_or((None, None));
        let pending = id.as_deref().and_then(|id| self.lock().pending.remove(id));
        // A request's first reply carrying its id is taken as its answer; a paged
        // answer's further pages count under their own method or as unpaired.
        match (pending, method) {
            (Some((method, at)), _) => ReplyTag { name: method, asked: Some(at) },
            (None, Some(method)) => ReplyTag { name: method, asked: None },
            (None, None) => ReplyTag { name: "(unpaired reply)".to_owned(), asked: None },
        }
    }

    /// Adds `wire` bytes sent for `tag`.
    pub fn count(&self, tag: ReplyTag, wire: usize) {
        let wire = wire as u64;
        let now = Instant::now();
        let opening = now.saturating_duration_since(self.opened) < OPENING;
        {
            let mut state = self.lock();
            let tally = if opening { &mut state.opening } else { &mut state.later };
            let entry = tally.entry(tag.name.clone()).or_default();
            entry.count += 1;
            entry.bytes += wire;
        }
        if wire >= BIG_REPLY {
            tracing::info!(
                service = self.service,
                device = self.device,
                method = tag.name,
                bytes = wire,
                asked_ms = tag.asked.map(|at| now.saturating_duration_since(at).as_millis() as u64),
                opening,
                "request bytes"
            );
        }
    }

    /// The `TOP` entries of `tally` by bytes, as `method=bytes/count` text.
    fn top(tally: &HashMap<String, Tally>) -> (u64, String) {
        let mut rows: Vec<_> = tally.iter().collect();
        rows.sort_by(|a, b| b.1.bytes.cmp(&a.1.bytes).then_with(|| a.0.cmp(b.0)));
        let total = rows.iter().map(|(_, t)| t.bytes).sum();
        let text = rows
            .iter()
            .take(TOP)
            .map(|(name, t)| format!("{name}={}/{}", t.bytes, t.count))
            .collect::<Vec<_>>()
            .join(" ");
        (total, text)
    }

    /// The opening's and the rest's tallies (tests).
    pub fn tallies(&self) -> (HashMap<String, Tally>, HashMap<String, Tally>) {
        let state = self.lock();
        (state.opening.clone(), state.later.clone())
    }
}

impl Drop for RequestBytes {
    fn drop(&mut self) {
        let state = self.lock();
        if state.opening.is_empty() && state.later.is_empty() {
            return;
        }
        let (opening_bytes, opening) = Self::top(&state.opening);
        let (later_bytes, later) = Self::top(&state.later);
        tracing::info!(
            service = self.service,
            device = self.device,
            lived_s = self.opened.elapsed().as_secs(),
            opening_bytes,
            opening = opening.as_str(),
            later_bytes,
            later = later.as_str(),
            "channel bytes"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reply_counts_under_its_requests_method() {
        let account = RequestBytes::new("acpmux", "phone");
        account.request(
            br#"{"jsonrpc":"2.0","id":7,"method":"_acpmux/attach","params":{"sessionId":"a","afterSeq":3}}"#,
        );
        account.request(br#"{"jsonrpc":"2.0","id":"w","method":"_acpmux/watch","params":{}}"#);
        account.reply(br#"{"jsonrpc":"2.0","id":7,"result":{"records":[1,2,3]}}"#, 1000);
        account.reply(br#"{"jsonrpc":"2.0","id":"w","result":{"sessions":[]}}"#, 50);
        account.reply(br#"{"jsonrpc":"2.0","method":"session/update","params":{"x":1}}"#, 20);
        account.reply(br#"{"event":"surface-output","surface":3,"data":"aGk="}"#, 30);
        account.reply(b"not json", 5);
        let (opening, later) = account.tallies();
        assert!(later.is_empty());
        assert_eq!(opening["_acpmux/attach"], Tally { count: 1, bytes: 1000 });
        assert_eq!(opening["_acpmux/watch"], Tally { count: 1, bytes: 50 });
        assert_eq!(opening["session/update"], Tally { count: 1, bytes: 20 });
        assert_eq!(opening["surface-output"], Tally { count: 1, bytes: 30 });
        assert_eq!(opening["(unpaired reply)"], Tally { count: 1, bytes: 5 });
    }

    #[test]
    fn the_closing_line_lists_the_biggest_first() {
        let mut tally = HashMap::new();
        tally.insert("small".to_owned(), Tally { count: 3, bytes: 10 });
        tally.insert("big".to_owned(), Tally { count: 1, bytes: 900 });
        assert_eq!(RequestBytes::top(&tally), (910, "big=900/1 small=10/3".to_owned()));
    }

    #[test]
    fn pending_requests_stay_bounded() {
        let account = RequestBytes::new("daemon", "phone");
        for i in 0..(MAX_PENDING + 10) {
            account.request(format!(r#"{{"id":{i},"method":"m"}}"#).as_bytes());
        }
        assert_eq!(account.lock().pending.len(), MAX_PENDING);
    }
}
