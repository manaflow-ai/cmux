//! A peer link's side of `_acpmux/session_patch` (`server/session_patch.rs`, version 2).
//!
//! The link asks for patches in its `initialize` (`sessionChangedDelta: 2`). A peer that knows
//! version 2 then sends each chat's row whole once, as `session_changed` with a `rowSeq`, and
//! each change after it as a patch of the row before. This keeps the last row of each chat the
//! link heard whole or patched, makes every patch a whole row again, and hands the hub that row
//! as the `session_changed` it always read: nothing past the read loop knows patches exist.
//!
//! A patch that does not apply to what is held (its `baseRowSeq` is not the held row's, or the
//! row was let go here) is dropped with the row, and the link asks the peer for the row whole
//! (`_acpmux/session_resync`); the patches that come before it are dropped too, since the whole
//! row is newer than each. A peer before version 2 reads `2` as not asking and sends whole rows
//! with no `rowSeq`: they pass as they are and nothing is held.
//!
//! Why: the link got every change of every chat it attached whole, 37 to 77 KB a row with the
//! time breakdown and the tools, on every record of a running turn: 142 KiB a turn on a desktop
//! pair, idle or under duress (transport pair matrix, long cell, 2026-11-24).
//!
//! Shared, not copied: the held row is an `Arc`, and the row a patch makes whole goes to the hub
//! as that `Arc` ([`HeldRows::session`]). Each patch was a deep copy of the 37-77 KB row on the
//! link's read loop (`held.row.clone()`), whether or not the hub kept it (it folds a session's
//! changes in a run to the last, `peers/changes.rs`, and the outbox supersedes queued ones); on
//! cosmic-gray under load that read loop was about a core of acpmux (2026-12-10). Now a patch
//! copies the row only when the hub still holds the one before (`Arc::make_mut`), and the hub
//! copies only a row it keeps.
//!
//! Bounded: at most [`MAX_ROWS`] chats' rows and [`MAX_BYTES`] of them (each counted as the
//! frame that made it, and each patch's frame added), past which the ones heard longest ago are
//! let go, as the peer lets go the ones it sent longest ago.

use crate::rpc::method;
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;

/// What the link asks for in `initialize` `_meta.acpmux.sessionChangedDelta`.
pub(crate) const VERSION: u64 = crate::server::session_patch::VERSION;

/// The most chats whose row one link holds: the peer keeps as many (`session_patch::MAX_ROWS`).
pub(crate) const MAX_ROWS: usize = crate::server::session_patch::MAX_ROWS;

/// The most bytes of rows one link holds.
pub(crate) const MAX_BYTES: usize = 32 << 20;

#[derive(Debug)]
struct Held {
    /// When it was last held whole or patched, in [`HeldRows::order`].
    stamp: u64,
    row_seq: u64,
    row: Arc<Value>,
    bytes: usize,
}

/// One link's rows, from its open to its end: the peer forgets what it sent at each `initialize`.
#[derive(Debug, Default)]
pub(crate) struct HeldRows {
    rows: HashMap<String, Held>,
    /// Oldest first, each with its stamp: an entry whose row was held again since (another
    /// stamp) or let go is stale and skipped.
    order: VecDeque<(String, u64)>,
    stamps: u64,
    bytes: usize,
    /// The chats the link asked the peer to resend whole: asked once until it comes.
    resyncing: HashSet<String>,
    /// The row the last notice read stands for, when it is held: [`HeldRows::session`] hands it on.
    out: Option<Arc<Value>>,
}

/// What one notice is once read.
#[derive(Debug, PartialEq)]
pub(crate) enum Read {
    /// Pass it on as it came.
    Pass,
    /// A patch made whole: it is now a `session_changed` with the row in `session`.
    Changed,
    /// Drop it. `Some(id)`: ask the peer for that chat's row whole.
    Drop(Option<String>),
}

impl HeldRows {
    /// Reads one notice `m` with `p` (its params), `bytes` its frame's length. A patch that
    /// applies becomes the `session_changed` it stands for, in `p`.
    pub(crate) fn read(&mut self, m: &str, p: &mut Value, bytes: usize) -> Read {
        self.out = None;
        if m == method::MUX_SESSION_CHANGED {
            self.whole(p, bytes);
            return Read::Pass;
        }
        if m != method::MUX_SESSION_PATCH {
            return Read::Pass;
        }
        let Some(id) = p.get("sessionId").and_then(Value::as_str).map(str::to_owned) else {
            return Read::Drop(None);
        };
        let base = p.get("baseRowSeq").and_then(Value::as_u64);
        let row_seq = p.get("rowSeq").and_then(Value::as_u64);
        let patch = p.as_object_mut().and_then(|o| o.remove("patch"));
        let stamp = self.stamps + 1;
        let applied = match (self.rows.get_mut(&id), base, row_seq, patch) {
            (Some(held), Some(base), Some(row_seq), Some(patch)) if held.row_seq == base => {
                // A copy only when the hub still holds the row before this one.
                crate::server::session_patch::apply(Arc::make_mut(&mut held.row), &patch).then(
                    || {
                        held.row_seq = row_seq;
                        held.bytes += bytes;
                        // Patched is used: the peer lets the row it sent longest ago go
                        // (`session_patch.rs` `SentRows`), so this side does too.
                        held.stamp = stamp;
                        Arc::clone(&held.row)
                    },
                )
            }
            _ => None,
        };
        let Some(row) = applied else {
            self.let_go(&id);
            // Asked once; the whole row it brings is newer than every patch until then.
            return Read::Drop(self.resyncing.insert(id.clone()).then_some(id));
        };
        self.stamps = stamp;
        self.order.push_back((id.clone(), stamp));
        self.bytes += bytes;
        if let Some(o) = p.as_object_mut() {
            o.remove("baseRowSeq");
        }
        self.out = Some(row);
        self.trim(&id);
        Read::Changed
    }

    /// The row of the `session_changed` just read in `p`: the held one, shared, else `p`'s own
    /// `session`, taken. Call it once per notice read, before the next.
    pub(crate) fn session(&mut self, p: &mut Value) -> Arc<Value> {
        self.out.take().unwrap_or_else(|| {
            Arc::new(p.get_mut("session").map(Value::take).unwrap_or(Value::Null))
        })
    }

    /// A whole row: held when it has a `rowSeq` (the peer sends patches of it next).
    fn whole(&mut self, p: &mut Value, bytes: usize) {
        let Some(id) = p.get("sessionId").and_then(Value::as_str).map(str::to_owned) else {
            return;
        };
        let id = id.as_str();
        if p.get("kind").and_then(Value::as_str) == Some("purged") {
            self.let_go(id);
            self.resyncing.remove(id);
            return;
        }
        let Some(row_seq) = p.get("rowSeq").and_then(Value::as_u64) else { return };
        let Some(row) = p.get_mut("session").filter(|s| s.is_object()).map(Value::take) else {
            return;
        };
        let row = Arc::new(row);
        self.let_go(id);
        self.resyncing.remove(id);
        self.stamps += 1;
        let stamp = self.stamps;
        self.rows.insert(id.to_owned(), Held { stamp, row_seq, row: Arc::clone(&row), bytes });
        self.out = Some(row);
        self.order.push_back((id.to_owned(), stamp));
        self.bytes += bytes;
        self.trim(id);
    }

    fn let_go(&mut self, id: &str) {
        if let Some(gone) = self.rows.remove(id) {
            self.bytes -= gone.bytes;
        }
    }

    /// Lets the oldest rows go past the bounds, `keep` last.
    fn trim(&mut self, keep: &str) {
        while self.rows.len() > MAX_ROWS || self.bytes > MAX_BYTES {
            let Some((oldest, stamp)) = self.order.pop_front() else { break };
            if self.rows.get(&oldest).is_none_or(|held| held.stamp != stamp) {
                continue;
            }
            if oldest == keep && self.rows.len() > 1 {
                self.order.push_back((oldest, stamp));
                continue;
            }
            self.let_go(&oldest);
        }
        // Rows held again or let go leave stale entries; keep the queue near the rows' count.
        if self.order.len() > 2 * MAX_ROWS {
            let rows = &self.rows;
            self.order.retain(|(id, stamp)| rows.get(id).is_some_and(|held| held.stamp == *stamp));
        }
    }

    #[cfg(test)]
    pub(crate) fn held(&self, id: &str) -> Option<(u64, &Value)> {
        self.rows.get(id).map(|h| (h.row_seq, &*h.row))
    }

    #[cfg(test)]
    pub(crate) fn bytes(&self) -> usize {
        self.bytes
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "peer_row_patch_tests.rs"]
mod tests;
