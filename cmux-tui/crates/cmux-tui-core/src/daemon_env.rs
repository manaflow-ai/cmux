//! Environment keys that the daemon owns in every terminal it spawns.
//! Pure helpers live in `cmux_tui_hosts::daemon_env`; this module adds the
//! `SurfaceOptions` + `browser_host` wiring.

pub use cmux_tui_hosts::daemon_env::*;

/// The daemon's socket keys for every terminal it creates: `CMUX_TUI_SOCKET`
/// and `CMUX_MUX_SOCKET` (the daemon socket), and `CMUX_BROWSER_HOST_SOCKET`
/// when the daemon runs a browser host (`browser_host::terminal_env`).
pub fn add_daemon_socket_env(socket_path: &std::path::Path, options: &mut crate::SurfaceOptions) {
    let socket = socket_path.display().to_string();
    options.extra_env.push(("CMUX_TUI_SOCKET".into(), socket.clone()));
    options.extra_env.push(("CMUX_MUX_SOCKET".into(), socket));
    let has_host = crate::browser_host::host_binary_exists();
    options.extra_env.extend(crate::browser_host::terminal_env(socket_path, has_host));
}
