//! A terminal surface's OSC 7577 reports (docs/program-resume.md), handed to
//! the mux after each output chunk.

use super::*;

impl Surface {
    /// Queue the OSC 7577 reports and the prompt and command marks this
    /// surface's last output brought, in output order, on the mux's terminal
    /// publisher: their registry commits and process reads never hold up the
    /// next frame (#35413). Called on the reader after the parser lock is
    /// released; almost every chunk has none and returns after one metadata
    /// lock.
    pub(crate) fn apply_program_resume_reports(self: &Arc<Self>) {
        let Some(pty) = self.as_pty() else { return };
        let pending = pty
            .terminal_metadata
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take_program_resume();
        if pending.is_empty() {
            return;
        }
        if let Some(mux) = pty.mux.upgrade() {
            mux.queue_program_resume(self, pending);
        }
    }
}
