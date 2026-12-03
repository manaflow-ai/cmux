//! The control socket's peer: the last process to use the app's end, checked at start and before
//! every line (src/browser_capture.rs, SECURITY).

use std::os::fd::RawFd;

/// `SOL_LOCAL` and `LOCAL_PEERTOKEN` from `<sys/un.h>`.
const SOL_LOCAL: libc::c_int = 0;
const LOCAL_PEERTOKEN: libc::c_int = 0x006;

/// The accepted process: its pid and pid version (audit token words 5 and 7).
pub(super) struct Peer {
    pid: u32,
    version: u32,
}

fn audit_token(fd: RawFd) -> Result<[u32; 8], String> {
    let mut token = [0u32; 8];
    let mut length = size_of_val(&token) as libc::socklen_t;
    // SAFETY: the out-buffer is valid for `length` bytes.
    let result = unsafe {
        libc::getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token.as_mut_ptr().cast(), &raw mut length)
    };
    if result != 0 || length as usize != size_of_val(&token) {
        return Err(format!(
            "the control channel is not the app's socket (LOCAL_PEERTOKEN: {})",
            std::io::Error::last_os_error()
        ));
    }
    Ok(token)
}

fn identity(token: &[u32; 8]) -> (u32, u32) {
    let [_, _, _, _, _, pid, _, version] = *token;
    (pid, version)
}

/// The peer is the parent and, for a team-signed helper, a cmux app of this helper's team.
pub(super) fn verify(fd: RawFd) -> Result<Peer, String> {
    let token = audit_token(fd)?;
    let (pid, version) = identity(&token);
    // SAFETY: no preconditions.
    let parent = unsafe { libc::getppid() };
    if parent <= 1 || u32::try_from(parent).ok() != Some(pid) {
        return Err(format!(
            "the channel's peer (pid {pid}) is not the process that started this one"
        ));
    }
    crate::webrtc_child::check_audit_token_peer(&token)?;
    Ok(Peer { pid, version })
}

impl Peer {
    /// The app's end of the pair was last used by the accepted process: `LOCAL_PEERTOKEN` names
    /// the last process to send or receive on it, not the writer of the line just read, so this
    /// refuses a line another process wrote only while the app has not used its end since (a
    /// second line behind close-on-exec; src/browser_capture.rs, SECURITY).
    pub(super) fn same(&self, fd: RawFd) -> Result<(), String> {
        let (pid, version) = identity(&audit_token(fd)?);
        if (pid, version) == (self.pid, self.version) {
            Ok(())
        } else {
            Err(format!(
                "pid {pid}, not the app (pid {}), used the app's end of the channel last",
                self.pid
            ))
        }
    }
}
