//! The Unix side of the driver (net.rs): a self-pipe wake-up, `poll(2)`, `getifaddrs`
//! and `setsockopt` for the socket buffers.

use super::UDP_BUFFER_SIZE;
use std::io;
use std::mem::size_of_val;
use std::net::{IpAddr, Ipv4Addr, TcpStream, UdpSocket};
use std::os::fd::{AsRawFd, RawFd};
use std::sync::atomic::{AtomicBool, Ordering};

/// What the driver and its caller wait on.
pub(super) type Raw = RawFd;

/// Stack-backed pollfd capacity (covers UDP socket + command wake + up to 8 stream relays).
const STACK_POLL_CAP: usize = 16;

pub(super) fn raw(socket: &UdpSocket) -> Raw {
    socket.as_raw_fd()
}

/// A stream TURN relay's socket (stream_relay.rs).
pub(super) fn raw_stream(stream: &TcpStream) -> Raw {
    stream.as_raw_fd()
}

/// Whether a nonblocking connect has finished its handshake: the peer has an address.
pub(super) fn stream_connected(stream: &TcpStream) -> io::Result<bool> {
    Ok(stream.peer_addr().is_ok())
}

/// A non-blocking pipe used as a wake-up: a byte means "look at the queue".
/// Coalesces repeated wake-ups via `armed` so burst sends issue one `write(2)`
/// instead of one per datagram.
pub(super) struct Wake {
    read: RawFd,
    write: RawFd,
    armed: AtomicBool,
}

impl Wake {
    pub(super) fn new() -> io::Result<Self> {
        let mut fds = [0; 2];
        #[cfg(target_os = "linux")]
        {
            // SAFETY: pipe2(2) fills the two-element array we own with O_NONBLOCK | O_CLOEXEC.
            if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_NONBLOCK | libc::O_CLOEXEC) } != 0 {
                return Err(io::Error::last_os_error());
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            // SAFETY: pipe(2) fills the two-element array we own.
            if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
                return Err(io::Error::last_os_error());
            }
            for fd in fds {
                // SAFETY: fcntl on descriptors we just created.
                unsafe {
                    libc::fcntl(
                        fd,
                        libc::F_SETFL,
                        libc::fcntl(fd, libc::F_GETFL) | libc::O_NONBLOCK,
                    );
                    libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
                }
            }
        }
        Ok(Self { read: fds[0], write: fds[1], armed: AtomicBool::new(false) })
    }

    /// Readable while a wake-up is pending.
    pub(super) fn raw(&self) -> Raw {
        self.read
    }

    #[inline]
    pub(super) fn wake(&self) {
        if !self.armed.swap(true, Ordering::SeqCst) {
            // SAFETY: one byte from a local to our write end; a full pipe already holds a wake-up.
            unsafe { libc::write(self.write, [1u8].as_ptr().cast(), 1) };
        }
    }

    #[inline]
    pub(super) fn drain(&self) {
        let mut scratch = [0u8; 64];
        loop {
            // SAFETY: reads into a local buffer from our non-blocking read end.
            let n = unsafe { libc::read(self.read, scratch.as_mut_ptr().cast(), scratch.len()) };
            if n < (scratch.len() as isize) {
                break;
            }
        }
        // Re-arm after the pipe is empty (SeqCst ordered before the caller drains the queue):
        // any concurrent producer that saw `armed == true` already pushed to the queue before
        // this store, so the caller's upcoming drain is guaranteed to observe it.
        self.armed.store(false, Ordering::SeqCst);
    }
}

impl Drop for Wake {
    fn drop(&mut self) {
        // SAFETY: closing the two descriptors this value owns, once.
        unsafe {
            libc::close(self.read);
            libc::close(self.write);
        }
    }
}

/// Blocks until one of `fds` is readable or `timeout_ms` passes (-1: no timeout).
pub(super) fn wait_readable(fds: &[Raw], timeout_ms: i32) {
    if fds.len() <= STACK_POLL_CAP {
        let mut pfds = [libc::pollfd { fd: -1, events: 0, revents: 0 }; STACK_POLL_CAP];
        for (slot, &fd) in pfds.iter_mut().zip(fds.iter()) {
            *slot = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        }
        let nfds = libc::nfds_t::try_from(fds.len()).unwrap_or(0);
        // SAFETY: pfds is valid for `nfds` elements.
        unsafe { libc::poll(pfds.as_mut_ptr(), nfds, timeout_ms) };
        return;
    }
    let mut pfds: Vec<libc::pollfd> =
        fds.iter().map(|&fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 }).collect();
    let nfds = libc::nfds_t::try_from(pfds.len()).unwrap_or(0);
    // SAFETY: pfds is a valid array of pollfd for its length.
    unsafe { libc::poll(pfds.as_mut_ptr(), nfds, timeout_ms) };
}

/// Blocks until one of `fds` is readable (or, where its flag is set, writable, or failed)
/// or `timeout_ms` passes (-1: no timeout).
///
/// Returns a bitmask whose bit `i` is set when `fds[i]` reported any event (or `u32::MAX`
/// on EINTR/error or when more than 32 descriptors are polled, so callers conservatively check).
pub(super) fn wait_ready(fds: &[(Raw, bool)], timeout_ms: i32) -> u32 {
    if fds.len() <= STACK_POLL_CAP {
        let mut pfds = [libc::pollfd { fd: -1, events: 0, revents: 0 }; STACK_POLL_CAP];
        for (slot, &(fd, write)) in pfds.iter_mut().zip(fds.iter()) {
            *slot = libc::pollfd {
                fd,
                events: if write { libc::POLLIN | libc::POLLOUT } else { libc::POLLIN },
                revents: 0,
            };
        }
        let nfds = libc::nfds_t::try_from(fds.len()).unwrap_or(0);
        // SAFETY: pfds is valid for `nfds` elements.
        let rc = unsafe { libc::poll(pfds.as_mut_ptr(), nfds, timeout_ms) };
        if rc < 0 {
            return u32::MAX;
        }
        if rc == 0 {
            return 0;
        }
        let mut mask = 0u32;
        for (i, pfd) in pfds.iter().take(fds.len()).enumerate() {
            if pfd.revents != 0 {
                mask |= 1u32 << i;
            }
        }
        return mask;
    }
    let mut pfds: Vec<libc::pollfd> = fds
        .iter()
        .map(|&(fd, write)| libc::pollfd {
            fd,
            events: if write { libc::POLLIN | libc::POLLOUT } else { libc::POLLIN },
            revents: 0,
        })
        .collect();
    let nfds = libc::nfds_t::try_from(pfds.len()).unwrap_or(0);
    // SAFETY: pfds is a valid array of pollfd for its length.
    let rc = unsafe { libc::poll(pfds.as_mut_ptr(), nfds, timeout_ms) };
    if rc < 0 || pfds.len() > 32 {
        return u32::MAX;
    }
    if rc == 0 {
        return 0;
    }
    let mut mask = 0u32;
    for (i, pfd) in pfds.iter().enumerate() {
        if pfd.revents != 0 {
            mask |= 1u32 << i;
        }
    }
    mask
}

/// Every non-loopback address of this machine's up interfaces.
pub(super) fn interface_addresses() -> Vec<IpAddr> {
    let mut out = Vec::new();
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs allocates a list we walk read-only and free once.
    unsafe {
        if libc::getifaddrs(&mut head) != 0 {
            return out;
        }
        let mut cursor = head;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_addr.is_null() || entry.ifa_flags & (libc::IFF_UP as u32) == 0 {
                continue;
            }
            let ip = match i32::from((*entry.ifa_addr).sa_family) {
                libc::AF_INET => {
                    let sin = &*(entry.ifa_addr as *const libc::sockaddr_in);
                    IpAddr::V4(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)))
                }
                _ => continue,
            };
            if !ip.is_loopback() && !ip.is_unspecified() {
                out.push(ip);
            }
        }
        libc::freeifaddrs(head);
    }
    out.sort();
    out.dedup();
    out
}

/// Grow both queues so a keyframe burst is not dropped before the driver can
/// read it. The kernel may cap the request; the default is still useful on
/// platforms that accept the larger value.
pub(super) fn grow_udp_buffers(socket: &UdpSocket) {
    for option in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
        // SAFETY: the descriptor is open for the borrow of `socket`, and the
        // option value points at a live integer of the length passed.
        unsafe {
            libc::setsockopt(
                socket.as_raw_fd(),
                libc::SOL_SOCKET,
                option,
                (&UDP_BUFFER_SIZE as *const i32).cast(),
                libc::socklen_t::try_from(size_of_val(&UDP_BUFFER_SIZE)).unwrap_or(0),
            );
        }
    }
}

/// Apple platforms: the socket's traffic is interactive video
/// (`SO_NET_SERVICE_TYPE` = `NET_SERVICE_TYPE_VI`, the class video calls use),
/// so Wi-Fi sends it in the video access category and the system treats the
/// flow as latency sensitive. Best effort: a refusal changes nothing else.
pub(super) fn mark_interactive_video(socket: &UdpSocket) {
    #[cfg(target_vendor = "apple")]
    {
        // <sys/socket.h>; the libc crate does not export them.
        const SO_NET_SERVICE_TYPE: libc::c_int = 0x1116;
        const NET_SERVICE_TYPE_VI: libc::c_int = 3;
        // SAFETY: the descriptor is open for the borrow of `socket`, and the
        // option value points at a live integer of the length passed.
        unsafe {
            libc::setsockopt(
                socket.as_raw_fd(),
                libc::SOL_SOCKET,
                SO_NET_SERVICE_TYPE,
                (&NET_SERVICE_TYPE_VI as *const libc::c_int).cast(),
                libc::socklen_t::try_from(size_of_val(&NET_SERVICE_TYPE_VI)).unwrap_or(0),
            );
        }
    }
    #[cfg(not(target_vendor = "apple"))]
    let _ = socket;
}
