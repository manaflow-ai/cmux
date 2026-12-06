//! Test hooks for resource topology: reservation, patch failure and close interception points, and lifecycle probes.

use super::*;

impl Mux {
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_terminal_reservation_hook_for_test(
        &self,
        hook: Option<TerminalReservationHook>,
    ) {
        *self.terminal_create_after_terminal_reservation.lock().unwrap() = hook;
    }

    /// Runs `hook` in a terminal creation after its workspace exists and
    /// before the terminal's durable reservation.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_terminal_create_after_workspace_reservation_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.terminal_create_after_workspace_reservation.lock().unwrap() = hook;
    }

    /// Runs `hook` in a reserved terminal spawn after the terminal is
    /// durably running and before its surface joins the topology.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_terminal_ready_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        let hook = hook.map(|hook| {
            let wrapped: TerminalSpawnBeforeCellPixelReconcileHook = Arc::new(move |_| hook());
            wrapped
        });
        *self.terminal_spawn_before_cell_pixel_reconcile.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_patch_failure_for_test(&self, enabled: bool) {
        self.workspace_registry.lock().unwrap().set_resource_patch_failure(enabled).unwrap();
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_patch_failures_remaining_for_test(&self, failures: u64) {
        self.workspace_registry.lock().unwrap().set_resource_patch_failures_remaining(failures);
    }

    /// Runs `hook` in each state mutation after its apply step (inside its
    /// open registry transaction) and in each terminal progress publish
    /// after its session read.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_state_commit_after_apply_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.state_commit_after_apply.lock().unwrap() = hook;
    }

    /// Runs `hook` in a resource close after its intent is stored and
    /// before the close takes the commit locks.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_close_before_commit_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.resource_close_before_commit.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_close_after_commit_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.resource_close_after_commit.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_resource_close_cleanup_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self.resource_close_cleanup.lock().unwrap() = hook;
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn resource_terminal_lifecycle_for_test(
        &self,
        terminal_id: &str,
    ) -> anyhow::Result<Option<(String, Option<String>)>> {
        Ok(self.workspace_registry.lock().unwrap().terminal_record(terminal_id)?.map(|terminal| {
            (terminal_lifecycle_name(terminal.lifecycle).to_string(), terminal.incarnation)
        }))
    }
}
