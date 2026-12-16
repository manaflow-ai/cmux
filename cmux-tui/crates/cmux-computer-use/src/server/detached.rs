//! Sessions that call with no presence connection (`session/attach`): the
//! `cmux computer-use call` CLI, one process per call, and calls another
//! machine relays (`remote:<machine>:<key>`). Nothing closes for them, so
//! their state (the element ids they were shown, their last looks) would
//! otherwise live as long as the worker. A session here ends once it made no
//! call for [`DETACHED_IDLE`], and the least recently used ones end first
//! when more than [`DETACHED_MAX`] are kept. The idle check runs on each call
//! ([`Detached::touch`]) and on the server's own clock ([`Detached::expire`],
//! every [`SWEEP_EVERY`]), so a session whose app quit, with no call after it,
//! still ends (its cursor and its menu bar row go).
//!
//! A session with an open attach is never ended here: its attach's close
//! ends it.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

/// A detached session ends after this long with no call.
pub const DETACHED_IDLE: Duration = Duration::from_secs(30 * 60);
/// A detached session's cursor hides after this long with no call (its element ids and last looks
/// stay until [`DETACHED_IDLE`]). Long enough for click/glide animations to play and for the user
/// to bring a background window to the foreground to see it.
pub const DETACHED_CURSOR_IDLE: Duration = Duration::from_secs(4);
/// The most detached sessions kept at once.
pub const DETACHED_MAX: usize = 32;
/// How often the server checks for idle detached sessions with no call coming.
pub const SWEEP_EVERY: Duration = Duration::from_secs(60);
/// How often the server checks for detached sessions with an active cursor to hide.
pub const CURSOR_SWEEP_EVERY: Duration = Duration::from_secs(1);

/// Detached sessions and when each last called.
#[derive(Default)]
pub struct Detached {
    last: HashMap<String, Instant>,
    pending: HashMap<String, u64>,
    cursor_active: HashSet<String>,
    pending_idle: HashMap<String, u64>,
    next_ticket: u64,
}

impl Detached {
    /// `session` called at `now`; `is_attached` says whether a session has an
    /// open attach (those are not tracked: their attach ends them). The
    /// sessions that end now (idle past [`DETACHED_IDLE`], or the oldest
    /// past [`DETACHED_MAX`]), never `session` itself and never an attached
    /// one.
    pub fn touch(
        &mut self,
        session: &str,
        now: Instant,
        is_attached: impl Fn(&str) -> bool,
    ) -> Vec<(String, u64)> {
        self.pending.remove(session);
        self.pending_idle.remove(session);
        if is_attached(session) {
            // A presence connection owns this session's lifetime; avoid
            // allocating an entry that the sweep would immediately remove.
            self.last.remove(session);
            self.cursor_active.remove(session);
        } else {
            if let Some(at) = self.last.get_mut(session) {
                *at = now;
            } else {
                self.last.insert(session.to_string(), now);
            }
            self.cursor_active.insert(session.to_string());
        }
        self.sweep(Some(session), now, |s| s != session && is_attached(s))
    }

    /// The sessions idle past [`DETACHED_IDLE`] at `now`, with no call coming
    /// (the server's clock); never an attached one.
    pub fn expire(
        &mut self,
        now: Instant,
        is_attached: impl Fn(&str) -> bool,
    ) -> Vec<(String, u64)> {
        self.sweep(None, now, is_attached)
    }

    /// The sessions that end at `now`, never `keep` (the caller) and never an
    /// attached one, each with its expiry ticket.
    fn sweep(
        &mut self,
        keep: Option<&str>,
        now: Instant,
        is_attached: impl Fn(&str) -> bool,
    ) -> Vec<(String, u64)> {
        let mut ended = Vec::new();
        self.last.retain(|s, at| {
            // One that attached since its last call is its attach's to end.
            if is_attached(s) {
                self.cursor_active.remove(s);
                self.pending_idle.remove(s);
                return false;
            }
            if Some(s.as_str()) != keep && now.saturating_duration_since(*at) >= DETACHED_IDLE {
                self.cursor_active.remove(s);
                self.pending_idle.remove(s);
                ended.push(s.clone());
                return false;
            }
            true
        });
        if self.last.len() > DETACHED_MAX {
            let mut by_age: Vec<(String, Instant)> =
                self.last.iter().map(|(s, at)| (s.clone(), *at)).collect();
            by_age.sort_by_key(|(_, at)| *at);
            let over = self.last.len() - DETACHED_MAX;
            for (s, _) in by_age.into_iter().filter(|(s, _)| Some(s.as_str()) != keep).take(over) {
                self.last.remove(&s);
                self.cursor_active.remove(&s);
                self.pending_idle.remove(&s);
                ended.push(s);
            }
        }
        ended.sort();
        ended
            .into_iter()
            .map(|session| {
                self.next_ticket += 1;
                self.pending.insert(session.clone(), self.next_ticket);
                (session, self.next_ticket)
            })
            .collect()
    }

    /// Claims a queued expiry only while no later call or end invalidated it.
    pub fn take_expiry(&mut self, session: &str, ticket: u64) -> bool {
        if self.pending.get(session) != Some(&ticket) {
            return false;
        }
        self.pending.remove(session);
        true
    }

    /// Whether any detached session currently has an active cursor awaiting its brief idle hide.
    pub fn has_active_cursor(&self) -> bool {
        !self.cursor_active.is_empty()
    }

    /// Explicit `session/idle` ran: mark the cursor inactive so the sweep does not wake for it.
    pub fn note_cursor_idle(&mut self, session: &str) {
        self.cursor_active.remove(session);
        self.pending_idle.remove(session);
    }

    /// Detached sessions whose cursor has been idle past [`DETACHED_CURSOR_IDLE`], each with a
    /// ticket verified by [`Self::take_cursor_idle`] so a racing new call never loses its cursor.
    pub fn idle_cursors(
        &mut self,
        now: Instant,
        is_attached: impl Fn(&str) -> bool,
    ) -> Vec<(String, u64)> {
        let mut to_idle = Vec::new();
        self.cursor_active.retain(|s| {
            if is_attached(s) {
                return false;
            }
            let Some(at) = self.last.get(s) else {
                return false;
            };
            if now.saturating_duration_since(*at) >= DETACHED_CURSOR_IDLE {
                to_idle.push(s.clone());
                return false;
            }
            true
        });
        to_idle.sort();
        to_idle
            .into_iter()
            .map(|session| {
                self.next_ticket += 1;
                self.pending_idle.insert(session.clone(), self.next_ticket);
                (session, self.next_ticket)
            })
            .collect()
    }

    /// Consumes a queued cursor-idle ticket if no newer call invalidated it.
    pub fn take_cursor_idle(&mut self, session: &str, ticket: u64) -> bool {
        if self.pending_idle.get(session).copied() == Some(ticket) {
            self.pending_idle.remove(session);
            true
        } else {
            false
        }
    }

    /// The session ended another way (`session/end`): forget it.
    pub fn forget(&mut self, session: &str) {
        self.last.remove(session);
        self.pending.remove(session);
        self.cursor_active.remove(session);
        self.pending_idle.remove(session);
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.last.len()
    }

    #[cfg(test)]
    pub fn is_empty(&self) -> bool {
        self.last.is_empty()
    }

    #[cfg(test)]
    pub fn contains(&self, session: &str) -> bool {
        self.last.contains_key(session)
    }
}

#[cfg(test)]
#[path = "detached_tests.rs"]
mod tests;
