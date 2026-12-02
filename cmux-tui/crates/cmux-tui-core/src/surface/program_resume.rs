//! A terminal surface's OSC 7577 reports (docs/program-resume.md), handed to
//! the mux after each output chunk.

use super::*;

impl Surface {
    /// Apply the OSC 7577 reports and the prompt start this surface's last
    /// output brought, in output order. Called on the reader after the
    /// parser lock is released; almost every chunk has neither and returns
    /// after one metadata lock.
    pub(crate) fn apply_program_resume_reports(&self) {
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
            mux.apply_program_resume(self, pending);
        }
    }
}
