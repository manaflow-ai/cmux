//! Test-only hooks into terminal sizing.

use super::*;
use std::sync::PoisonError;

impl Mux {
    /// Runs `hold` while this thread holds the client sizing lock (tests: a person's key must not wait for it).
    pub(crate) fn hold_client_sizing_for_test(&self, hold: &dyn Fn()) {
        let _held = self.client_sizing.lock().unwrap_or_else(PoisonError::into_inner);
        hold();
    }

    /// Pins the `latest` policy on the workspace that shows `surface`, for
    /// tests about latest-activity semantics (`latest` is also the default; the pin keeps
    /// such a test independent of the default).
    pub(crate) fn pin_latest_size_policy_for_test(&self, surface: SurfaceId) {
        let workspace = self.surface_workspace(surface).expect("surface has a workspace");
        self.set_workspace_size_policy(
            workspace,
            Some(TerminalSizingPolicy::new(
                crate::sizing_policy::TerminalSizingMode::Latest,
                Vec::new(),
                None,
            )),
        )
        .expect("pin latest size policy");
    }
}
