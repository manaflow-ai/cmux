//! Whether the cmux app's browser host answers. Its own module: the probe opens the browser
//! host's socket, and a file that both names the daemon socket and opens a socket is refused
//! (`daemon_skew_lint_tests.rs`), as `session_tmp.rs` names it.

use std::path::PathBuf;

/// The browser host of the cmux app whose daemon is on `daemon`, when something answers there:
/// a crashed app leaves its socket file behind.
pub(crate) fn listening_app_browser_host(daemon: Option<PathBuf>) -> Option<PathBuf> {
    let host = cmux_tui_platform::browser_host_socket::for_daemon(&daemon?);
    std::os::unix::net::UnixStream::connect(&host).is_ok().then_some(host)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_an_app_host_that_answers_is_pinned() {
        let dir = tempfile::tempdir().unwrap();
        let daemon = dir.path().join("d.sock");
        assert_eq!(listening_app_browser_host(None), None);
        let host = cmux_tui_platform::browser_host_socket::for_daemon(&daemon);
        std::fs::create_dir_all(host.parent().unwrap()).unwrap();
        // A socket file nothing listens on (a crashed app's) is not an app host.
        drop(std::os::unix::net::UnixListener::bind(&host).unwrap());
        assert_eq!(listening_app_browser_host(Some(daemon.clone())), None);
        std::fs::remove_file(&host).unwrap();
        let live = std::os::unix::net::UnixListener::bind(&host).unwrap();
        assert_eq!(listening_app_browser_host(Some(daemon)), Some(host.clone()));
        // A long temp path puts the host under the shared fallback dir: leave nothing there.
        drop(live);
        let _ = std::fs::remove_file(&host);
    }
}
