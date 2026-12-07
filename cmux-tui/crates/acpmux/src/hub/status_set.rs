//! Status-transition entrypoints on [`Hub`], split out of `hub/mod.rs`.

use super::{Hub, NotWaiting, Session, SessionStatus, WaitReason};

impl Hub {
    /// Sets `session`'s status. A stopped (closed) session stays closed: only a close writes
    /// Closed, and only [`Self::reopen`] leaves it. `acpmux session stop` cancels the turn and its
    /// asks and closes the session while that turn's task, its asks and an agent start are still
    /// ending; each of them read the session as open before it waited, and its write came after
    /// the close: a stopped session listed as ready again (ergo-walk2, 2026-10-25: "session stop
    /// says closed but acpmux ls still shows it ready"). The check and the write are one lock.
    ///
    /// Every status but Waiting ([`NotWaiting`]): a chat waits only through [`Self::set_waiting`],
    /// with what it waits for, so no Waiting is ever bare.
    pub(crate) fn set_status(&self, session: &Session, status: NotWaiting) {
        self.write_status(session, status.into(), None, None);
    }

    /// Sets `session` Waiting on the person for `reason`, the summary's `waitingOn` while no
    /// open ask says more (`subsession_send.rs` `waiting_on`). The only way into Waiting.
    pub(crate) fn set_waiting(&self, session: &Session, reason: WaitReason) {
        self.write_status(session, SessionStatus::Waiting, Some(reason), None);
        self.wake_snoozed_on_agent_needs_user(session);
    }

    #[cfg(test)]
    pub(crate) fn test_reopen(&self, id: &str) -> bool {
        use std::sync::atomic::Ordering;
        let Ok(session) = self.resolve(id) else { return false };
        let stops = session.stops.load(Ordering::SeqCst);
        self.reopen(&session, stops)
    }
}
