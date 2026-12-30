use std::collections::{HashMap, VecDeque};
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::sync::Arc;

use super::URGENT_FRAME_BYTES;
use crate::wire::{self, Kind};

/// Queued frame with fds shared with its terminal, open until it starts.
pub(super) struct OutFrame {
    chan: u32,
    pub(super) bytes: Vec<u8>,
    fds: Vec<Arc<OwnedFd>>,
    /// Bytes of it the socket already took.
    pub(super) written: usize,
}

/// The authenticated daemon link.
pub(super) struct Link {
    /// This link among every link the holder had (counting from 1).
    pub(super) id: u64,
    pub(super) stream: UnixStream,
    pub(super) reader: wire::Reader,
    /// The daemon acknowledges what it parsed (wire version 2).
    pub(super) credit: bool,
    /// Ring segments ([`wire::FLAG_RING`]).
    pub(super) rings: bool,
    /// The wire version the link settled on.
    pub(super) version: u16,
    /// The frame the socket took part of: it finishes first.
    pub(super) current: Option<OutFrame>,
    /// Small frames, written before `bulk`.
    pub(super) urgent: VecDeque<OutFrame>,
    pub(super) bulk: VecDeque<OutFrame>,
    /// Per-channel bulk count; small frames queue behind their own.
    pub(super) bulk_per_chan: HashMap<u32, usize>,
    /// Bytes queued and not yet written.
    pub(super) out_bytes: usize,
}

impl Link {
    pub(super) fn push(&mut self, chan: u32, bytes: Vec<u8>, fds: Vec<Arc<OwnedFd>>) {
        self.out_bytes = self.out_bytes.saturating_add(bytes.len());
        let urgent = bytes.len() <= URGENT_FRAME_BYTES && !self.bulk_per_chan.contains_key(&chan);
        let frame = OutFrame { chan, bytes, fds, written: 0 };
        if urgent {
            self.urgent.push_back(frame);
        } else {
            let entry = self.bulk_per_chan.entry(chan).or_default();
            *entry = entry.saturating_add(1);
            self.bulk.push_back(frame);
        }
    }

    fn next(&mut self) -> Option<OutFrame> {
        if let Some(frame) = self.urgent.pop_front() {
            return Some(frame);
        }
        let frame = self.bulk.pop_front()?;
        if let Some(count) = self.bulk_per_chan.get_mut(&frame.chan) {
            *count = count.saturating_sub(1);
            if *count == 0 {
                self.bulk_per_chan.remove(&frame.chan);
            }
        }
        Some(frame)
    }

    pub(super) fn has_output(&self) -> bool {
        self.current.is_some() || !self.urgent.is_empty() || !self.bulk.is_empty()
    }

    /// Send a descriptor-free frame directly via scatter-gather `sendmsg` when
    /// the link queue is empty, avoiding both `Vec` allocation and payload copy
    /// from the terminal ring. Falls back to queuing on `WouldBlock` or partial
    /// writes. Returns `false` if the link socket failed.
    pub(super) fn send_or_queue_parts(&mut self, chan: u32, kind: Kind, parts: &[&[u8]]) -> bool {
        if !self.has_output() && parts.len() <= 3 {
            let payload_len: usize = parts.iter().map(|p| p.len()).sum();
            let header = wire::encode_header(kind, 0, chan, payload_len, 0);
            let total = wire::HEADER.saturating_add(payload_len);
            let mut iovs = [MaybeUninit::<libc::iovec>::uninit(); 4];
            let mut count = 0usize;
            if let Some(slot) = iovs.get_mut(0) {
                slot.write(libc::iovec {
                    iov_base: header.as_ptr() as *mut libc::c_void,
                    iov_len: wire::HEADER,
                });
                count = 1;
            }
            for part in parts {
                if !part.is_empty()
                    && let Some(slot) = iovs.get_mut(count)
                {
                    slot.write(libc::iovec {
                        iov_base: part.as_ptr() as *mut libc::c_void,
                        iov_len: part.len(),
                    });
                    count = count.saturating_add(1);
                }
            }
            // SAFETY: the first `count` elements of `iovs` were initialized above.
            let slice =
                unsafe { std::slice::from_raw_parts(iovs.as_ptr().cast::<libc::iovec>(), count) };
            match wire::send_iovecs_with_fds(self.stream.as_raw_fd(), slice, &[]) {
                Ok(n) if n == total => return true,
                Ok(n) => {
                    let bytes = wire::encode_parts(kind, 0, chan, parts);
                    self.out_bytes = self.out_bytes.saturating_add(total.saturating_sub(n));
                    self.current = Some(OutFrame { chan, bytes, fds: Vec::new(), written: n });
                    return true;
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
                Err(_) => return false,
            }
        }
        self.push(chan, wire::encode_parts(kind, 0, chan, parts), Vec::new());
        true
    }

    /// Write until would-block: partial frame, small, bulk. Coalesces
    /// consecutive descriptor-free frames into one vectored `sendmsg`.
    pub(super) fn flush(&mut self) -> bool {
        let fd = self.stream.as_raw_fd();
        loop {
            if self.current.is_none() {
                self.current = self.next();
            }
            let Some(cur) = self.current.as_mut() else { return true };
            if cur.written == 0 && !cur.fds.is_empty() {
                let mut raw_fds = [0 as RawFd; wire::MAX_FRAME_FDS];
                let mut fd_count = 0usize;
                for f in &cur.fds {
                    if let Some(slot) = raw_fds.get_mut(fd_count) {
                        *slot = f.as_raw_fd();
                        fd_count = fd_count.saturating_add(1);
                    }
                }
                match wire::send_with_fds(
                    fd,
                    &cur.bytes,
                    raw_fds.get(..fd_count).unwrap_or_default(),
                ) {
                    Ok(n) => {
                        if n > 0 {
                            cur.fds.clear();
                        }
                        cur.written = cur.written.saturating_add(n);
                        self.out_bytes = self.out_bytes.saturating_sub(n);
                        if cur.written < cur.bytes.len() {
                            return true;
                        }
                        self.current = None;
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => return true,
                    Err(_) => return false,
                }
                continue;
            }
            // Fast path: single frame queued -> direct `send()` without iovec array setup.
            let next_has_fds =
                self.urgent.front().or_else(|| self.bulk.front()).is_none_or(|f| !f.fds.is_empty());
            if next_has_fds {
                let rest = cur.bytes.get(cur.written..).unwrap_or_default();
                match wire::send_with_fds(fd, rest, &[]) {
                    Ok(n) => {
                        cur.written = cur.written.saturating_add(n);
                        self.out_bytes = self.out_bytes.saturating_sub(n);
                        if cur.written < cur.bytes.len() {
                            return true;
                        }
                        self.current = None;
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => return true,
                    Err(_) => return false,
                }
                continue;
            }
            const MAX_BATCH: usize = 32;
            let mut iovs = [MaybeUninit::<libc::iovec>::uninit(); MAX_BATCH];
            let mut iov_count = 0usize;
            let mut planned = 0usize;
            let rest = cur.bytes.get(cur.written..).unwrap_or_default();
            if let Some(slot) = iovs.get_mut(0) {
                slot.write(libc::iovec {
                    iov_base: rest.as_ptr() as *mut libc::c_void,
                    iov_len: rest.len(),
                });
                iov_count = 1;
                planned = rest.len();
            }
            for frame in self.urgent.iter().chain(self.bulk.iter()) {
                if !frame.fds.is_empty() || iov_count >= MAX_BATCH {
                    break;
                }
                if let Some(slot) = iovs.get_mut(iov_count) {
                    slot.write(libc::iovec {
                        iov_base: frame.bytes.as_ptr() as *mut libc::c_void,
                        iov_len: frame.bytes.len(),
                    });
                    iov_count = iov_count.saturating_add(1);
                    planned = planned.saturating_add(frame.bytes.len());
                }
            }
            // SAFETY: the first `iov_count` elements of `iovs` were initialized above.
            let slice = unsafe {
                std::slice::from_raw_parts(iovs.as_ptr().cast::<libc::iovec>(), iov_count)
            };
            match wire::send_iovecs_with_fds(fd, slice, &[]) {
                Ok(mut rem) => {
                    self.out_bytes = self.out_bytes.saturating_sub(rem);
                    let partial = rem < planned;
                    while rem > 0 {
                        if self.current.is_none() {
                            self.current = self.next();
                        }
                        let Some(frame) = self.current.as_mut() else { break };
                        let avail = frame.bytes.len().saturating_sub(frame.written);
                        if rem >= avail {
                            rem = rem.saturating_sub(avail);
                            self.current = None;
                        } else {
                            frame.written = frame.written.saturating_add(rem);
                            rem = 0;
                        }
                    }
                    if partial {
                        return true;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return true,
                Err(_) => return false,
            }
        }
    }
}

/// A link ended while its daemon can hear why: superseded (ERROR SUPERSEDED, so two daemons
/// don't trade the holder), or unreadable (ERROR on [`wire::STREAM_FAULT`]: no descriptors or
/// bad frames). Queued frames drop; the partial frame finishes, then ERROR. Polled for
/// POLLOUT until written (a DATA chunk plus header at most) or the daemon is gone.
pub(super) struct Retiring {
    pub(super) stream: UnixStream,
    bytes: Vec<u8>,
    written: usize,
}

impl Retiring {
    /// Rest of the partial frame, then ERROR on channel 0.
    pub(super) fn new(link: Link, request_kind: u16, code: u16, message: &str) -> Self {
        let mut bytes = link
            .current
            .filter(|frame| frame.written > 0)
            .map(|frame| frame.bytes.get(frame.written..).unwrap_or_default().to_vec())
            .unwrap_or_default();
        let rk = request_kind.to_le_bytes();
        let cd = code.to_le_bytes();
        bytes.extend_from_slice(&wire::encode_parts(
            Kind::Error,
            0,
            0,
            &[&rk, &cd, message.as_bytes()],
        ));
        Self { stream: link.stream, bytes, written: 0 }
    }

    /// Writes what fits; true when all written or daemon gone.
    pub(super) fn write(&mut self) -> bool {
        while self.written < self.bytes.len() {
            let rest = self.bytes.get(self.written..).unwrap_or_default();
            match wire::send_with_fds(self.stream.as_raw_fd(), rest, &[]) {
                Ok(0) => return false,
                Ok(n) => self.written = self.written.saturating_add(n),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return false,
                Err(_) => return true,
            }
        }
        true
    }
}

/// [`wire::FLAG_RING`] when `fds` carries a ring segment after the master.
pub(super) fn ring_flag(fds: &[Arc<OwnedFd>]) -> u16 {
    if fds.len() > 1 { wire::FLAG_RING } else { 0 }
}

pub(super) fn pollfd(fd: RawFd, events: libc::c_short) -> libc::pollfd {
    libc::pollfd { fd, events, revents: 0 }
}

/// Non-blocking check: bytes or closed slaves.
pub(super) fn readable_now(master: RawFd) -> bool {
    let mut fds = [pollfd(master, libc::POLLIN)];
    loop {
        // SAFETY: polls one live pollfd with a zero timeout.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), 1, 0) };
        if ready >= 0 {
            return ready > 0
                && fds[0].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0;
        }
        if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
            // Let the read say what is wrong.
            return true;
        }
    }
}

pub(super) fn constant_time_eq(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// The peer runs as this process's user (the threat model: other users only).
pub(super) fn same_user(stream: &UnixStream) -> bool {
    peer_uid(stream.as_raw_fd()).is_some_and(|uid| {
        // SAFETY: getuid has no failure mode.
        uid == unsafe { libc::getuid() }
    })
}

#[cfg(any(target_os = "macos", target_os = "freebsd"))]
pub(super) fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: out-pointers to live locals.
    (unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } == 0).then_some(uid)
}

#[cfg(target_os = "linux")]
pub(super) fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    // SAFETY: zeroed ucred is a valid out-buffer.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = libc::socklen_t::try_from(size_of::<libc::ucred>()).unwrap_or(0);
    // SAFETY: SO_PEERCRED fills one ucred.
    let ok = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast(),
            &mut len,
        )
    } == 0;
    ok.then_some(cred.uid)
}
