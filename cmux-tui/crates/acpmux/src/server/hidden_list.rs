//! Hidden-page list-update suppression (`Conn::leaves_out_row`, `Conn::sync_list_hidden_locked`,
//! and remote attach/view helpers).
//!
//! When a page is hidden (either via page-level `_acpmux/view {visible: false}` notification or
//! because all of its attached chats—local or remote—are hidden with `quietHidden: true`),
//! `interest` stops routing other chats' watch events to this connection and `Outbound` suppresses
//! any in-flight list notices rather than queuing them until `shed_list_notices` triggers. On
//! show, routing resumes and one `_acpmux/lagged` (`watch: true`, `reason: "hidden"`) catch-up
//! notice is emitted if the list moved while hidden.

use super::*;

/// A connection's hidden-page state (`Conn::hidden`).
#[derive(Default)]
pub(super) struct Hidden {
    /// Page-level hidden flag set by `_acpmux/view` notifications (e.g. a hidden or frozen tab
    /// before attaching a session, or a hidden New Tab page).
    pub(super) page: AtomicBool,
    /// Non-zero (`list_seq + 1`) while other chats' list updates are paused because this page is
    /// hidden (`is_list_hidden_locked`): `interest` stops routing watch events and `outbound`
    /// drops any in-flight list notices until the page shows again.
    list_at: AtomicU64,
    /// The harness feed's notes (`_acpmux/harnesses_changed`, a model connections or start mode
    /// change) that came while this watching page was hidden: the latest of each kind, sent when
    /// it shows (`Conn::watch_note_or_owe`). At most one per kind, never a queue.
    owed_notes: StdMutex<Vec<Value>>,
}

impl Conn {
    /// Whether this connection currently represents a hidden page that should receive no other
    /// chats' list updates (never a peer daemon's link): either `Hidden::page` is set, or every
    /// attached chat (local or remote) is hidden with `quiet_hidden`.
    pub(super) fn is_list_hidden_locked(&self, subs: &HashMap<String, SubOpts>) -> bool {
        if view::a_link(self) {
            return false;
        }
        if self.hidden.page.load(Ordering::SeqCst) {
            return true;
        }
        !subs.is_empty() && subs.values().all(|sub| sub.quiet_hidden && sub.hidden)
    }

    /// Fast lock-free check for whether other chats' list updates are currently paused for hiding.
    pub(super) fn is_list_hidden(&self) -> bool {
        self.hidden.list_at.load(Ordering::SeqCst) != 0
    }

    /// Synchronizes `interest` watch routing and `outbound` list pausing with the connection's
    /// hidden state under `subs`' lock. Returns the number of missed list updates when leaving the
    /// hidden state while watching (0 otherwise), so the caller can emit one catch-up notice.
    /// Out of hiding, it also sends the harness feed's notes held meanwhile (`watch_note_or_owe`),
    /// before that notice.
    pub(super) fn sync_list_hidden_locked(
        &self,
        hub: &Hub,
        subs: &HashMap<String, SubOpts>,
    ) -> u64 {
        let hidden = self.is_list_hidden_locked(subs);
        let was_hidden = self.hidden.list_at.load(Ordering::SeqCst);
        if hidden {
            if was_hidden == 0 {
                let cursor = hub.list_cursor().0;
                self.hidden.list_at.store(cursor.saturating_add(1), Ordering::SeqCst);
                let _ = self.out.set_list_paused(true);
                if self.watch_all.load(Ordering::SeqCst) {
                    self.interest.set_watching(false);
                }
            }
            return 0;
        }
        // Not hidden by the check the fan-out holds notes by, whether or not `Hidden::list_at` said
        // so (a chat subscribed with no sync after it): what it held goes now.
        let owed = std::mem::take(&mut *self.hidden.owed_notes.lock_or_recover());
        if self.watch_all.load(Ordering::SeqCst) {
            for note in owed {
                harness_admin::watch_note(self, note);
            }
        }
        if was_hidden != 0 {
            self.hidden.list_at.store(0, Ordering::SeqCst);
            let paused_dropped = self.out.set_list_paused(false);
            let rows_dropped = self.rows_left_out.swap(0, Ordering::SeqCst);
            let seq_at_hide = was_hidden - 1;
            let cursor_moved = hub.list_cursor().0.saturating_sub(seq_at_hide);
            if self.watch_all.load(Ordering::SeqCst) {
                *self.sent_rows.lock_or_recover() =
                    session_patch::SentRows::bounded(session_patch::bound(self.raw_text));
                self.interest.set_watching(true);
                return paused_dropped.saturating_add(rows_dropped).max(cursor_moved);
            }
            return 0;
        }
        self.rows_left_out.swap(0, Ordering::SeqCst)
    }

    /// A note of the harness feed (`harness_admin::watch_note`) for this watching connection: sent
    /// now, or, while its page is hidden, held until it shows (`sync_list_hidden_locked`). Held,
    /// not dropped: `_acpmux/harnesses_changed` is the only word a page gets that a model probe
    /// changed a list (2026-12-06: Antigravity's Gemini 4 Neon levels never reached a New Tab
    /// page whose window was covered while the probe ran), and the catch-up `_acpmux/lagged` a
    /// shown page gets makes it read the chat list again, not the harnesses. Only the latest note
    /// of each kind is held (`harness_admin::same_note_kind`): each carries the whole state, so a
    /// page hidden through many changes hears one notice per kind, and a hidden page still wakes
    /// for none. Checked and held under `subs`' lock, as the show that sends it decides.
    pub(super) fn watch_note_or_owe(&self, note: Value) {
        let subs = self.subs.lock_or_recover();
        if self.is_list_hidden_locked(&subs) {
            let mut owed = self.hidden.owed_notes.lock_or_recover();
            owed.retain(|held| !harness_admin::same_note_kind(held, &note));
            owed.push(note);
            return;
        }
        drop(subs);
        harness_admin::watch_note(self, note);
    }

    /// Sends one catch-up `_acpmux/lagged` (`watch: true`, `reason: "hidden"`) when `dropped > 0`.
    pub(super) fn send_hidden_list_catchup(&self, dropped: u64) {
        if dropped > 0 {
            let notice =
                json!({"dropped": dropped, "reason": "hidden", "watch": true, "sessionIds": []});
            self.send(&Message::notification("_acpmux/lagged", notice));
        }
    }

    /// Whether another chat's `session_changed` row is left out here: every chat this connection
    /// attached (local or remote) is hidden from a client that draws nothing then
    /// (`SubOpts::quiet_hidden`, the app's pane), or the page itself is marked hidden
    /// (`Hidden::page`). Counted under the lock `_acpmux/view` shows a chat under
    /// (`rows_left_out`).
    // perf-hot: 1us acpmux-row-fanout (every row change, per watching connection)
    pub(super) fn leaves_out_row(&self) -> bool {
        let subs = self.subs.lock_or_recover();
        if !self.is_list_hidden_locked(&subs) {
            let rows = self.rows_left_out.swap(0, Ordering::SeqCst);
            self.send_hidden_list_catchup(rows);
            return false;
        }
        self.rows_left_out.fetch_add(1, Ordering::SeqCst);
        true
    }

    /// Turns its watch on or off (`_acpmux/watch {enabled}`): off, the other chats' changes no
    /// longer wake its fan-out (`interest.rs`); on, it hears from the next change (unless this
    /// page is currently hidden, in which case routing resumes on show with one catch-up notice).
    pub(super) fn set_watching(&self, on: bool, list_seq: u64) {
        let subs = self.subs.lock_or_recover();
        if on {
            self.watch_all.store(true, Ordering::SeqCst);
            if self.is_list_hidden_locked(&subs) {
                self.hidden.list_at.store(list_seq.saturating_add(1), Ordering::SeqCst);
                let _ = self.out.set_list_paused(true);
                self.interest.set_watching(false);
            } else {
                self.interest.set_watching(true);
            }
        } else {
            self.watch_all.store(false, Ordering::SeqCst);
            self.interest.set_watching(false);
            self.rows_left_out.store(0, Ordering::SeqCst);
            // Off is a pause the page reads the harnesses again after (direct.ts `showChanged`).
            self.hidden.owed_notes.lock_or_recover().clear();
        }
    }
}

/// Builds `SubOpts` for a remote `_acpmux/attach`, preserving `visible` and `quietHidden`.
pub(super) fn remote_attach_opts(conn: &Conn, params: &Value) -> Result<SubOpts, RpcError> {
    let filter = crate::hub::EventFilter::parse(params.get("kinds"))?;
    let event_stream = params.get("eventStream").and_then(Value::as_bool).unwrap_or(false);
    let hidden = !view::shows_person(conn, params.get("visible"));
    let quiet_hidden = params.get("quietHidden") == Some(&Value::Bool(true)) && !view::a_link(conn);
    Ok(SubOpts { event_stream, filter, hidden, quiet_hidden, ..SubOpts::default() })
}

/// Updates local remote-sub visibility when an unauthored `_acpmux/view` is forwarded to a peer.
pub(super) fn maybe_view_remote(hub: &Hub, conn: &Conn, m: &str, id: &str, params: &Value) {
    if m == method::MUX_VIEW
        && !crate::author::present(params)
        && let Some(visible) = params.get("visible").and_then(Value::as_bool)
    {
        view::view_remote(hub, conn, id, visible);
    }
}
