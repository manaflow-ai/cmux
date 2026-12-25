//! The two senders of the Cloud agent, sans I/O: `cloud.vm.status.report`
//! ([`Reporter`]) and `cloud.vm.event.emit` ([`EventQueue`]).
//!
//! Each holds at most one request in flight and a few one-shot deadlines
//! (absolute monotonic milliseconds). The caller sends what a method
//! returns, reports the answer with `finished`, and calls `fire` once the
//! earliest `next_deadline` has passed. There is no tick.

use crate::json::JsonField;
use std::collections::VecDeque;

use serde_json::{Value, json};

use super::wire::{
    ATTENTION_EMIT_OP, Activity, DEFAULT_HEARTBEAT_MS, DaemonInfo, EVENT_EMIT_OP,
    REPORT_MIN_INTERVAL_MS, STATUS_REPORT_OP, check_event, retry_after_ms,
};

/// Exponential backoff with +-10% jitter, at least `retry_after_ms`, never
/// above the cap.
#[derive(Clone, Debug)]
pub struct Backoff {
    attempt: u32,
    initial_ms: u64,
    max_ms: u64,
}

#[derive(Clone, Debug, PartialEq)]
struct QueuedAttention {
    event_id: String,
    kind: String,
    session: String,
    title: String,
    occurred_at: u64,
}

/// Durable attention transitions sent through the VM-principal op. The
/// platform performs content/idempotency checks; this queue only handles
/// transport and retryable server failures.
#[derive(Debug)]
pub struct AttentionQueue {
    machine: String,
    queue: VecDeque<QueuedAttention>,
    in_flight: bool,
    retry_at: Option<u64>,
    backoff: Backoff,
}

impl AttentionQueue {
    pub fn new(machine: &str) -> Self {
        Self {
            machine: machine.to_owned(),
            queue: VecDeque::new(),
            in_flight: false,
            retry_at: None,
            backoff: Backoff::new(1_000, 600_000),
        }
    }

    pub fn emit(&mut self, event: &Value) -> Result<Option<OpRequest>, String> {
        let text = |key: &str| event[key].as_str().unwrap_or("");
        let event_id = text("event_id");
        let kind = text("kind");
        let session = text("session");
        let title = text("title");
        let occurred_at = event["occurred_at"].as_u64().unwrap_or(0);
        if event_id.is_empty()
            || event_id.len() > 128
            || !event_id.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
            || !matches!(kind, "question" | "permission" | "done")
            || session.is_empty()
            || session.len() > 128
            || title.is_empty()
            || title.chars().count() > 200
            || occurred_at == 0
        {
            return Err("invalid attention event".to_owned());
        }
        if self.queue.len() >= EVENT_QUEUE_MAX {
            return Err("attention queue full".to_owned());
        }
        self.queue.push_back(QueuedAttention {
            event_id: event_id.to_owned(),
            kind: kind.to_owned(),
            session: session.to_owned(),
            title: title.to_owned(),
            occurred_at,
        });
        Ok(self.pump())
    }

    pub fn finished(
        &mut self,
        answer: &Answer,
        now: u64,
        random: f64,
    ) -> (EventOutcome, Option<OpRequest>) {
        self.in_flight = false;
        let outcome = match answer {
            a if a.ok() => {
                self.queue.pop_front();
                self.backoff.reset();
                EventOutcome::Delivered
            }
            Answer::Http { status, body } => {
                let code = body
                    .field("error")
                    .field("code")
                    .as_str()
                    .or_else(|| body.field("code").as_str())
                    .unwrap_or("");
                if code == "cloud.rate_limited" {
                    self.retry_at = Some(now + retry_after_ms(body).max(1));
                    EventOutcome::Retrying
                } else if *status >= 500 {
                    self.retry_at = Some(now + self.backoff.next(0, random));
                    EventOutcome::Retrying
                } else {
                    let kind = self.queue.pop_front().map(|e| e.kind).unwrap_or_default();
                    EventOutcome::Dropped(format!(
                        "{kind}: {}",
                        if code.is_empty() { format!("HTTP {status}") } else { code.to_owned() }
                    ))
                }
            }
            Answer::Transport => {
                self.retry_at = Some(now + self.backoff.next(0, random));
                EventOutcome::Retrying
            }
        };
        (outcome, self.pump())
    }

    pub fn fire(&mut self, now: u64) -> Option<OpRequest> {
        if self.retry_at.is_some_and(|at| at <= now) {
            self.retry_at = None;
            self.pump()
        } else {
            None
        }
    }
    pub fn next_deadline(&self) -> Option<u64> {
        self.retry_at
    }

    pub fn len(&self) -> usize {
        self.queue.len()
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }

    fn pump(&mut self) -> Option<OpRequest> {
        if self.in_flight || self.retry_at.is_some() {
            return None;
        }
        let head = self.queue.front()?;
        self.in_flight = true;
        Some(OpRequest {
            op: ATTENTION_EMIT_OP,
            params: json!({ "machine": self.machine, "event_id": head.event_id, "kind": head.kind, "session": head.session, "title": head.title, "occurred_at": head.occurred_at }),
            reason: format!("attention.{}", head.kind),
        })
    }
}

impl Backoff {
    pub fn new(initial_ms: u64, max_ms: u64) -> Backoff {
        Backoff { attempt: 0, initial_ms, max_ms }
    }

    /// `random` in `[0, 1)`.
    pub fn next(&mut self, retry_after_ms: u64, random: f64) -> u64 {
        let factor = 2u64.saturating_pow(self.attempt.min(40));
        let base = self.initial_ms.saturating_mul(factor).min(self.max_ms);
        self.attempt = self.attempt.saturating_add(1);
        let jittered = (base as f64 * (0.9 + 0.2 * random.clamp(0.0, 1.0))).round() as u64;
        jittered.max(retry_after_ms).min(self.max_ms)
    }

    pub fn reset(&mut self) {
        self.attempt = 0;
    }
}

/// One `/v1/ops` request: `{"op": op, "params": params}`.
#[derive(Clone, Debug, PartialEq)]
pub struct OpRequest {
    pub op: &'static str,
    pub params: Value,
    /// Why it is sent: the reasons joined with `+` (reports only).
    pub reason: String,
}

/// What a sent op came back with. `Transport` is a network or token error.
#[derive(Clone, Debug, PartialEq)]
pub enum Answer {
    Http { status: u16, body: Value },
    Transport,
}

impl Answer {
    pub(crate) fn ok(&self) -> bool {
        matches!(self, Answer::Http { status: 200, body } if *body.field("ok") == true)
    }
}

/// The machine state a report names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MachineState {
    Running,
    Degraded,
    Stopping,
}

impl MachineState {
    pub fn as_str(self) -> &'static str {
        match self {
            MachineState::Running => "running",
            MachineState::Degraded => "degraded",
            MachineState::Stopping => "stopping",
        }
    }
}

/// `cloud.vm.status.report`: once after bind and after every start, on
/// change at most once per 10 s (latest wins, every reason named), a
/// heartbeat deadline after each accepted report, and on failure a backoff
/// (`retry_after_ms` honored) up to 10 min while the heartbeat waits.
#[derive(Debug)]
pub struct Reporter {
    machine: String,
    daemon: DaemonInfo,
    activity: Activity,
    /// The updater's block (`updater/look.rs`), when this machine's updater checked.
    updater: Option<Value>,
    /// How the machine's agent turns ended ([`Reporter::set_turn_ends`]).
    turn_ends: Vec<Value>,
    /// The last finished wake's timing block (`wake_echo.rs`) until a report carrying it is
    /// accepted.
    wake: Option<Value>,
    /// The wake block the report in flight carries.
    wake_in_flight: Option<Value>,
    state: MachineState,
    dirty: bool,
    pending: Vec<String>,
    in_flight: Option<Vec<String>>,
    last_sent_at: Option<u64>,
    window_at: Option<u64>,
    /// A report is due past the floor ([`Reporter::trigger_now`]); cleared by the send.
    urgent: bool,
    retry_at: Option<u64>,
    heartbeat_at: Option<u64>,
    backoff: Backoff,
    heartbeat_ms: u64,
    min_interval_ms: u64,
}

impl Reporter {
    pub fn new(machine: &str, daemon: DaemonInfo) -> Reporter {
        Reporter {
            machine: machine.to_owned(),
            daemon,
            activity: Activity::default(),
            updater: None,
            turn_ends: Vec::new(),
            wake: None,
            wake_in_flight: None,
            state: MachineState::Running,
            dirty: false,
            pending: Vec::new(),
            in_flight: None,
            last_sent_at: None,
            window_at: None,
            urgent: false,
            retry_at: None,
            heartbeat_at: None,
            backoff: Backoff::new(5_000, 600_000),
            heartbeat_ms: DEFAULT_HEARTBEAT_MS,
            min_interval_ms: REPORT_MIN_INTERVAL_MS,
        }
    }

    pub fn with_heartbeat_ms(mut self, ms: u64) -> Reporter {
        self.heartbeat_ms = ms;
        self
    }

    pub fn heartbeat_ms(&self) -> u64 {
        self.heartbeat_ms
    }

    pub fn daemon(&self) -> &DaemonInfo {
        &self.daemon
    }

    /// Marks a report due (`start`, `resume`, `heartbeat`, ...).
    pub fn trigger(&mut self, reason: &str, now: u64) -> Option<OpRequest> {
        if !self.pending.iter().any(|r| r == reason) {
            self.pending.push(reason.to_owned());
        }
        self.dirty = true;
        self.schedule(now)
    }

    /// Marks a report due now, past the `min_interval_ms` floor: a machine running short
    /// (`Session::pressure`). A report in flight or a retry's backoff still comes first; the
    /// report goes the moment that one is answered.
    pub fn trigger_now(&mut self, reason: &str, now: u64) -> Option<OpRequest> {
        self.urgent = true;
        self.window_at = None;
        self.trigger(reason, now)
    }

    /// The activity the next report carries.
    pub fn activity(&self) -> &Activity {
        &self.activity
    }

    /// Replaces the activity the next report carries; a report is due only with `report`.
    pub fn set_activity(
        &mut self,
        activity: Activity,
        report: bool,
        now: u64,
    ) -> Option<OpRequest> {
        self.activity = activity;
        if report { self.trigger("change", now) } else { None }
    }

    /// The updater block the next report carries.
    pub fn updater(&self) -> Option<&Value> {
        self.updater.as_ref()
    }

    /// Replaces the updater block; a report is due only with `report`.
    pub fn set_updater(
        &mut self,
        updater: Option<Value>,
        report: bool,
        now: u64,
    ) -> Option<OpRequest> {
        self.updater = updater;
        if report { self.trigger("updater", now) } else { None }
    }

    /// How the machine's agent turns ended (acpmux `hub/turn_ends.rs`), one block per acpmux
    /// daemon: the next report carries them, and none is due for them.
    pub fn set_turn_ends(&mut self, blocks: Vec<Value>) {
        self.turn_ends = blocks;
    }

    /// A wake's timing finished: the next report carries its block, and one is due.
    pub fn set_wake(&mut self, block: Value, now: u64) -> Option<OpRequest> {
        self.wake = Some(block);
        self.trigger("wake", now)
    }

    /// Replaces the wake block the next report carries without making one due.
    pub fn replace_wake(&mut self, block: Option<Value>) {
        self.wake = block;
    }

    /// The wake block the next report carries.
    pub fn wake(&self) -> Option<&Value> {
        self.wake.as_ref()
    }

    /// The daemon block changed (`activity` on while the stream is live).
    pub fn set_daemon(&mut self, daemon: DaemonInfo, now: u64) -> Option<OpRequest> {
        self.daemon = daemon;
        self.trigger("daemon", now)
    }

    /// Replaces the daemon block the next report carries without making one due: for a change
    /// that goes out with the report its caller makes due next, so that report never carries the
    /// old block.
    pub fn replace_daemon(&mut self, daemon: DaemonInfo) {
        self.daemon = daemon;
    }

    pub fn set_state(&mut self, state: MachineState, now: u64) -> Option<OpRequest> {
        self.state = state;
        self.trigger("state", now)
    }

    /// The state the next report names.
    pub fn state(&self) -> MachineState {
        self.state
    }

    /// Replaces the state the next report names without making one due: the start report a
    /// restarted service makes due next names it (`super::session::Session::after_restart`).
    pub fn replace_state(&mut self, state: MachineState) {
        self.state = state;
    }

    /// The answer to the request in flight. Returns the next request when
    /// one is due at once.
    pub fn finished(&mut self, answer: &Answer, now: u64, random: f64) -> Option<OpRequest> {
        let reasons = self.in_flight.take().unwrap_or_default();
        let carried = self.wake_in_flight.take();
        if answer.ok() {
            self.backoff.reset();
            // Delivered: later reports leave it out (a newer wake that finished meanwhile stays).
            if carried.is_some() && carried == self.wake {
                self.wake = None;
            }
            // The server counts its 10 s from when it received this report, which is
            // after the send and before `now` (the answer): count from the answer, so
            // the next report never lands inside the server's window and is held.
            self.last_sent_at = Some(now);
            // Held: the server applies it at the end of its window, up to one window
            // after this answer, and its window restarts then. Count from there.
            let held = matches!(answer, Answer::Http { body, .. } if *body.field("value").field("applied") == false);
            if held {
                self.last_sent_at = Some(now + self.min_interval_ms);
            }
            self.heartbeat_at = Some(now + self.heartbeat_ms);
        } else {
            for r in reasons {
                if !self.pending.contains(&r) {
                    self.pending.push(r);
                }
            }
            let after = match answer {
                Answer::Http { body, .. } => retry_after_ms(body),
                Answer::Transport => 0,
            };
            self.dirty = true;
            self.heartbeat_at = None;
            self.retry_at = Some(now + self.backoff.next(after, random));
        }
        self.schedule(now)
    }

    /// Runs the deadlines that are due at `now`; at most one request.
    pub fn fire(&mut self, now: u64) -> Option<OpRequest> {
        if self.retry_at.is_some_and(|at| at <= now) && self.in_flight.is_none() {
            self.retry_at = None;
            return Some(self.send(now));
        }
        if self.window_at.is_some_and(|at| at <= now) {
            self.window_at = None;
            if let Some(req) = self.schedule(now) {
                return Some(req);
            }
        }
        if self.heartbeat_at.is_some_and(|at| at <= now) {
            self.heartbeat_at = None;
            return self.trigger("heartbeat", now);
        }
        None
    }

    pub fn next_deadline(&self) -> Option<u64> {
        [self.window_at, self.retry_at, self.heartbeat_at].into_iter().flatten().min()
    }

    /// Every armed deadline (tests: "at most these timers").
    pub fn deadlines(&self) -> Vec<u64> {
        let mut out: Vec<u64> =
            [self.window_at, self.retry_at, self.heartbeat_at].into_iter().flatten().collect();
        out.sort_unstable();
        out
    }

    fn schedule(&mut self, now: u64) -> Option<OpRequest> {
        if self.in_flight.is_some()
            || self.retry_at.is_some()
            || self.window_at.is_some()
            || !self.dirty
        {
            return None;
        }
        let due = if self.urgent {
            now
        } else {
            self.last_sent_at.map_or(now, |last| last + self.min_interval_ms)
        };
        if due <= now {
            return Some(self.send(now));
        }
        self.window_at = Some(due);
        None
    }

    fn send(&mut self, now: u64) -> OpRequest {
        self.dirty = false;
        self.urgent = false;
        self.last_sent_at = Some(now);
        let reasons = std::mem::take(&mut self.pending);
        let reason = if reasons.is_empty() { "retry".to_owned() } else { reasons.join("+") };
        self.in_flight = Some(reasons);
        let mut params = json!({
            "machine": self.machine,
            "state": self.state.as_str(),
            "daemon": self.daemon.to_json(),
            "activity": self.activity.to_json(),
        });
        if let (Some(updater), Some(map)) = (&self.updater, params.as_object_mut()) {
            map.insert("updater".to_owned(), updater.clone());
        }
        if let (false, Some(map)) = (self.turn_ends.is_empty(), params.as_object_mut()) {
            map.insert("turn_ends".to_owned(), json!(self.turn_ends));
        }
        if let (Some(wake), Some(map)) = (&self.wake, params.as_object_mut()) {
            map.insert("wake".to_owned(), wake.clone());
        }
        self.wake_in_flight = self.wake.clone();
        OpRequest { op: STATUS_REPORT_OP, params, reason }
    }
}

#[derive(Clone, Debug, PartialEq)]
struct QueuedEvent {
    kind: String,
    at: u64,
    data: Value,
}

/// What became of an event answer (for the log).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EventOutcome {
    Delivered,
    Retrying,
    Dropped(String),
}

/// Events a backed-off queue holds before it refuses more (each is at most
/// 4 KB of data, so about 1 MB).
/// Measured: at most 4 KB an event held in memory while Cloud is unreachable: about 1 MB.
pub const EVENT_QUEUE_MAX: usize = 256;

/// `cloud.vm.event.emit` in order: a rate limit waits `retry_after_ms`, a
/// server error backs off, any other refusal drops the event.
#[derive(Debug)]
pub struct EventQueue {
    machine: String,
    queue: VecDeque<QueuedEvent>,
    in_flight: bool,
    retry_at: Option<u64>,
    backoff: Backoff,
}

impl EventQueue {
    pub fn new(machine: &str) -> EventQueue {
        EventQueue {
            machine: machine.to_owned(),
            queue: VecDeque::new(),
            in_flight: false,
            retry_at: None,
            backoff: Backoff::new(1_000, 600_000),
        }
    }

    /// Queues one event; refuses an unknown kind, more than 4 KB of data, or
    /// a queue already holding `EVENT_QUEUE_MAX` events.
    pub fn emit(&mut self, kind: &str, at: u64, data: Value) -> Result<Option<OpRequest>, String> {
        check_event(kind, &data)?;
        if self.queue.len() >= EVENT_QUEUE_MAX {
            return Err(format!("event queue full ({EVENT_QUEUE_MAX} waiting)"));
        }
        self.queue.push_back(QueuedEvent { kind: kind.to_owned(), at, data });
        Ok(self.pump())
    }

    pub fn finished(
        &mut self,
        answer: &Answer,
        now: u64,
        random: f64,
    ) -> (EventOutcome, Option<OpRequest>) {
        self.in_flight = false;
        let outcome = match answer {
            a if a.ok() => {
                self.queue.pop_front();
                self.backoff.reset();
                EventOutcome::Delivered
            }
            Answer::Http { status, body } => {
                let code = body
                    .field("error")
                    .field("code")
                    .as_str()
                    .or_else(|| body.field("code").as_str())
                    .unwrap_or("")
                    .to_owned();
                if code == "cloud.rate_limited" {
                    self.retry_at = Some(now + retry_after_ms(body).max(1));
                    EventOutcome::Retrying
                } else if *status >= 500 {
                    self.retry_at = Some(now + self.backoff.next(0, random));
                    EventOutcome::Retrying
                } else {
                    let kind = self.queue.pop_front().map(|e| e.kind).unwrap_or_default();
                    let why = if code.is_empty() { format!("HTTP {status}") } else { code };
                    EventOutcome::Dropped(format!("{kind}: {why}"))
                }
            }
            Answer::Transport => {
                self.retry_at = Some(now + self.backoff.next(0, random));
                EventOutcome::Retrying
            }
        };
        (outcome, self.pump())
    }

    pub fn fire(&mut self, now: u64) -> Option<OpRequest> {
        if self.retry_at.is_some_and(|at| at <= now) {
            self.retry_at = None;
            return self.pump();
        }
        None
    }

    pub fn next_deadline(&self) -> Option<u64> {
        self.retry_at
    }

    pub fn len(&self) -> usize {
        self.queue.len()
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }

    fn pump(&mut self) -> Option<OpRequest> {
        if self.in_flight || self.retry_at.is_some() {
            return None;
        }
        let head = self.queue.front()?;
        self.in_flight = true;
        Some(OpRequest {
            op: EVENT_EMIT_OP,
            params: json!({
                "machine": self.machine,
                "kind": head.kind,
                "at": head.at,
                "data": head.data,
            }),
            reason: head.kind.clone(),
        })
    }
}

#[cfg(test)]
#[path = "sender_event_queue_tests.rs"]
mod event_queue_tests;
