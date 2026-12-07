use std::path::{Path, PathBuf};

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

/// Deterministic per-session local socket path honoring `TMPDIR` and `CMUX_TUI_RUNTIME_SCOPE`.
pub fn session_socket_path(session: &str) -> PathBuf {
    if let Ok(explicit) = std::env::var("CMUXD_SOCKET_PATH")
        && !explicit.is_empty()
    {
        return PathBuf::from(explicit);
    }
    #[cfg(windows)]
    {
        let clean = sanitize_component(session);
        PathBuf::from(format!(r"\\.\pipe\cmuxd-v2-{clean}"))
    }
    #[cfg(unix)]
    {
        let base = std::env::var("TMPDIR")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "/tmp".to_string());
        let scope = std::env::var("CMUX_TUI_RUNTIME_SCOPE")
            .ok()
            .filter(|s| !s.is_empty())
            .map(|s| format!("{}-", sanitize_component(&s)))
            .unwrap_or_default();
        let clean = sanitize_component(session);
        let dir = PathBuf::from(&base).join("cmuxd-v2");
        let candidate = dir.join(format!("{scope}{clean}.sock"));
        // macOS `sockaddr_un.sun_path` is strictly 104 bytes (including NUL).
        let path = if candidate.as_os_str().len() <= 92 {
            candidate
        } else {
            let digest = short_hash(&format!("{scope}{clean}"));
            let compact = dir.join(format!("c2-{digest}.sock"));
            if compact.as_os_str().len() <= 92 {
                compact
            } else {
                PathBuf::from("/tmp/cmuxd-v2").join(format!("c2-{digest}.sock"))
            }
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        path
    }
}

/// Resolve durable state dir from explicit flag, `CMUX_TUI_STATE_DIR`, or `CMUXD_STATE_DIR`.
pub fn resolve_state_dir(explicit: Option<PathBuf>) -> Option<PathBuf> {
    explicit
        .or_else(|| {
            std::env::var("CMUX_TUI_STATE_DIR")
                .ok()
                .filter(|s| !s.is_empty())
                .map(|p| PathBuf::from(p).join("cmuxd-v2"))
        })
        .or_else(|| {
            std::env::var("CMUXD_STATE_DIR")
                .ok()
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        })
}

/// Sanitize a session or scope string into a filesystem-safe component.
pub fn sanitize_component(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '-'
            }
        })
        .collect();
    if cleaned.is_empty() {
        "default".to_string()
    } else {
        cleaned
    }
}

/// Create a per-attempt startup stderr log file beside `socket` on Unix.
pub fn create_startup_log_file(socket: &Path, attempt: u32) -> Option<(std::fs::File, PathBuf)> {
    #[cfg(unix)]
    {
        let parent = socket.parent()?;
        let _ = std::fs::create_dir_all(parent);
        let name = socket
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("cmuxd");
        let path = parent.join(format!(
            ".{name}.start.{}.{attempt}.log",
            std::process::id()
        ));
        let file = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&path)
            .ok()?;
        Some((file, path))
    }
    #[cfg(not(unix))]
    {
        let _ = (socket, attempt);
        None
    }
}

/// RAII guard holding an exclusive `flock` serializing concurrent `server ensure` invocations.
pub struct EnsureLockGuard {
    #[cfg(unix)]
    _file: std::fs::File,
}

/// Acquire a per-socket advisory file lock on Unix to prevent racing daemon spawns.
pub async fn acquire_ensure_lock(socket: &Path) -> Option<EnsureLockGuard> {
    #[cfg(unix)]
    {
        let lock_path = {
            let parent = socket.parent()?;
            let _ = std::fs::create_dir_all(parent);
            let name = socket
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("cmuxd");
            parent.join(format!(".{name}.ensure.lock"))
        };
        tokio::task::spawn_blocking(move || {
            use std::os::fd::AsRawFd;
            let file = std::fs::OpenOptions::new()
                .create(true)
                .read(true)
                .write(true)
                .truncate(false)
                .open(&lock_path)
                .ok()?;
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
            if rc != 0 {
                return None;
            }
            Some(EnsureLockGuard { _file: file })
        })
        .await
        .ok()
        .flatten()
    }
    #[cfg(not(unix))]
    {
        let _ = socket;
        None
    }
}

#[cfg(unix)]
fn short_hash(input: &str) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in input.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{h:016x}")
}
