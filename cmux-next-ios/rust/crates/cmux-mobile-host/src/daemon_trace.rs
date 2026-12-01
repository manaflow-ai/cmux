//! What one `daemon` channel did, in hostd's log: each request the phone sent
//! (by command, never its text), each reply the daemon gave it (ok or the error
//! code, and how long it took), each line hostd refused or dropped and why, and
//! one summary when the channel ends.
//!
//! Leo's phone opened a `daemon` channel and the log then said nothing until the
//! link went down: no line said whether an `attach-surface` reached the daemon,
//! was answered, or was lost in the splice. With this, it does.
//!
//! Terminal input (`send`, `send-key`) and output events are counted, never
//! logged one by one: they are the terminal's own bytes and its busiest traffic.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use serde_json::Value;

/// One splice's trace. Shared by its tasks.
pub(crate) struct Trace {
    label: String,
    opened: Instant,
    /// A request waiting for its reply: its id (as JSON text) to its command and send time.
    waiting: Mutex<HashMap<String, (String, Instant)>>,
    /// Why the splice ended, first one wins.
    ended: Mutex<Option<End>>,
    requests: AtomicU64,
    input: AtomicU64,
    replies_ok: AtomicU64,
    replies_failed: AtomicU64,
    refused: AtomicU64,
    dropped: AtomicU64,
    events: AtomicU64,
    output_events: AtomicU64,
}

/// Why a `daemon` channel's splice ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum End {
    /// The phone closed the channel (or the link went).
    PhoneClosed,
    /// The phone could no longer be written to.
    PhoneGone,
    /// The daemon socket ended or failed to read.
    DaemonClosed,
    /// An ordered request had no reply in its bound: the splice ends.
    Unanswered,
    /// The phone's request line passed the size cap.
    TooLarge,
    /// hostd is stopping.
    Stopping,
}

impl End {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::PhoneClosed => "phone_closed",
            Self::PhoneGone => "phone_gone",
            Self::DaemonClosed => "daemon_closed",
            Self::Unanswered => "unanswered",
            Self::TooLarge => "too_large",
            Self::Stopping => "stopping",
        }
    }
}

/// The fields of a line this reads: a request's `cmd` and `id`, a reply's `ok` and
/// error code, an event's kind, and the surface. Every other field is skipped.
#[derive(serde::Deserialize, Default)]
struct Head {
    #[serde(default)]
    id: Option<Value>,
    #[serde(default)]
    cmd: Option<String>,
    #[serde(default)]
    ok: Option<bool>,
    #[serde(default)]
    event: Option<String>,
    #[serde(default)]
    error_code: Option<String>,
    #[serde(default)]
    surface: Option<Value>,
}

fn head(line: &[u8]) -> Option<Head> {
    serde_json::from_slice::<Head>(line.strip_suffix(b"\n").unwrap_or(line)).ok()
}

/// The terminal's own input: counted, not logged.
fn is_input(cmd: &str) -> bool {
    matches!(cmd, "send" | "send-key")
}

/// An output event: counted without a parse (the busiest line on the channel).
fn is_output_event(line: &[u8]) -> bool {
    const NEEDLE: &[u8] = br#""event":"output""#;
    let start = &line[..line.len().min(48)];
    start.windows(NEEDLE.len()).any(|w| w == NEEDLE)
}

impl Trace {
    pub(crate) fn new(label: &str) -> Self {
        Self {
            label: label.to_owned(),
            opened: Instant::now(),
            waiting: Mutex::new(HashMap::new()),
            ended: Mutex::new(None),
            requests: AtomicU64::new(0),
            input: AtomicU64::new(0),
            replies_ok: AtomicU64::new(0),
            replies_failed: AtomicU64::new(0),
            refused: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
            events: AtomicU64::new(0),
            output_events: AtomicU64::new(0),
        }
    }

    /// A phone request hostd sends the daemon.
    pub(crate) fn request(&self, line: &[u8]) {
        let Some(head) = head(line) else { return };
        let cmd = head.cmd.unwrap_or_default();
        if is_input(&cmd) {
            self.input.fetch_add(1, Ordering::Relaxed);
            return;
        }
        self.requests.fetch_add(1, Ordering::Relaxed);
        let surface = head.surface.as_ref().and_then(Value::as_u64);
        tracing::info!(label = self.label, cmd, surface, "daemon request");
        if let Some(id) = head.id.filter(|id| !id.is_null()) {
            self.waiting.lock().unwrap().insert(id.to_string(), (cmd, Instant::now()));
        }
    }

    /// A phone request hostd answered itself with a refusal (`answer` is that line).
    pub(crate) fn refused(&self, request: &[u8], answer: &[u8]) {
        self.refused.fetch_add(1, Ordering::Relaxed);
        let cmd = head(request).and_then(|h| h.cmd).unwrap_or_default();
        let code = head(answer).and_then(|h| h.error_code).unwrap_or_default();
        tracing::info!(label = self.label, cmd, code, "daemon request refused by hostd");
    }

    /// A daemon line hostd passes to the phone.
    pub(crate) fn reply(&self, line: &[u8]) {
        if is_output_event(line) {
            self.output_events.fetch_add(1, Ordering::Relaxed);
            return;
        }
        // A terminal stream's non-JSON line (a raw byte stream) has no head.
        let Some(head) = head(line) else { return };
        if let Some(event) = head.event {
            self.events.fetch_add(1, Ordering::Relaxed);
            // The events that say where an attach is: its replay, its resize, its end.
            if matches!(event.as_str(), "vt-state" | "resized" | "surface-exited" | "detached")
                || event.starts_with("agent-cli")
            {
                let surface = head.surface.as_ref().and_then(Value::as_u64);
                tracing::info!(label = self.label, event, surface, "daemon event");
            }
            return;
        }
        let Some(id) = head.id.filter(|id| !id.is_null()) else { return };
        let Some((cmd, sent)) = self.waiting.lock().unwrap().remove(&id.to_string()) else { return };
        let ok = head.ok == Some(true);
        if ok {
            self.replies_ok.fetch_add(1, Ordering::Relaxed);
        } else {
            self.replies_failed.fetch_add(1, Ordering::Relaxed);
        }
        let ms = u64::try_from(sent.elapsed().as_millis()).unwrap_or(u64::MAX);
        let code = head.error_code.unwrap_or_default();
        tracing::info!(label = self.label, cmd, ok, code, ms, "daemon reply");
    }

    /// A daemon line hostd did not pass to the phone, and why.
    pub(crate) fn dropped(&self, why: &'static str) {
        // The first of each run is enough to read; the rest are counted.
        if self.dropped.fetch_add(1, Ordering::Relaxed) < 8 {
            tracing::warn!(label = self.label, why, "daemon line dropped");
        }
    }

    /// Why the splice ends (the first reason given is kept).
    pub(crate) fn end(&self, end: End) {
        let mut ended = self.ended.lock().unwrap();
        if ended.is_none() {
            *ended = Some(end);
        }
    }

    pub(crate) fn ended(&self) -> Option<End> {
        *self.ended.lock().unwrap()
    }

    /// The channel's one summary line, when its splice ends.
    pub(crate) fn summary(&self) {
        let waiting: Vec<String> =
            self.waiting.lock().unwrap().values().map(|(cmd, _)| cmd.clone()).collect();
        let reason = self.ended().map_or("unknown", End::as_str);
        let secs = self.opened.elapsed().as_secs();
        tracing::info!(
            label = self.label,
            reason,
            secs,
            requests = self.requests.load(Ordering::Relaxed),
            input = self.input.load(Ordering::Relaxed),
            replies_ok = self.replies_ok.load(Ordering::Relaxed),
            replies_failed = self.replies_failed.load(Ordering::Relaxed),
            refused = self.refused.load(Ordering::Relaxed),
            dropped = self.dropped.load(Ordering::Relaxed),
            events = self.events.load(Ordering::Relaxed),
            output_events = self.output_events.load(Ordering::Relaxed),
            unanswered = ?waiting,
            "daemon channel ended"
        );
    }

    #[cfg(test)]
    fn waiting_cmds(&self) -> Vec<String> {
        let mut cmds: Vec<String> =
            self.waiting.lock().unwrap().values().map(|(cmd, _)| cmd.clone()).collect();
        cmds.sort();
        cmds
    }

    #[cfg(test)]
    fn counts(&self) -> [u64; 8] {
        [
            self.requests.load(Ordering::Relaxed),
            self.input.load(Ordering::Relaxed),
            self.replies_ok.load(Ordering::Relaxed),
            self.replies_failed.load(Ordering::Relaxed),
            self.refused.load(Ordering::Relaxed),
            self.dropped.load(Ordering::Relaxed),
            self.events.load(Ordering::Relaxed),
            self.output_events.load(Ordering::Relaxed),
        ]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_attach_its_replay_and_its_reply_are_each_accounted() {
        let trace = Trace::new("main");
        // The phone's setup write: client info, identify, the attach at its grid.
        trace.request(br#"{"id":1,"cmd":"set-client-info","name":"iPhone"}"#);
        trace.request(br#"{"id":2,"cmd":"identify"}"#);
        trace.request(br#"{"id":3,"cmd":"attach-surface","surface":7,"cols":54,"rows":38}"#);
        trace.request(br#"{"id":4,"cmd":"send","surface":7,"text":"secret"}"#);
        assert_eq!(trace.waiting_cmds(), ["attach-surface", "identify", "set-client-info"]);

        trace.reply(b"{\"id\":1,\"ok\":true}\n");
        trace.reply(b"{\"id\":2,\"ok\":true,\"data\":{\"app\":\"cmux-tui\"}}\n");
        trace.reply(br#"{"event":"vt-state","surface":7,"data":"AAAA","cols":54,"rows":38}"#);
        trace.reply(br#"{"event":"output","surface":7,"data":"AAAA"}"#);
        // Still unanswered: the attach is what the summary names.
        assert_eq!(trace.waiting_cmds(), ["attach-surface"]);
        trace.reply(br#"{"id":3,"ok":false,"error":"no such surface","error_code":"not_found"}"#);
        assert!(trace.waiting_cmds().is_empty());
        // requests, input, ok, failed, refused, dropped, events, output events
        assert_eq!(trace.counts(), [3, 1, 2, 1, 0, 0, 1, 1]);
    }

    #[test]
    fn a_reply_to_nothing_waiting_and_a_raw_line_change_nothing() {
        let trace = Trace::new("main");
        trace.reply(b"{\"id\":9,\"ok\":true}\n");
        trace.reply(b"plain bytes, not json\n");
        assert_eq!(trace.counts(), [0; 8]);
    }

    #[test]
    fn the_first_end_reason_is_kept() {
        let trace = Trace::new("main");
        assert_eq!(trace.ended(), None);
        trace.end(End::Unanswered);
        trace.end(End::PhoneClosed);
        assert_eq!(trace.ended(), Some(End::Unanswered));
        trace.refused(br#"{"id":5,"cmd":"kill-server"}"#, br#"{"id":5,"ok":false,"error_code":"forbidden"}"#);
        trace.dropped("exposure");
        assert_eq!(trace.counts()[4..6], [1, 1]);
    }
}
