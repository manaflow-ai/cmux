//! Pure-std user and durable-state paths shared by lean callers that do not
//! need the daemon's full OS/socket/process stack.

use std::path::PathBuf;

pub(crate) fn env_path(name: &str) -> Option<PathBuf> {
    let value = std::env::var_os(name)?;
    (!value.is_empty()).then(|| PathBuf::from(value))
}

#[cfg(not(windows))]
pub fn home_dir() -> Option<PathBuf> {
    env_path("HOME")
}

#[cfg(windows)]
pub fn home_dir() -> Option<PathBuf> {
    env_path("USERPROFILE").or_else(|| {
        let drive = std::env::var_os("HOMEDRIVE")?;
        let path = std::env::var_os("HOMEPATH")?;
        let mut home = PathBuf::from(drive);
        home.push(path);
        Some(home)
    })
}

/// Default root for durable workspace/session state. Runtime sockets stay in
/// the short-lived runtime directory; canonical identities and mutation
/// ledgers live here across daemon and machine reboots.
pub fn workspace_state_dir() -> Option<PathBuf> {
    if let Some(path) = env_path("CMUX_TUI_STATE_DIR") {
        return Some(path);
    }
    #[cfg(target_os = "macos")]
    {
        home_dir().map(|home| {
            home.join("Library").join("Application Support").join("cmux-tui").join("sessions")
        })
    }
    #[cfg(target_os = "linux")]
    {
        env_path("XDG_STATE_HOME").map(|state| state.join("cmux-tui").join("sessions")).or_else(
            || {
                home_dir()
                    .map(|home| home.join(".local").join("state").join("cmux-tui").join("sessions"))
            },
        )
    }
    #[cfg(windows)]
    {
        return env_path("LOCALAPPDATA").map(|dir| dir.join("cmux-tui").join("sessions"));
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "linux"), not(windows)))]
    {
        env_path("XDG_STATE_HOME").map(|state| state.join("cmux-tui").join("sessions")).or_else(
            || {
                home_dir()
                    .map(|home| home.join(".local").join("state").join("cmux-tui").join("sessions"))
            },
        )
    }
}
