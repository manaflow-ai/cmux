//! LAUNCH-NO-TCC-PROMPTS: a daemon start never starts an agent in a privacy-protected folder
//! by itself. `resume_restored` goes on with what the last daemon left (queued prompts, a cut
//! turn, the inbox, held agent messages, auto-resume retries) in each chat's own folder; an
//! agent started in ~/Downloads reads it at once and macOS asks for Downloads in cmux's name at
//! launch (Lawrence, 2026-10-30). A chat whose folder is guarded (`protected_folders.rs`) keeps
//! all of that waiting, in place, until the person shows it (`_acpmux/attach` or `_acpmux/view`
//! visible), types into it, or sends it a prompt. A hidden attach (a restored tab the app holds)
//! asks for nothing. Only the start is held: a prompt a person or an agent sends now queues
//! behind what waits, as it would behind a running turn. Off macOS the home folder itself is
//! not held (`protected_folders::restored_work_refusal`): no privacy prompt guards it there, and
//! on a fleet machine whose chats all run in it no person ever opens them, so their queues never
//! drained after a daemon update. The same holds on a Mac the fleet registry lists and does not
//! mark as a person's own ("why are sessions stuck.", Leo, 2026-12-07). A held chat
//! (`session_hold.rs`, a fleet hold) still waits for its release.

use super::*;

impl Hub {
    /// Whether `session`'s restored work waits for the person: its folder is protected and no
    /// client shows it now. Marks the hold, which `release_protected_hold` lifts.
    pub(super) fn hold_in_protected_folder(&self, session: &Session) -> bool {
        // A held chat's restored work waits for its release too (`session_hold.rs`).
        if self.session_held(session) {
            return true;
        }
        if self.shown(session) {
            return false;
        }
        let cwd = session.read_meta(|m| m.cwd.clone());
        let Some(reason) = crate::protected_folders::restored_work_refusal(&cwd) else {
            return false;
        };
        if !self.has_restored_work(session) {
            return false;
        }
        if !session.protected_hold.swap(true, Ordering::SeqCst) {
            tracing::info!(session = %session.id, "restored work waits for the person: {reason}");
        }
        true
    }

    /// Whether `session` actually has restored work waiting to run (queued prompts, un-noticed
    /// inbox items, an open subagent retry, or a failed turn that `restore_auto_resume` can
    /// retry). Closed sessions and idle sessions with nothing to resume never start an agent on
    /// startup, so holding and logging them is spurious.
    fn has_restored_work(&self, session: &Session) -> bool {
        if session.status() == SessionStatus::Closed {
            return false;
        }
        if !session.queue.lock().unwrap_or_else(|e| e.into_inner()).is_empty() {
            return true;
        }
        if session.inbox().items.iter().any(|i| !i.noticed) {
            return true;
        }
        if session.read_meta(|m| m.subagent_retry_open) {
            return true;
        }
        self.clone_of().is_none() && self.has_restorable_auto_resume(session)
    }

    /// Whether the newest turn boundary in `session`'s log is a failed turn with a retryable cause
    /// that `restore_auto_resume` could schedule. Uses the same indexed tail scan as
    /// `restore_auto_resume`.
    fn has_restorable_auto_resume(&self, session: &Session) -> bool {
        if session.auto_resume.lock().is_some() {
            return true;
        }
        if session.auto_resume_restored.load(Ordering::SeqCst)
            || session.replaced.load(Ordering::SeqCst)
            || session.turn().is_some()
        {
            return false;
        }
        let mut last = None;
        if self
            .store
            .scan_back_indexed(
                &session.id,
                0,
                u64::MAX,
                &|_, kind| kind != b"turn_started" && kind != b"turn_result",
                &mut |e| {
                    if e.kind == "turn_result" {
                        last = Some(e);
                    }
                    false
                },
            )
            .is_err()
        {
            return false;
        }
        let Some(last) = last else {
            return false;
        };
        if last.msg.get("trigger") == Some(&Value::Bool(true)) {
            return false;
        }
        let error = last.msg.get("errorText").and_then(Value::as_str).unwrap_or_default();
        last.msg.get("status").and_then(Value::as_str) == Some("failed")
            && crate::turn_errors::resume_cause(error, error).is_some()
    }

    /// What `session`'s hold for a person is (`SessionSummary::person_hold`): its folder and why
    /// it waits, or `None` when nothing waits for a person there. The folder is read only while
    /// the hold is on.
    pub(crate) fn person_hold(
        &self,
        session: &Session,
    ) -> Option<crate::protocol::session::PersonHold> {
        if !session.protected_hold.load(Ordering::SeqCst) {
            return None;
        }
        let cwd = session.read_meta(|m| m.cwd.clone());
        let reason = crate::protected_folders::restored_work_refusal(&cwd)
            .unwrap_or_else(|| format!("{} is a guarded folder", cwd.display()));
        Some(crate::protocol::session::PersonHold { folder: cwd.display().to_string(), reason })
    }

    /// The person asked for `session` (showed it, typed into it, prompted it): what a daemon
    /// start held there (`hold_in_protected_folder`) goes on now. Nothing when nothing was held.
    pub(crate) fn release_protected_hold(self: &Arc<Self>, session: &Arc<Session>) {
        if session.protected_hold.swap(false, Ordering::SeqCst) {
            tracing::info!(session = %session.id, "the person opened the chat: restored work goes on");
            self.resume_restored_as(std::slice::from_ref(session), true);
        }
    }
}
