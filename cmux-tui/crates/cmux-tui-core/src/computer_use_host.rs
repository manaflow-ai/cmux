//! The Computer Use worker supervisor, re-exported from
//! `cmux_tui_hosts::computer_use_host` with `Mux` wiring here.

use std::path::Path;
use std::sync::Arc;

use cmux_computer_use::policy::PolicyConfig;
use serde_json::Value;

pub use cmux_tui_hosts::computer_use_host::*;

/// The policy now: the owner file when trusted, else the settings over the
/// machine's base (unrestricted on a cmux Cloud VM).
fn current_policy(mux: &Arc<crate::mux::Mux>) -> (PolicyConfig, config::Source, Option<String>) {
    let owner = config::owner_path();
    let settings = || config::from_settings(&mux.settings_effective_root(), config::base_policy());
    match config::read_owner(&owner) {
        Ok(Some(policy)) => (policy, config::Source::Owner(owner), None),
        Ok(None) => (settings(), config::Source::Settings, None),
        Err(problem) => (settings(), config::Source::Settings, Some(problem)),
    }
}

impl crate::mux::Mux {
    /// Lets this daemon (Linux, Windows, and macOS without cmux Remote) run
    /// the Computer Use worker for the daemon on `daemon_socket`, with durable
    /// state beside the daemon's own.
    #[cfg(any(target_os = "linux", target_os = "macos", windows))]
    pub(crate) fn configure_computer_use(self: &Arc<Self>, daemon_socket: &Path) {
        let Some(state_root) = crate::platform::workspace_state_dir()
            .and_then(|sessions| sessions.parent().map(Path::to_path_buf))
        else {
            return;
        };
        // macOS: the file itself, never a link it was started by, so the app
        // bundle that carries the Screen Sharing helper is found.
        #[cfg(target_os = "macos")]
        let Ok(exe) = cmux_link::app_caller::own_executable() else { return };
        #[cfg(not(target_os = "macos"))]
        let Ok(exe) = std::env::current_exe() else { return };
        let launcher: Arc<dyn Launcher> = Arc::new(platform::NativeLauncher::new(exe));
        self.configure_computer_use_with(paths_for(daemon_socket, &state_root), launcher);
    }

    /// [`Self::configure_computer_use`] with the launcher given (tests).
    pub(crate) fn configure_computer_use_with(
        self: &Arc<Self>,
        paths: Paths,
        launcher: Arc<dyn Launcher>,
    ) {
        let host = &self.computer_use;
        let (policy, source, problem) = current_policy(self);
        host.set_owner_problem(problem);
        let machine = hostname();
        host.configure(paths, launcher, machine, policy, source);
        // The worker's agent sessions: the app's menu bar, and while one acts, its live preview.
        let weak = Arc::downgrade(self);
        // Only sessions whose owner lives reach the app (computer_use_reaper.rs).
        host.on_activity(Arc::new(move |payload: Value| {
            let Some(mux) = weak.upgrade() else { return };
            mux.relay_computer_use_activity(crate::computer_use_reaper::Source::Own, payload);
        }));
        let weak = Arc::downgrade(self);
        host.set_router(Arc::new(move |ask: &PendingAsk| {
            weak.upgrade().is_some_and(|mux| {
                (crate::server_hooks::server_hooks().route_computer_use_ask)(&mux, ask)
            })
        }));
        // The owner file can appear, change or go at any time (an image
        // update, the owner's edit): re-read on every hint.
        let weak = Arc::downgrade(self);
        if let Ok(watcher) = cmux_config::Watcher::start(vec![config::owner_path()], move || {
            if let Some(mux) = weak.upgrade() {
                mux.computer_use_policy_changed();
            }
        }) {
            host.keep_watcher(watcher);
        }
    }

    /// The settings or the owner file changed: recompute and resend. A
    /// policy the app pushed (`computer-use-config`) stays until the owner
    /// file or the settings change again.
    pub(crate) fn computer_use_policy_changed(self: &Arc<Self>) {
        let host = &self.computer_use;
        if !host.configured() {
            return;
        }
        // One recompute at a time: the later one reads the later settings.
        let _ordered = host.recompute_lock();
        let (policy, source, problem) = current_policy(self);
        host.set_owner_problem(problem);
        host.set_config(policy, source);
    }
}
