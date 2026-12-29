//! A turn's screenshots are daemon operations. Re-resolve the owning
//! app's links off the prompt path, including after an app restart.

use super::{MAX_CAPTURE_BYTES, Session, WINDOW_LIMIT, live_socket};
use crate::block_on::BlockOnErased as _;
use std::path::{Path, PathBuf};

#[derive(Clone, Default)]
pub(crate) struct Source {
    #[cfg(unix)]
    preset: Option<String>,
    #[cfg(unix)]
    home: Option<String>,
}

pub(crate) struct Target {
    pub(crate) socket: PathBuf,
    window: Option<(PathBuf, PathBuf)>,
}

impl Source {
    pub(crate) fn of(session: &Session) -> Self {
        #[cfg(unix)]
        {
            let meta = session.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if !meta.remote_origin && meta.preset.is_some() {
                return Self {
                    preset: meta.preset.clone(),
                    home: meta.session_env.get("MUX_HOME").cloned(),
                };
            }
        }
        #[cfg(not(unix))]
        let _ = session;
        Self::default()
    }

    pub(crate) fn target(&self) -> Option<Target> {
        use cmux_tui_platform::browser_host_socket;
        #[cfg(unix)]
        if let Some(name) = self.preset.as_deref() {
            let requested = self
                .home
                .as_ref()
                .map(|home| ("MUX_HOME".to_owned(), home.clone()))
                .into_iter()
                .collect();
            if let Some(env) =
                crate::config::chief_builtins::kept_route(Some(name), false, &requested).ok()?
            {
                let get = |key: &str| env.get(key).map(std::ffi::OsString::from);
                browser_host_socket::chief_daemon(get)?;
                return Some(Target {
                    socket: browser_host_socket::resolve(get).0,
                    window: Some((
                        PathBuf::from(env.get("CMUX_BIN")?),
                        PathBuf::from(env.get("CMUX_SOCKET_PATH")?),
                    )),
                });
            }
        }
        Some(Target { socket: browser_host_socket::resolve_current().0, window: None })
    }
}

/// An app-routed Chief always uses its own window, even while the
/// replacement launcher has live mode enabled in another build.
pub(super) fn window_shot(target: &Target, out: &Path) -> bool {
    let args = &["window", "screenshot", "--out"];
    if let Some((exe, app)) = &target.window {
        if !exe.is_absolute() || !app.is_absolute() {
            return false;
        }
        return bounded_shot(exe.as_ref(), args, out, Some(app));
    }
    let binary = crate::login_env::cmux_cli();
    bounded_shot(binary.as_ref(), args, out, None)
}

/// `xcrun simctl io booted screenshot --type=png OUT`: the booted iOS Simulator's screen. Only on
/// a Mac (or with `ACPMUX_XCRUN` naming a stand-in); false with no simulator booted, which simctl
/// says at once. Bounded by [`WINDOW_LIMIT`].
pub(super) fn simulator_shot(out: &Path) -> bool {
    let binary = std::env::var_os("ACPMUX_XCRUN").filter(|v| !v.is_empty());
    let binary = match binary {
        Some(b) => b,
        None if cfg!(target_os = "macos") => "xcrun".into(),
        None => return false,
    };
    simulator_shot_with(binary.as_ref(), out)
}

pub(super) fn simulator_shot_with(xcrun: &std::ffi::OsStr, out: &Path) -> bool {
    bounded_shot(xcrun, &["simctl", "io", "booted", "screenshot", "--type=png"], out, None)
}

/// Runs `binary ARGS OUT` to write a PNG at `out`, at most [`WINDOW_LIMIT`]; true when it exited 0
/// and wrote a picture of a sane size.
fn bounded_shot(binary: &std::ffi::OsStr, args: &[&str], out: &Path, app: Option<&Path>) -> bool {
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return false };
    let mut command = tokio::process::Command::new(binary);
    if let Some(app) = app {
        for &key in crate::config::chief_builtins::cloud::LAUNCHER_KEYS
            .iter()
            .chain(crate::config::chief_builtins::ROUTE_KEYS)
        {
            command.env_remove(key);
        }
        command.arg("--app-socket").arg(app).env("CMUX_SOCKET_PATH", app);
    } else if let Some(socket) = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .and_then(|home| live_socket(Path::new(&home)))
    {
        command.env("CMUX_SOCKET_PATH", socket);
    }
    command
        .args(args)
        .arg(out)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let ran = runtime.block_on_erased(async {
        tokio::time::timeout(WINDOW_LIMIT, command.status()).await.ok().and_then(Result::ok)
    });
    ran.is_some_and(|status| status.success())
        && std::fs::metadata(out).is_ok_and(|m| m.len() > 0 && m.len() <= MAX_CAPTURE_BYTES)
}
