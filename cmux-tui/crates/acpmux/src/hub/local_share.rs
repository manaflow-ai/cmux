//! Part of `Hub`; see `hub/mod.rs`. The sessions AutoCloud's local share counts
//! (`placement/local_share.rs`).

use super::*;

impl Hub {
    /// This host's sessions as the local share counts them: those whose agent runs, and how many
    /// were made within `window_ms` of `now_ms` and run no agent yet (starts in flight, each one
    /// lane against the share).
    pub(crate) fn share_sessions(&self, now_ms: u64, window_ms: u64) -> (Vec<Arc<Session>>, u64) {
        let (mut live, mut starting) = (Vec::new(), 0);
        for s in self.session_handles() {
            match s.status() {
                SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting => {
                    live.push(s)
                }
                SessionStatus::Idle
                    if now_ms.saturating_sub(s.read_meta(|m| m.created_at)) <= window_ms =>
                {
                    starting += 1
                }
                _ => {}
            }
        }
        (live, starting)
    }
}
