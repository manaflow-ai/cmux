//! `loopback-splice-v2`: the splice's bytes in frames, so that each end can tell a
//! clean finish from an abort.
//!
//! A raw Unix stream has no reset: a target that reset its connection, a daemon that
//! stopped, and a target that finished all look the same to the session host (the
//! socket ends), so each one reached the client as a clean end, with the bytes after
//! it missing. Framed, a half ends cleanly only with its [`END`] frame; [`RESET`], a
//! malformed frame or a socket that ends without `END` is an abort, which the host
//! turns into a reset of the tunnel stream and the daemon into an aborted target.
//!
//! A frame is a big-endian `u32` header, then its bytes. A header from 1 to
//! [`MAX_FRAME_BYTES`] is that many bytes of data; [`END`] (0) is the sender's clean
//! half-close (a TCP FIN); [`RESET`] (`u32::MAX`) aborts the connection. The session
//! host (`cmux-remote`, `services_loopback.rs`) frames the same way.

use std::io::{ErrorKind, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, Ordering};

use super::MAX_FRAME_BYTES;

pub(super) const COMMAND: &str = "loopback-splice-v2";
const END: u32 = 0;
const RESET: u32 = u32::MAX;

/// How one direction of a splice ended.
pub(super) struct Copied {
    pub(super) bytes: u64,
    /// Not a clean end: a read or a write failed, or (framed) the peer aborted.
    pub(super) failed: bool,
}

/// Writes `first`, then copies `from` to `to` until `from` ends, with no frames.
pub(super) fn copy_raw(first: &[u8], from: &mut dyn Read, to: &mut dyn Write) -> Copied {
    let mut bytes = 0_u64;
    if !first.is_empty() {
        if to.write_all(first).is_err() {
            return Copied { bytes, failed: true };
        }
        bytes += first.len() as u64;
    }
    let mut buffer = vec![0_u8; MAX_FRAME_BYTES];
    loop {
        let read = match from.read(&mut buffer) {
            Ok(0) => return Copied { bytes, failed: false },
            Ok(read) => read,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return Copied { bytes, failed: true },
        };
        let Some(chunk) = buffer.get(..read) else { return Copied { bytes, failed: true } };
        if to.write_all(chunk).and_then(|()| to.flush()).is_err() {
            return Copied { bytes, failed: true };
        }
        bytes += read as u64;
    }
}

/// Ends the target with a TCP reset, not a FIN, and wakes a read of it: the connection
/// aborted, and a FIN would tell the target that the client finished. The reset goes out
/// when the last handle closes, so no handle may shut its write side after this (that
/// sends a FIN first). Sets `aborted` before the wake, so the reader that wakes sends
/// [`RESET`], not [`END`]. Without the option the target gets a FIN, as before.
pub(super) fn abort_target(tcp: &TcpStream, aborted: &AtomicBool) {
    aborted.store(true, Ordering::Release);
    let linger = libc::linger { l_onoff: 1, l_linger: 0 };
    let size = libc::socklen_t::try_from(size_of::<libc::linger>()).unwrap_or(0);
    // SAFETY: `tcp` holds the descriptor open for the call, and the option value points to
    // a live `linger` of exactly `size` bytes, which the kernel only reads.
    let set = unsafe {
        libc::setsockopt(
            tcp.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_LINGER,
            std::ptr::from_ref(&linger).cast(),
            size,
        )
    };
    let _ = tcp.shutdown(if set == 0 { Shutdown::Read } else { Shutdown::Both });
}

/// The target's bytes to the session host, framed: each read as one data frame, then
/// [`END`] at the target's clean end, or [`RESET`] (best effort) when its read failed
/// or the read ended because the upload aborted the connection ([`abort_target`]).
pub(super) fn send_framed(
    target: &mut dyn Read,
    host: &mut dyn Write,
    aborted: &AtomicBool,
) -> Copied {
    let mut bytes = 0_u64;
    let mut buffer = vec![0_u8; 4 + MAX_FRAME_BYTES];
    loop {
        let Some(body) = buffer.get_mut(4..) else { return Copied { bytes, failed: true } };
        let read = match target.read(body) {
            Ok(read) => read,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(_) => {
                let _ = host.write_all(&RESET.to_be_bytes()).and_then(|()| host.flush());
                return Copied { bytes, failed: true };
            }
        };
        if read == 0 && aborted.load(Ordering::Acquire) {
            let _ = host.write_all(&RESET.to_be_bytes()).and_then(|()| host.flush());
            return Copied { bytes, failed: true };
        }
        let Ok(header) = u32::try_from(read) else { return Copied { bytes, failed: true } };
        if let Some(head) = buffer.get_mut(..4) {
            head.copy_from_slice(&header.to_be_bytes());
        }
        let Some(frame) = buffer.get(..4 + read) else { return Copied { bytes, failed: true } };
        if host.write_all(frame).and_then(|()| host.flush()).is_err() {
            return Copied { bytes, failed: true };
        }
        if read == 0 {
            return Copied { bytes, failed: false };
        }
        bytes += read as u64;
    }
}

/// The session host's frames to the target, from `first` (bytes the line reader
/// already took) and then `host`, until [`END`]. [`RESET`], a malformed frame or an
/// end of `host` without `END` is an abort (`failed`).
pub(super) fn receive_framed(first: &[u8], host: &mut dyn Read, target: &mut dyn Write) -> Copied {
    let mut from = first.chain(host);
    let mut bytes = 0_u64;
    let mut buffer = vec![0_u8; MAX_FRAME_BYTES];
    loop {
        let mut header = [0_u8; 4];
        if from.read_exact(&mut header).is_err() {
            return Copied { bytes, failed: true };
        }
        let length = match u32::from_be_bytes(header) {
            END => return Copied { bytes, failed: false },
            RESET => return Copied { bytes, failed: true },
            length => usize::try_from(length).unwrap_or(usize::MAX),
        };
        let Some(body) = buffer.get_mut(..length) else { return Copied { bytes, failed: true } };
        if from.read_exact(body).is_err() || target.write_all(body).is_err() {
            return Copied { bytes, failed: true };
        }
        bytes += length as u64;
    }
}
