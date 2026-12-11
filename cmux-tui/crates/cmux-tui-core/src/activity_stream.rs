//! The VM activity stream's state (plans/cmux-next/cloud-automation.md 27): when a person last gave input,
//! when an agent last acted, the wake-to-first-echo marks, and the worker that sends `activity-changed` to
//! subscribers at most once per second. The `subscribe-activity` verb, who counts as a person, and the counts
//! an event carries are in `server/activity.rs`.
//!
//! It sits below `server` so `Mux` (`Mux.activity`) names no server type (RFD 0174 slice 5, breaking
//! cmux-tui-core's cycle at `server`). The calls `Mux` makes on the event-emit and key paths (`observe`,
//! `note_output`, `note_user_input`, `arm_echo`) stay direct, statically dispatched methods: only the
//! once-a-second send reaches `server`, through [`ActivitySubscriber`] and [`Snapshot`].
//!
//! No polling: the worker thread blocks on a condvar until a change arrives and waits with a
//! timeout only to keep the one-second spacing. It exits when the last subscriber leaves.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use crate::MuxEvent;
use crate::mux::Mux;

pub(crate) mod input_signal;

/// A subscriber's connection: `server` implements it on its message writer.
pub(crate) trait ActivitySubscriber: Send + Sync {
    /// Whether the connection is still open.
    fn is_open(&self) -> bool;
    /// Sends `event`; false when the send failed.
    fn send(&self, event: &Value) -> bool;
}

/// The counts an `activity-changed` event carries, read at send time from their owners (server/activity.rs),
/// given the person's last input and the agent's last action.
pub(crate) type Snapshot = fn(&Mux, (Option<u64>, Option<u64>)) -> Value;

const MIN_INTERVAL: Duration = Duration::from_secs(1);
/// `set-client-info` kinds a person drives; automation connections never count.
pub(crate) const PERSON_KINDS: [&str; 4] = ["tui", "web", "mac", "frontend"];
/// Marks a chat attachment's echo key in [`EchoMarks::armed`], apart from a terminal's runtime id + 1.
const CHAT_ECHO_KEY: u64 = 1 << 63;

#[derive(Default)]
struct State {
    user_input_ms: Option<u64>,
    agent_action_ms: Option<u64>,
    subscribers: BTreeMap<u64, Arc<dyn ActivitySubscriber>>,
    dirty: bool,
    last_emit: Option<Instant>,
    worker: bool,
    mux: Weak<Mux>,
}

/// The stream's state behind its lock, the worker's wake, and the two facts a person's key writes with no lock
/// (R-DAEMON-STATE stage S1).
#[derive(Default)]
struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    /// A person's last input time in Unix milliseconds (0: none) on the lock-free arm; `State::user_input_ms` stays
    /// `None` there.
    user_input_ms: AtomicU64,
    /// Whether the stream has subscribers; written under `state`'s lock.
    subscribed: AtomicBool,
    /// A key already asked the worker for an event that is not out yet; cleared by the worker under the lock.
    wake_pending: AtomicBool,
    /// The wake-to-first-echo marks (server/activity.rs `ECHO_CAPABILITY`), lock-free: a key and an output each
    /// touch one or two atomics.
    echo: EchoMarks,
}

/// When a person's client last attached, and the first echo after it: the first terminal output of the
/// terminal a person's input went to, after that input. One pair per attach, so a later echo never
/// replaces the first one the Cloud agent times a wake by. Unix milliseconds, 0 for none.
#[derive(Default)]
struct EchoMarks {
    attach_ms: AtomicU64,
    /// The terminal runtime id + 1 the newest unanswered input went to, or a chat attachment's key
    /// with [`CHAT_ECHO_KEY`] set (0: none armed).
    armed: AtomicU64,
    armed_at_ms: AtomicU64,
    input_ms: AtomicU64,
    echo_ms: AtomicU64,
}

impl Shared {
    /// A person's last input time from either arm.
    fn user_input_ms(&self, state: &State) -> Option<u64> {
        let atomic = Some(self.user_input_ms.load(Ordering::SeqCst)).filter(|ms| *ms != 0);
        match (state.user_input_ms, atomic) {
            (Some(locked), Some(atomic)) => Some(locked.max(atomic)),
            (locked, atomic) => locked.or(atomic),
        }
    }
}

#[derive(Default)]
pub(crate) struct ActivityStream {
    shared: Arc<Shared>,
    /// `terminal.input` for extensions: the same person's keys, counted per terminal and throttled.
    pub(crate) input: input_signal::InputSignal,
    /// The mux's stage S1 switch: a person's key notes its input time with no lock.
    lock_free: AtomicBool,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

impl ActivityStream {
    /// A stream whose person input notes take no lock when `lock_free` (the mux's stage S1 switch).
    pub(crate) fn new(lock_free: bool) -> Self {
        Self {
            shared: Arc::default(),
            input: Default::default(),
            lock_free: AtomicBool::new(lock_free),
        }
    }

    /// Turns stage S1 on or off (tests).
    #[cfg(test)]
    pub(crate) fn set_lock_free_for_test(&self, on: bool) {
        self.lock_free.store(on, Ordering::Relaxed);
    }

    /// Input from a person's attached client (callers filter unattached one-shot sends). On the lock-free arm the
    /// time is an atomic; only while a subscriber exists does a key take the lock, once per event the worker sends.
    pub(crate) fn note_user_input(&self) {
        if !self.lock_free.load(Ordering::Relaxed) {
            self.update(|state| state.user_input_ms = Some(now_ms()));
            return;
        }
        // SeqCst: either this key sees the subscriber, or the subscriber's first snapshot sees this time. A key
        // preempted after its clock read never moves the time back.
        self.shared.user_input_ms.fetch_max(now_ms(), Ordering::SeqCst);
        if self.shared.subscribed.load(Ordering::SeqCst)
            && !self.shared.wake_pending.swap(true, Ordering::SeqCst)
        {
            self.update(|_| {});
        }
    }

    /// A person's input went to terminal `runtime`: its next output is the echo, unless this attach already
    /// has one. The newest input before the output is the one timed.
    pub(crate) fn arm_echo(&self, runtime: u64) {
        self.arm(runtime.wrapping_add(1) & !CHAT_ECHO_KEY);
    }

    /// Terminal `runtime` produced output: the echo of an armed input to it. One atomic load otherwise.
    pub(crate) fn note_output(&self, runtime: u64) {
        self.fire(runtime.wrapping_add(1) & !CHAT_ECHO_KEY);
    }

    /// A person's chat attachment (`agent-session-attach-v1`) opened: a new attach, like a person's
    /// terminal attach, whose first echo is timed anew.
    pub(crate) fn note_chat_attach(&self) {
        self.note_person_attach();
        self.update(|_| {});
    }

    /// A person sent a prompt on chat attachment `key`: the next record the daemon streams back to
    /// that attachment is its echo, unless this attach already has one.
    pub(crate) fn arm_chat_echo(&self, key: u64) {
        self.arm(key | CHAT_ECHO_KEY);
    }

    /// acpmux never took the prompt armed on `key`: a later record is not its echo.
    pub(crate) fn disarm_chat_echo(&self, key: u64) {
        let _ = self.shared.echo.armed.compare_exchange(
            key | CHAT_ECHO_KEY,
            0,
            Ordering::AcqRel,
            Ordering::Relaxed,
        );
    }

    /// The daemon streamed a record to chat attachment `key`: the first byte back to the person
    /// after an armed prompt. One atomic load otherwise.
    pub(crate) fn note_chat_output(&self, key: u64) {
        self.fire(key | CHAT_ECHO_KEY);
    }

    fn arm(&self, armed: u64) {
        let echo = &self.shared.echo;
        if echo.echo_ms.load(Ordering::Relaxed) != 0 {
            return;
        }
        echo.armed_at_ms.store(now_ms(), Ordering::Relaxed);
        echo.armed.store(armed, Ordering::Release);
    }

    fn fire(&self, armed: u64) {
        let echo = &self.shared.echo;
        if echo.armed.load(Ordering::Acquire) != armed
            || echo.armed.compare_exchange(armed, 0, Ordering::AcqRel, Ordering::Relaxed).is_err()
        {
            return;
        }
        echo.input_ms.store(echo.armed_at_ms.load(Ordering::Relaxed), Ordering::Relaxed);
        echo.echo_ms.store(now_ms(), Ordering::Relaxed);
        self.update(|_| {});
    }

    /// A person's client attached: a new attach, whose first echo is timed anew.
    fn note_person_attach(&self) {
        let echo = &self.shared.echo;
        echo.armed.store(0, Ordering::Relaxed);
        echo.input_ms.store(0, Ordering::Relaxed);
        echo.echo_ms.store(0, Ordering::Relaxed);
        echo.attach_ms.store(now_ms(), Ordering::Relaxed);
    }

    /// The echo marks as the stream sends them (tests).
    #[cfg(test)]
    pub(crate) fn echo_marks_for_test(&self) -> Value {
        echo_json(&self.shared.echo)
    }

    /// An agent hook commit or an agent state report.
    pub(crate) fn note_agent_action(&self) {
        self.update(|state| state.agent_action_ms = Some(now_ms()));
    }

    /// The agent roster changed. Its owner folds after the request that
    /// changed it answered (mux/agent_roster_worker.rs), so an event sent in
    /// between counted the old live agents: the next event counts again.
    pub(crate) fn note_roster_changed(&self) {
        self.update(|_| {});
    }

    /// Runs `hold` while this thread holds the stream's lock (tests: a person's key must not wait for it).
    #[cfg(test)]
    pub(crate) fn hold_for_test(&self, hold: &dyn Fn()) {
        let _held = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        hold();
    }

    /// The last person's input time, in Unix milliseconds (tests).
    #[cfg(test)]
    pub(crate) fn user_input_ms_for_test(&self) -> Option<u64> {
        let state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        self.shared.user_input_ms(&state)
    }

    /// Mux events that change the counts or mean an agent acted.
    pub(crate) fn observe(&self, event: &MuxEvent) {
        match event {
            MuxEvent::AgentChanged { .. } => self.note_agent_action(),
            MuxEvent::ClientAttached { kind, .. } => {
                if kind.as_deref().is_some_and(|k| PERSON_KINDS.contains(&k)) {
                    self.note_person_attach();
                }
                self.update(|_| {});
            }
            MuxEvent::ClientDetached(_) => self.update(|_| {}),
            _ => {}
        }
    }

    fn update(&self, change: impl FnOnce(&mut State)) {
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        change(&mut state);
        if !state.subscribers.is_empty() {
            state.dirty = true;
            self.shared.wake.notify_one();
        }
    }

    /// `client` subscribes through `subscriber`; `snapshot` reads the counts at each send (server/activity.rs).
    pub(crate) fn subscribe(
        &self,
        mux: &Arc<Mux>,
        client: u64,
        subscriber: Arc<dyn ActivitySubscriber>,
        snapshot: Snapshot,
    ) -> anyhow::Result<Value> {
        let times = {
            let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
            // Closed connections leave here (and at their disconnect, and at the next send).
            // A subscriber is one map entry on the one shared worker, so their count is not capped.
            state.subscribers.retain(|_, w| w.is_open());
            state.mux = Arc::downgrade(mux);
            state.subscribers.insert(client, subscriber);
            self.shared.subscribed.store(true, Ordering::SeqCst);
            // A wake a key asked for before any subscriber existed is not pending for this one.
            self.shared.wake_pending.store(false, Ordering::SeqCst);
            if !state.worker {
                state.worker = true;
                let shared = Arc::clone(&self.shared);
                std::thread::Builder::new()
                    .name("cmux-activity".into())
                    .spawn(move || run_worker(shared, snapshot))?;
            }
            (self.shared.user_input_ms(&state), state.agent_action_ms)
        };
        Ok(json!({ "activity": with_echo(snapshot(mux, times), &self.shared.echo) }))
    }

    /// The connection ended: its subscription goes (the worker also drops
    /// one whose send fails).
    pub(crate) fn disconnect(&self, client: u64) {
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.subscribers.remove(&client).is_some() && state.subscribers.is_empty() {
            self.shared.subscribed.store(false, Ordering::SeqCst);
            self.shared.wake.notify_one();
        }
    }
}

/// The echo marks' JSON: each is null until it happened.
fn echo_json(echo: &EchoMarks) -> Value {
    let at = |a: &AtomicU64| Some(a.load(Ordering::Relaxed)).filter(|ms| *ms != 0);
    json!({
        "last_person_attach_at_ms": at(&echo.attach_ms),
        "echo_input_at_ms": at(&echo.input_ms),
        "echo_at_ms": at(&echo.echo_ms),
    })
}

/// The counts `snapshot` read, then the echo marks: the event as it was sent before the split.
fn with_echo(mut out: Value, echo: &EchoMarks) -> Value {
    if let (Some(out), Value::Object(marks)) = (out.as_object_mut(), echo_json(echo)) {
        out.extend(marks);
    }
    out
}

type Due = (Vec<(u64, Arc<dyn ActivitySubscriber>)>, (Option<u64>, Option<u64>), Weak<Mux>);

/// Blocks until a change is due; `None` when the last subscriber left.
fn next_due(shared: &Shared) -> Option<Due> {
    let mut state = shared.state.lock().unwrap_or_else(PoisonError::into_inner);
    loop {
        if state.subscribers.is_empty() {
            state.worker = false;
            shared.subscribed.store(false, Ordering::SeqCst);
            shared.wake_pending.store(false, Ordering::SeqCst);
            return None;
        }
        if state.dirty {
            let wait = state
                .last_emit
                .map_or(Duration::ZERO, |last| MIN_INTERVAL.saturating_sub(last.elapsed()));
            if wait.is_zero() {
                break;
            }
            state = shared.wake.wait_timeout(state, wait).unwrap_or_else(PoisonError::into_inner).0;
            continue;
        }
        state = shared.wake.wait(state).unwrap_or_else(PoisonError::into_inner);
    }
    state.dirty = false;
    // Before the time is read: a key that finds this cleared asks for the next event.
    shared.wake_pending.store(false, Ordering::SeqCst);
    state.last_emit = Some(Instant::now());
    let writers = state.subscribers.iter().map(|(c, w)| (*c, Arc::clone(w))).collect();
    Some((writers, (shared.user_input_ms(&state), state.agent_action_ms), state.mux.clone()))
}

fn run_worker(shared: Arc<Shared>, snapshot: Snapshot) {
    while let Some((writers, times, mux)) = next_due(&shared) {
        let Some(mux) = mux.upgrade() else { break };
        let activity = with_echo(snapshot(&mux, times), &shared.echo);
        let event = json!({ "event": "activity-changed", "activity": activity });
        for (client, writer) in writers {
            if !writer.is_open() || !writer.send(&event) {
                mux.activity.disconnect(client);
            }
        }
    }
}
