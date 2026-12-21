//! Whether the cmux app's browser host answers. Its own module: the probe opens the browser
//! host's socket, and a file that both names the daemon socket and opens a socket is refused
//! (`daemon_skew_lint_tests.rs`), as `session_tmp.rs` names it.

use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// The browser host of the cmux app whose daemon is on `daemon`, when something answers there:
/// a crashed app leaves its socket file behind.
pub(crate) fn listening_app_browser_host(daemon: Option<PathBuf>) -> Option<PathBuf> {
    let host = cmux_tui_platform::browser_host_socket::for_daemon(&daemon?);
    answers(&host).then_some(host)
}

/// Whether a listener is on the Unix socket at `path`, never waiting: the connect is non-blocking,
/// since a blocking one waits on Linux while the listener's backlog is full. A full backlog
/// (`EAGAIN`) still has a listener, so it answers.
fn answers(path: &Path) -> bool {
    let bytes = path.as_os_str().as_bytes();
    // SAFETY: sockaddr_un is plain data; all zeroes is a valid empty address.
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    if bytes.len() >= addr.sun_path.len() {
        return false;
    }
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    for (to, from) in addr.sun_path.iter_mut().zip(bytes) {
        *to = *from as libc::c_char;
    }
    // SAFETY: socket returns a new descriptor or -1; OwnedFd closes it on every path below.
    let raw = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
    if raw < 0 {
        return false;
    }
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    // SAFETY: fcntl and connect on a descriptor this function owns, with an address it built.
    unsafe {
        let flags = libc::fcntl(fd.as_raw_fd(), libc::F_GETFL);
        if flags < 0 || libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return false;
        }
        let len = std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
        if libc::connect(fd.as_raw_fd(), (&addr as *const libc::sockaddr_un).cast(), len) == 0 {
            return true;
        }
    }
    matches!(std::io::Error::last_os_error().raw_os_error(), Some(libc::EAGAIN | libc::EINPROGRESS))
}

#[cfg(all(test, acpmux_tests_rest))]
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
