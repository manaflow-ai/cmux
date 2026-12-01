//! The uid of a connected Unix socket's peer, read alone.
//!
//! tokio's `UnixStream::peer_cred` on macOS reads the pid first (`LOCAL_PEEREPID`) and fails as a
//! whole when that read fails, before it reads the uid, so a check that only needs the uid refused
//! a peer that is this user. [`peer_uid`] reads the uid and nothing else.

use std::io;
use std::os::fd::AsFd;

/// The effective uid of the process at the other end of the connected Unix socket `socket`.
#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn peer_uid(socket: &impl AsFd) -> io::Result<u32> {
    use std::os::fd::AsRawFd;
    let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = libc::socklen_t::try_from(size_of::<libc::ucred>())
        .map_err(|_| io::Error::other("ucred size does not fit socklen_t"))?;
    // SAFETY: the fd is open for the borrow; cred and len describe a valid ucred buffer.
    let rc = unsafe {
        libc::getsockopt(
            socket.as_fd().as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&raw mut cred).cast(),
            &raw mut len,
        )
    };
    if rc == 0 { Ok(cred.uid) } else { Err(io::Error::last_os_error()) }
}

/// The effective uid of the process at the other end of the connected Unix socket `socket`.
#[cfg(not(any(target_os = "linux", target_os = "android")))]
pub fn peer_uid(socket: &impl AsFd) -> io::Result<u32> {
    use std::os::fd::AsRawFd;
    let mut uid: libc::uid_t = 0;
    let mut gid: libc::gid_t = 0;
    // SAFETY: the fd is open for the borrow; uid and gid are valid out pointers.
    let rc = unsafe { libc::getpeereid(socket.as_fd().as_raw_fd(), &raw mut uid, &raw mut gid) };
    if rc == 0 { Ok(uid) } else { Err(io::Error::last_os_error()) }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_socket_pair_peer_is_this_user() {
        let (a, _b) = std::os::unix::net::UnixStream::pair().unwrap();
        // SAFETY: geteuid has no preconditions.
        let own = unsafe { libc::geteuid() };
        assert_eq!(super::peer_uid(&a).unwrap(), own);
    }

    #[test]
    fn a_file_that_is_not_a_socket_has_no_peer() {
        let file = std::fs::File::open("/dev/null").unwrap();
        assert!(super::peer_uid(&file).is_err());
    }
}
