//! Part of `subsessions.rs`: each parent's children that are not closed, the live ones among
//! them, which count toward its width limit (`maxChildren`), and the slots starts in flight
//! reserve. A child is live while its harness is alive (`holds_width_slot`); its entry follows
//! every status write, under the child's meta lock (`Hub::set_status`). A child that is not live
//! but has a prompt on its way to a turn counts too (`Hub::waking_children`).
//!
//! The index is a leaf lock: nothing else is locked while it is held, so it may be taken under
//! any other lock.

use super::*;
use std::collections::BTreeSet;

/// The open and live children of each parent, and the slots reserved by starts in flight.
#[derive(Default)]
pub struct Index {
    state: StdMutex<IndexState>,
}

#[derive(Default)]
struct IndexState {
    /// Children not closed.
    open: HashMap<String, BTreeSet<String>>,
    /// A number new with each change of a parent's open children, while it has any
    /// ([`Index::generation`]).
    open_changes: HashMap<String, u64>,
    /// The last number given out in `open_changes`.
    changes: u64,
    /// Children whose harness is alive: a subset of `open`.
    live: HashMap<String, BTreeSet<String>>,
    reserved: HashMap<String, u32>,
    /// Every short name a child of each parent has or had, open or closed;
    /// a failed start keeps its name, so a name is never given twice.
    names: HashMap<String, BTreeSet<String>>,
    /// Account-switch reparenting redirect (`old_parent -> new_parent`), recorded atomically with
    /// the open-children snapshot so in-flight starts follow the successor when they settle.
    reparented_to: HashMap<String, String>,
}

/// Notes `child` of `parent` in or out of `sets`; whether that changed it.
fn note(sets: &mut HashMap<String, BTreeSet<String>>, parent: &str, child: &str, on: bool) -> bool {
    if on {
        sets.entry(parent.to_owned()).or_default().insert(child.to_owned())
    } else if let Some(set) = sets.get_mut(parent) {
        let removed = set.remove(child);
        if set.is_empty() {
            sets.remove(parent);
        }
        removed
    } else {
        false
    }
}

impl Index {
    fn lock(&self) -> std::sync::MutexGuard<'_, IndexState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Notes `child` of `parent` as open or closed, live or not, from its status.
    pub(in crate::hub) fn note_status(&self, parent: &str, child: &str, status: SessionStatus) {
        let mut s = self.lock();
        if note(&mut s.open, parent, child, status != SessionStatus::Closed) {
            if s.open.contains_key(parent) {
                s.changes += 1;
                let changes = s.changes;
                s.open_changes.insert(parent.to_owned(), changes);
            } else {
                s.open_changes.remove(parent);
            }
        }
        note(&mut s.live, parent, child, holds_width_slot(status));
    }

    /// A number that changes whenever `parent`'s open children do ([`Index::open_count`], a
    /// summary's `children`), so its cached closed row is rebuilt then
    /// (`Hub::cached_closed_summary`) and not on other chats' changes. 0 while it has none:
    /// never given out while it has some.
    pub(in crate::hub) fn generation(&self, parent: &str) -> u64 {
        self.lock().open_changes.get(parent).copied().unwrap_or(0)
    }

    /// Notes a loaded child's short name as taken.
    pub(in crate::hub) fn note_name(&self, parent: &str, short: &str) {
        self.lock().names.entry(parent.to_owned()).or_default().insert(short.to_owned());
    }

    /// Takes the first free short name of `parent` from `base`, `base-2`, ...
    pub(in crate::hub) fn claim_name(&self, parent: &str, base: &str) -> String {
        let mut s = self.lock();
        let taken = s.names.entry(parent.to_owned()).or_default();
        let short = (1..)
            .map(|n| if n == 1 { base.to_owned() } else { format!("{base}-{n}") })
            .find(|n| !taken.contains(n))
            .unwrap_or_else(|| base.to_owned());
        taken.insert(short.clone());
        short
    }

    /// Moves an open child's index entries from `old_parent` to `new_parent` (account-switch
    /// fork reparenting). Keeps `short_name` reserved on `old_parent` so historical names are
    /// never reused there, and also claims `short_name` on `new_parent`.
    pub(in crate::hub) fn reparent(
        &self,
        old_parent: &str,
        new_parent: &str,
        child: &str,
        short_name: &str,
        status: SessionStatus,
    ) {
        if old_parent == new_parent {
            return;
        }
        let mut s = self.lock();
        if note(&mut s.open, old_parent, child, false) {
            if s.open.contains_key(old_parent) {
                s.changes += 1;
                let changes = s.changes;
                s.open_changes.insert(old_parent.to_owned(), changes);
            } else {
                s.open_changes.remove(old_parent);
            }
        }
        note(&mut s.live, old_parent, child, false);
        if note(&mut s.open, new_parent, child, status != SessionStatus::Closed) {
            s.changes += 1;
            let changes = s.changes;
            s.open_changes.insert(new_parent.to_owned(), changes);
        }
        note(&mut s.live, new_parent, child, holds_width_slot(status));
        if !short_name.is_empty() {
            s.names.entry(new_parent.to_owned()).or_default().insert(short_name.to_owned());
        }
    }

    /// Atomically records an account-switch reparent redirect `old_parent -> new_parent` and
    /// returns the open children currently under `old_parent`.
    pub(in crate::hub) fn record_reparent_and_open_children(
        &self,
        old_parent: &str,
        new_parent: &str,
    ) -> Vec<String> {
        let mut s = self.lock();
        if old_parent != new_parent {
            s.reparented_to.insert(old_parent.to_owned(), new_parent.to_owned());
        }
        s.open.get(old_parent).map(|set| set.iter().cloned().collect()).unwrap_or_default()
    }

    /// Returns the account-switch successor of `parent`, if `parent` was reparented.
    pub(in crate::hub) fn reparent_target(&self, parent: &str) -> Option<String> {
        self.lock().reparented_to.get(parent).cloned()
    }

    /// Atomically notes `child` of `parent` and returns any recorded reparent successor for `parent`.
    fn note_status_and_reparent_target(
        &self,
        parent: &str,
        child: &str,
        status: SessionStatus,
    ) -> Option<String> {
        let mut s = self.lock();
        if note(&mut s.open, parent, child, status != SessionStatus::Closed) {
            if s.open.contains_key(parent) {
                s.changes += 1;
                let changes = s.changes;
                s.open_changes.insert(parent.to_owned(), changes);
            } else {
                s.open_changes.remove(parent);
            }
        }
        note(&mut s.live, parent, child, holds_width_slot(status));
        s.reparented_to.get(parent).cloned()
    }

    /// The open (not closed) children of `parent`.
    pub(in crate::hub) fn open_children(&self, parent: &str) -> Vec<String> {
        self.lock().open.get(parent).map(|s| s.iter().cloned().collect()).unwrap_or_default()
    }

    /// How many children of `parent` are live.
    pub fn live_count(&self, parent: &str) -> u32 {
        self.lock().live.get(parent).map_or(0, |s| s.len() as u32)
    }

    /// How many children of `parent` use a width slot: live, or among `waking` (children with a
    /// prompt on its way, `Hub::waking_children`) and open but not live now.
    pub(super) fn used(&self, parent: &str, waking: &[String]) -> u32 {
        Self::used_in(&self.lock(), parent, waking)
    }

    fn used_in(s: &IndexState, parent: &str, waking: &[String]) -> u32 {
        let live = s.live.get(parent);
        let open = s.open.get(parent);
        let resting = |c: &&String| {
            open.is_some_and(|o| o.contains(*c)) && !live.is_some_and(|l| l.contains(*c))
        };
        live.map_or(0, |set| set.len() as u32) + waking.iter().filter(resting).count() as u32
    }

    /// How many children of `parent` are open.
    pub fn open_count(&self, parent: &str) -> u32 {
        self.lock().open.get(parent).map_or(0, |s| s.len() as u32)
    }

    /// Reserves one child slot of `parent` under `max`, or returns how many are used ([`used`])
    /// or reserved.
    ///
    /// [`used`]: Self::used
    pub(in crate::hub) fn reserve<'a>(
        &'a self,
        parent: &'a str,
        max: u32,
        waking: &[String],
    ) -> Result<Reservation<'a>, u32> {
        let mut s = self.lock();
        let used = Self::used_in(&s, parent, waking) + s.reserved.get(parent).copied().unwrap_or(0);
        if used >= max {
            return Err(used);
        }
        *s.reserved.entry(parent.to_owned()).or_default() += 1;
        Ok(Reservation { index: self, parent })
    }

    fn release(&self, parent: &str) {
        let mut s = self.lock();
        if let Some(n) = s.reserved.get_mut(parent) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                s.reserved.remove(parent);
            }
        }
    }
}

/// One width slot held by a start in flight; dropped (an error, a panic, a
/// cancelled request) it frees the slot.
pub(in crate::hub) struct Reservation<'a> {
    index: &'a Index,
    parent: &'a str,
}

impl Reservation<'_> {
    /// The start made `child`: it holds the slot from now on while it is
    /// live. Under the child's meta lock, like every other
    /// change of its entry ([`Hub::set_status`]), so the index follows the
    /// order of the status writes.
    pub(in crate::hub) fn settle(self, child: &Session) -> (String, Option<String>) {
        let m = child.meta.lock().unwrap_or_else(|e| e.into_inner());
        // Settle against the child's current parent under its metadata lock: if the child was
        // already moved to an account-switch successor during startup, never re-add a stale
        // open/live entry under the original parent.
        let actual_parent =
            m.subsession.as_ref().map(|l| l.started_by.as_str()).unwrap_or(self.parent);
        let next = self.index.note_status_and_reparent_target(actual_parent, &child.id, m.status);
        (actual_parent.to_owned(), next)
    }
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        self.index.release(self.parent);
    }
}

/// A live child: its harness can still do work. `Ready` means the harness process
/// is alive between turns; `Running` and `Waiting` cover an active turn and a prompt waiting for
/// input. `Idle` has no harness process, and `Disconnected` records a dead one.
pub(super) fn holds_width_slot(status: SessionStatus) -> bool {
    matches!(status, SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subsession_width_tests.rs"]
mod width_tests;
