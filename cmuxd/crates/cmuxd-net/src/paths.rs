use std::path::PathBuf;

/// Resolve the OS-native default local IPC endpoint:
/// - Linux / Debian: `$CMUXD_SOCKET_PATH` -> `$XDG_RUNTIME_DIR/cmuxd/cmuxd-v2.sock` -> `$HOME/.local/state/cmuxd/cmuxd-v2.sock`
/// - macOS:          `$CMUXD_SOCKET_PATH` -> `$HOME/Library/Application Support/cmuxd/cmuxd-v2.sock`
/// - Windows:        `%CMUXD_SOCKET_PATH%` -> `\\.\pipe\cmuxd-v2-<user>` (or `\\.\pipe\cmuxd-v2`)
pub fn default_local_endpoint() -> PathBuf {
    if let Ok(path) = std::env::var("CMUXD_SOCKET_PATH")
        && !path.is_empty()
    {
        return PathBuf::from(path);
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME")
            && !home.is_empty()
        {
            return PathBuf::from(home).join("Library/Application Support/cmuxd/cmuxd-v2.sock");
        }
        PathBuf::from("/tmp/cmuxd-v2.sock")
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_RUNTIME_DIR")
            && !xdg.is_empty()
        {
            return PathBuf::from(xdg).join("cmuxd/cmuxd-v2.sock");
        }
        if let Ok(home) = std::env::var("HOME")
            && !home.is_empty()
        {
            return PathBuf::from(home).join(".local/state/cmuxd/cmuxd-v2.sock");
        }
        PathBuf::from("/tmp/cmuxd-v2.sock")
    }

    #[cfg(windows)]
    {
        if let Ok(user) = std::env::var("USERNAME") {
            let safe: String = user
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
                .collect();
            if !safe.is_empty() {
                return PathBuf::from(format!(r"\\.\pipe\cmuxd-v2-{safe}"));
            }
        }
        PathBuf::from(r"\\.\pipe\cmuxd-v2")
    }
}

/// Resolve the OS-native default persistent journal/state directory:
/// - Linux / Debian: `$CMUXD_STATE_DIR` -> `$XDG_STATE_HOME/cmuxd` -> `$HOME/.local/state/cmuxd`
/// - macOS:          `$CMUXD_STATE_DIR` -> `$HOME/Library/Application Support/cmuxd`
/// - Windows:        `%CMUXD_STATE_DIR%` -> `%LOCALAPPDATA%\cmuxd` -> `%TEMP%\cmuxd`
pub fn default_state_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("CMUXD_STATE_DIR")
        && !dir.is_empty()
    {
        return PathBuf::from(dir);
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME")
            && !home.is_empty()
        {
            return PathBuf::from(home).join("Library/Application Support/cmuxd");
        }
        std::env::temp_dir().join("cmuxd")
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_STATE_HOME")
            && !xdg.is_empty()
        {
            return PathBuf::from(xdg).join("cmuxd");
        }
        if let Ok(home) = std::env::var("HOME")
            && !home.is_empty()
        {
            return PathBuf::from(home).join(".local/state/cmuxd");
        }
        std::env::temp_dir().join("cmuxd")
    }

    #[cfg(windows)]
    {
        if let Ok(local_app_data) = std::env::var("LOCALAPPDATA")
            && !local_app_data.is_empty()
        {
            return PathBuf::from(local_app_data).join("cmuxd");
        }
        std::env::temp_dir().join("cmuxd")
    }
}
