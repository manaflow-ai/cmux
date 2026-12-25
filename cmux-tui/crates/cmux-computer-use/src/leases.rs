//! Window leases: one agent session per window at a time.
//!
//! Every agent on a Mac shares the one desktop, so two agents can be sent to
//! the same app. Each driving its own window works in the background. Two
//! agents in one window do not: their clicks, keys and tab switches land on
//! each other's pages. The first acting call a session makes on a window
//! claims it. Another session's acting call on that window is refused with
//! [`LEASED_CODE`]. A window that an acting call opened (a new window, a
//! sheet, a popover) goes to the session that opened it.
//!
//! A tab lives in its window: the browser draws and reads only its window's
//! selected tab, so the lease is per window and covers its tabs. An agent that
//! wants a tab of its own opens a window of its own ([`opens_new_window`]:
//! the new-window chord is let through on any window, and the window it
//! opens is the agent's).
//!
//! A lease ends when its session ends, or after [`IDLE`] without a call from
//! it (an agent that stopped without ending its session).
//!
//! A refused agent need not poll: an acting call with `wait_ms` waits for
//! the window instead ([`Leases::claim_waiting`]). It wakes when the holder
//! ends its session or the lease runs out, never on a timer of its own, and
//! the refusal it gets when the wait ends names the holder and when the lease
//! expires ([`refused`]). The person always comes first: their own input
//! pauses every agent there ([`crate::takeover`]), lease or not.
//!
//! What each window saw is kept too: the last [`LOG_PER_WINDOW`] acting calls
//! on it, by which agent ([`Leases::record`]), for `status` and the sidebar.
//!
//! Observing calls never claim and are never refused: reading a window does
//! not change it. The platform reads [`held_by_other`] so that a read never
//! reorders windows another agent holds ([`crate::platform`]'s uncover on
//! macOS).

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// The error code of an acting call on a window another session holds.
pub const LEASED_CODE: &str = "window_leased";

/// How long a lease outlives its session's last call on any window.
pub const IDLE: Duration = Duration::from_secs(10 * 60);

/// The longest an acting call's `wait_ms` waits for a held window.
pub const MAX_WAIT: Duration = Duration::from_secs(120);

/// A waiting call looks at its own stop this often (the window freeing wakes
/// it at once; this is only for the person's Stop of the waiting agent).
const STOP_CHECK: Duration = Duration::from_millis(250);

/// The acting calls kept per window for `status`.
pub const LOG_PER_WINDOW: usize = 20;

/// The windows whose log is kept; the one acted on longest ago goes first.
const LOGGED_WINDOWS: usize = 128;

/// One acting call on a window, for its log.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Action {
    /// Milliseconds since the Unix epoch.
    pub ts_ms: u64,
    pub session: String,
    pub label: String,
    pub tool: String,
    pub ok: bool,
    pub code: Option<String>,
}

#[derive(Clone, Debug)]
struct Lease {
    session: String,
    label: String,
    last: Instant,
}

/// The leases of one engine (one Computer Use worker serves every session
/// of a cmux app).
#[derive(Debug)]
pub struct Leases {
    map: Mutex<HashMap<String, Lease>>,
    /// Signalled whenever a lease ends, so a waiting call claims at once.
    freed: Condvar,
    log: Mutex<HashMap<String, VecDeque<Action>>>,
    /// Off only in the multi-agent evals' control arm, which shows what two
    /// agents in one window do to each other without leases.
    enabled: AtomicBool,
}

impl Default for Leases {
    fn default() -> Self {
        Self {
            map: Mutex::default(),
            freed: Condvar::new(),
            log: Mutex::default(),
            enabled: AtomicBool::new(true),
        }
    }
}

/// One window's lease, as `status` shows it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeaseView {
    pub window: String,
    pub session: String,
    pub label: String,
    pub idle: Duration,
    pub expires_in: Duration,
}

/// What a claim found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Claim {
    /// The window is the calling session's now.
    Mine,
    /// Another live session holds it.
    Held { label: String, idle: Duration },
}

impl Leases {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn map(&self) -> std::sync::MutexGuard<'_, HashMap<String, Lease>> {
        self.map.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Claims `window` for `session`, or says who holds it. A lease idle for
    /// [`IDLE`] is taken over. Every claim refreshes the session's other
    /// leases too: an agent working in one window keeps the others it opened.
    pub fn claim_at(&self, window: &str, session: &str, label: &str, now: Instant) -> Claim {
        if !self.enabled() {
            return Claim::Mine;
        }
        Self::try_claim(&mut self.map(), window, session, label, now)
    }

    fn try_claim(
        map: &mut HashMap<String, Lease>,
        window: &str,
        session: &str,
        label: &str,
        now: Instant,
    ) -> Claim {
        if let Some(l) = map.get(window) {
            let idle = now.saturating_duration_since(l.last);
            if l.session != session && idle < IDLE {
                return Claim::Held { label: l.label.clone(), idle };
            }
        }
        for l in map.values_mut().filter(|l| l.session == session) {
            l.last = now;
        }
        map.insert(
            window.to_string(),
            Lease { session: session.to_string(), label: label.to_string(), last: now },
        );
        Claim::Mine
    }

    /// Claims `window`, waiting up to `limit` (at most [`MAX_WAIT`]) while
    /// another session holds it. Wakes when a lease ends ([`Self::release_session`],
    /// [`Self::release`]) or the holder's lease runs out, never by polling the
    /// map. `cancelled` (the person stopped this agent) ends the wait early.
    /// The claim, and how long it waited.
    pub fn claim_waiting(
        &self,
        window: &str,
        session: &str,
        label: &str,
        limit: Duration,
        cancelled: impl Fn() -> bool,
    ) -> (Claim, Duration) {
        let start = Instant::now();
        let deadline = start + limit.min(MAX_WAIT);
        if !self.enabled() {
            return (Claim::Mine, Duration::ZERO);
        }
        let mut map = self.map();
        loop {
            let now = Instant::now();
            let claim = Self::try_claim(&mut map, window, session, label, now);
            let Claim::Held { idle, .. } = &claim else {
                return (claim, now - start);
            };
            if now >= deadline || cancelled() {
                return (claim, now - start);
            }
            let slice = deadline
                .saturating_duration_since(now)
                .min(IDLE.saturating_sub(*idle))
                .min(STOP_CHECK)
                .max(Duration::from_millis(1));
            map = self.freed.wait_timeout(map, slice).unwrap_or_else(PoisonError::into_inner).0;
        }
    }

    fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    /// Turns leases off (the evals' control arm only) or back on.
    pub fn set_enabled(&self, on: bool) {
        self.enabled.store(on, Ordering::Relaxed);
        self.freed.notify_all();
    }

    /// Gives `window` to `session` when no other live session holds it (a
    /// window its call opened). Whether it is the session's now.
    pub fn adopt_at(&self, window: &str, session: &str, label: &str, now: Instant) -> bool {
        self.claim_at(window, session, label, now) == Claim::Mine
    }

    /// The label of the live session other than `session` holding `window`.
    pub fn held_by_other_at(&self, window: &str, session: &str, now: Instant) -> Option<String> {
        let map = self.map();
        let l = map.get(window)?;
        (l.session != session && now.saturating_duration_since(l.last) < IDLE)
            .then(|| l.label.clone())
    }

    /// The windows `session` holds, sorted.
    pub fn of_session(&self, session: &str) -> Vec<String> {
        let mut v: Vec<String> = self
            .map()
            .iter()
            .filter(|(_, l)| l.session == session)
            .map(|(w, _)| w.clone())
            .collect();
        v.sort();
        v
    }

    /// Ends every lease of `session` (its agent session ended).
    pub fn release_session(&self, session: &str) {
        self.map().retain(|_, l| l.session != session);
        self.freed.notify_all();
    }

    /// Ends every lease (the person took Computer Use from all agents).
    pub fn release_all(&self) {
        self.map().clear();
        self.freed.notify_all();
    }

    /// Ends `session`'s lease on `window`, if it holds it. Whether it did.
    pub fn release(&self, window: &str, session: &str) -> bool {
        let mut map = self.map();
        let held = map.get(window).is_some_and(|l| l.session == session);
        if held {
            map.remove(window);
            drop(map);
            self.freed.notify_all();
        }
        held
    }

    /// Every live lease, by window id.
    pub fn snapshot_at(&self, now: Instant) -> Vec<LeaseView> {
        let mut v: Vec<LeaseView> = self
            .map()
            .iter()
            .filter_map(|(w, l)| {
                let idle = now.saturating_duration_since(l.last);
                (idle < IDLE).then(|| LeaseView {
                    window: w.clone(),
                    session: l.session.clone(),
                    label: l.label.clone(),
                    idle,
                    expires_in: IDLE - idle,
                })
            })
            .collect();
        v.sort_by(|a, b| a.window.cmp(&b.window));
        v
    }

    /// Adds an acting call to `window`'s log.
    pub fn record(&self, window: &str, action: Action) {
        let mut log = self.log.lock().unwrap_or_else(PoisonError::into_inner);
        if !log.contains_key(window) && log.len() >= LOGGED_WINDOWS {
            let oldest = log
                .iter()
                .min_by_key(|(_, a)| a.back().map_or(0, |a| a.ts_ms))
                .map(|(w, _)| w.clone());
            if let Some(w) = oldest {
                log.remove(&w);
            }
        }
        let entries = log.entry(window.to_string()).or_default();
        if entries.len() >= LOG_PER_WINDOW {
            entries.pop_front();
        }
        entries.push_back(action);
    }

    /// `window`'s log, oldest first.
    pub fn log_of(&self, window: &str) -> Vec<Action> {
        let log = self.log.lock().unwrap_or_else(PoisonError::into_inner);
        log.get(window).map(|a| a.iter().cloned().collect()).unwrap_or_default()
    }

    /// Every leased or recently acted-on window: its holder (with the
    /// holder's cursor color) and its log, for `status` and the sidebar.
    pub fn status_at(&self, now: Instant) -> Value {
        let leases = self.snapshot_at(now);
        let mut windows: Vec<String> = leases.iter().map(|l| l.window.clone()).collect();
        windows.extend(self.log.lock().unwrap_or_else(PoisonError::into_inner).keys().cloned());
        windows.sort();
        windows.dedup();
        let rows: Vec<Value> = windows
            .iter()
            .map(|w| {
                let holder = leases.iter().find(|l| &l.window == w).map(|l| {
                    json!({
                        "session": l.session,
                        "agent": l.label,
                        "color": crate::cursor::hex(crate::cursor::session_color(&l.session)),
                        "idle_ms": l.idle.as_millis() as u64,
                        "expires_in_ms": l.expires_in.as_millis() as u64,
                    })
                });
                let actions: Vec<Value> = self
                    .log_of(w)
                    .iter()
                    .map(|a| {
                        json!({"ts": a.ts_ms, "session": a.session, "agent": a.label, "tool": a.tool, "ok": a.ok, "code": a.code})
                    })
                    .collect();
                json!({"window_id": w, "leased_by": holder, "actions": actions})
            })
            .collect();
        json!({"enabled": self.enabled(), "idle_after_ms": IDLE.as_millis() as u64, "windows": rows})
    }
}

/// The refusal for an acting call on a window `label` holds.
pub fn refusal(window: &str, label: &str, idle: Duration) -> String {
    format!(
        "window {window} is in use by another agent ({label}, its last call {}s ago): two agents in one window click and type into each other's pages, so nothing was done. Use a window of your own: press_key cmd+n on any window of the app opens one that is yours (its window_id is in the result), or pick a window list_windows shows without leased_by. The lease ends when that agent's session ends or after {} min without a call; to wait for it instead of polling, call again with wait_ms (at most 120000).",
        idle.as_secs(),
        IDLE.as_secs() / 60
    )
}

/// The refusal of an acting call on a window `label` holds, as a reply an
/// agent can act on without parsing prose: the holder, how long it has been
/// idle, when its lease runs out, and how long this call waited for it.
pub fn refused(
    window: &str,
    label: &str,
    idle: Duration,
    waited: Duration,
) -> crate::engine::ToolOutput {
    let mut out = crate::engine::ToolOutput::error(LEASED_CODE, refusal(window, label, idle));
    if let Some(body) = out.body.as_object_mut() {
        body.insert("window_id".into(), json!(window));
        body.insert("holder".into(), json!({"agent": label}));
        body.insert("idle_ms".into(), json!(idle.as_millis() as u64));
        body.insert("expires_in_ms".into(), json!(IDLE.saturating_sub(idle).as_millis() as u64));
        body.insert("waited_ms".into(), json!(waited.as_millis() as u64));
        body.insert("max_wait_ms".into(), json!(MAX_WAIT.as_millis() as u64));
    }
    out
}

/// Whether the call only opens a new window of the app (Command-N, or
/// Command-Shift-N for a private one): let through on a window another
/// session holds, since it leaves that window's page as it is and the window
/// it opens goes to the caller.
pub fn opens_new_window(tool: &str, args: &Value) -> bool {
    tool == "press_key"
        && args
            .get("keys")
            .and_then(Value::as_str)
            .and_then(|k| crate::keys::KeyCombo::parse(k).ok())
            .is_some_and(|c| is_new_window(&c))
}

/// Command-N or Command-Shift-N, nothing else held.
pub fn is_new_window(combo: &crate::keys::KeyCombo) -> bool {
    use crate::keys::{Key, Modifier};
    matches!(combo.key, Key::Char('n' | 'N'))
        && combo.modifiers.iter().any(|m| matches!(m, Modifier::Meta))
        && combo.modifiers.iter().all(|m| matches!(m, Modifier::Meta | Modifier::Shift))
}

thread_local! {
    /// The leases and the session of the call running on this thread.
    static CURRENT: RefCell<Option<(Arc<Leases>, String, String)>> = const { RefCell::new(None) };
}

/// Restores the thread's previous current call when dropped.
pub struct Entered {
    prev: Option<(Arc<Leases>, String, String)>,
}

impl Drop for Entered {
    fn drop(&mut self) {
        let prev = self.prev.take();
        CURRENT.with(|c| *c.borrow_mut() = prev);
    }
}

/// Marks `session`'s call as the one running on this thread, so the
/// platform reads its leases (the engine runs each call on one thread).
pub fn enter(leases: &Arc<Leases>, session: &str, label: &str) -> Entered {
    let prev = CURRENT.with(|c| {
        c.borrow_mut().replace((Arc::clone(leases), session.to_string(), label.to_string()))
    });
    Entered { prev }
}

/// The label of another live session holding `window`, seen from the call
/// running on this thread; `None` outside a call.
pub fn held_by_other(window: &str) -> Option<String> {
    CURRENT.with(|c| {
        let c = c.borrow();
        let (leases, session, _) = c.as_ref()?;
        leases.held_by_other_at(window, session, Instant::now())
    })
}

/// Gives `window` (opened by the running call) to its session.
pub fn adopt(window: &str) -> bool {
    CURRENT.with(|c| {
        let c = c.borrow();
        c.as_ref().is_some_and(|(leases, session, label)| {
            leases.adopt_at(window, session, label, Instant::now())
        })
    })
}

#[cfg(test)]
#[path = "leases_tests.rs"]
mod tests;
