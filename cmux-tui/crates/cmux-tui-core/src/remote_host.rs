//! The cmux Remote host supervisor, re-exported from
//! `cmux_tui_hosts::remote_host` with `Mux` wiring here.

pub use cmux_tui_hosts::remote_host::*;

#[cfg(unix)]
struct MuxRemoteHostOwner(std::sync::Weak<crate::mux::Mux>);

#[cfg(unix)]
impl RemoteHostOwner for MuxRemoteHostOwner {
    fn emit_screen_device_changed(&self, device_id: Option<String>) {
        if let Some(mux) = self.0.upgrade() {
            mux.emit(crate::MuxEvent::ScreenDeviceChanged(device_id));
        }
    }

    fn emit_computer_use_preview(&self, payload: std::sync::Arc<serde_json::Value>) {
        if let Some(mux) = self.0.upgrade() {
            mux.emit(crate::MuxEvent::ComputerUsePreview(payload));
        }
    }

    fn is_alive(&self) -> bool {
        self.0.upgrade().is_some()
    }
}

#[cfg(unix)]
impl crate::mux::Mux {
    /// Lets this daemon run cmux Remote (macOS): the host for the daemon on
    /// `daemon_socket`, with durable state beside the daemon's own.
    pub fn configure_remote_host(self: &std::sync::Arc<Self>, daemon_socket: &std::path::Path) {
        // Linux runs Computer Use in the daemon's own worker, not cmux Remote. So does a Mac
        // whose cmux build embeds no cmux Remote (Release and NIGHTLY): its worker runs in the
        // Screen Sharing helper (computer_use_host/macos.rs). cmux Remote stays configured for
        // its status and app permissions either way.
        #[cfg(target_os = "linux")]
        self.configure_computer_use(daemon_socket);
        #[cfg(target_os = "macos")]
        if !bundled() {
            self.configure_computer_use(daemon_socket);
        }
        let Some(state_root) = crate::platform::workspace_state_dir()
            .and_then(|sessions| sessions.parent().map(std::path::Path::to_path_buf))
        else {
            return;
        };
        let mux = std::sync::Arc::downgrade(self);
        // Only sessions whose owner lives reach the app (computer_use_reaper.rs); while one
        // acts, its live preview reaches the app from the worker.
        self.remote_host.on_activity(std::sync::Arc::new(move |payload| {
            if let Some(mux) = mux.upgrade() {
                mux.relay_computer_use_activity(
                    crate::computer_use_reaper::Source::Remote,
                    payload,
                );
            }
        }));
        let owner: std::sync::Arc<dyn RemoteHostOwner> =
            std::sync::Arc::new(MuxRemoteHostOwner(std::sync::Arc::downgrade(self)));
        self.remote_host.configure(paths_for(daemon_socket, &state_root), Some(owner));
        // No cmux Remote on Linux: the machine's screen is its cmux-rd host's device.
        #[cfg(target_os = "linux")]
        self.remote_host.watch_linux_screen();
        // An agent's share turns itself off with no viewer: the host's status says who views,
        // and the host's own session may turn sharing off (the hub allows it that much).
        let agents = std::sync::Arc::clone(&self.remote_agents);
        self.remote_host.observe_viewer(Box::new(move |viewer| agents.viewer(viewer)));
        let mux = std::sync::Arc::downgrade(self);
        self.remote_agents.set_turn_off(Box::new(move || {
            let mux = mux.upgrade().ok_or("the daemon is stopping")?;
            mux.remote_host.call("screen.share", serde_json::json!({"on": false})).map(|_| ())
        }));
    }

    /// An agent's turn ended: `session` (or, with `prefix`, every session
    /// whose key starts with it) is no longer using Computer Use. Returns at
    /// once; the worker is told on a thread of its own.
    pub(crate) fn computer_use_turn_ended(
        &self,
        session: String,
        prefix: bool,
    ) {
        self.remote_host.notify_turn_ended(&self.computer_use, session, prefix);
    }

    /// Opens the daemon's `preview/watch` connection to the worker unless
    /// one is open. Returns at once.
    pub(crate) fn ensure_computer_use_preview(self: &std::sync::Arc<Self>) {
        let owner: std::sync::Arc<dyn RemoteHostOwner> =
            std::sync::Arc::new(MuxRemoteHostOwner(std::sync::Arc::downgrade(self)));
        self.remote_host.ensure_preview(&self.computer_use, owner);
    }
}

#[cfg(not(unix))]
impl crate::mux::Mux {
    pub fn configure_remote_host(self: &std::sync::Arc<Self>, daemon_socket: &std::path::Path) {
        // Windows runs Computer Use in the daemon's own worker.
        #[cfg(windows)]
        self.configure_computer_use(daemon_socket);
        #[cfg(not(windows))]
        let _ = daemon_socket;
    }
}
