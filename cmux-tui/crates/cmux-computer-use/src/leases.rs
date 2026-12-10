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
//! Observing calls never claim and are never refused: reading a window does
//! not change it. The platform reads [`held_by_other`] so that a read never
//! reorders windows another agent holds ([`crate::platform`]'s uncover on
//! macOS).

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

/// The error code of an acting call on a window another session holds.
pub const LEASED_CODE: &str = "window_leased";

/// How long a lease outlives its session's last call on any window.
pub const IDLE: Duration = Duration::from_secs(10 * 60);

#[derive(Clone, Debug)]
struct Lease {
    session: String,
    label: String,
    last: Instant,
}

/// The leases of one engine (one Computer Use worker serves every session
/// of a cmux app).
#[derive(Debug, Default)]
pub struct Leases {
    map: Mutex<HashMap<String, Lease>>,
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
        let mut map = self.map();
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
    }
}

/// The refusal for an acting call on a window `label` holds.
pub fn refusal(window: &str, label: &str, idle: Duration) -> String {
    format!(
        "window {window} is in use by another agent ({label}, its last call {}s ago): two agents in one window click and type into each other's pages, so nothing was done. Use a window of your own: press_key cmd+n on any window of the app opens one that is yours (its window_id is in the result), or pick a window list_windows shows without leased_by. The lease ends when that agent's session ends or after {} min without a call.",
        idle.as_secs(),
        IDLE.as_secs() / 60
    )
}

/// Whether the call only opens a new window of the app (Command-N, or
/// Command-Shift-N for a private one): let through on a window another
/// session holds, since it leaves that window's page as it is and the window
/// it opens goes to the caller.
pub fn opens_new_window(tool: &str, args: &serde_json::Value) -> bool {
    tool == "press_key"
        && args
            .get("keys")
            .and_then(serde_json::Value::as_str)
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
