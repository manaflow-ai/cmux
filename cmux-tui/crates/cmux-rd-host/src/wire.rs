//! Carriers for `cmux.rd/1` until the overlay datagram service (port 4103, lane 12) lands:
//! UDP datagrams, or one TCP stream that carries control messages and datagrams as frames
//! `u8 type (1 control JSON, 2 datagram)`, `u32 len`, payload.

use std::io::{self, IoSlice, Read, Write};
use std::net::{SocketAddr, TcpStream, UdpSocket};
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

pub const FRAME_CONTROL: u8 = 1;
pub const FRAME_DATAGRAM: u8 = 2;
const MAX_FRAME: usize = 1 << 20;
const FILL_CHUNK: usize = 16_384;
const COMPACT_THRESHOLD: usize = 32_768;
const STACK_FRAME_CAP: usize = 2048;
const STACK_CONTROL_CAP: usize = 512;

pub use cmux_rd_proto::control::Control;

/// Accumulates bytes from a non-blocking stream and yields complete frames.
#[derive(Default)]
pub struct FrameReader {
    buf: Vec<u8>,
    head: usize,
}

impl FrameReader {
    #[inline]
    fn available(&self) -> &[u8] {
        self.buf.get(self.head..).unwrap_or(&[])
    }

    fn compact_if_needed(&mut self) {
        if self.head == 0 {
            return;
        }
        if self.head >= self.buf.len() {
            self.buf.clear();
            self.head = 0;
        } else if self.head >= COMPACT_THRESHOLD || self.head.saturating_mul(2) >= self.buf.len() {
            let remaining = self.buf.len().saturating_sub(self.head);
            self.buf.copy_within(self.head.., 0);
            self.buf.truncate(remaining);
            self.head = 0;
        }
    }

    /// Reads what is available; returns Err on EOF or a hard error.
    pub fn fill<S: Read>(&mut self, s: &mut S) -> io::Result<()> {
        self.compact_if_needed();
        let mut chunk = [0u8; FILL_CHUNK];
        // Bounded: process what is buffered before reading more from a fast sender.
        while self.available().len() <= MAX_FRAME + 5 {
            match s.read(&mut chunk) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "peer closed")),
                Ok(n) => {
                    if let Some(slice) = chunk.get(..n) {
                        self.buf.extend_from_slice(slice);
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// True when the buffered start of the stream is not this protocol: the first byte of
    /// every valid stream is a control frame (type 1). An HTTP request (for example a
    /// cross-protocol POST from a browser page) starts with an ASCII method instead.
    pub fn foreign_prefix(&self) -> bool {
        self.available().first().is_some_and(|&b| b != FRAME_CONTROL)
    }

    /// Borrows the next complete frame without copying or shifting unread bytes.
    pub fn next_ref(&mut self) -> io::Result<Option<(u8, &[u8])>> {
        if self.head >= self.buf.len() {
            self.buf.clear();
            self.head = 0;
            return Ok(None);
        }
        let avail = self.available();
        if avail.len() < 5 {
            self.compact_if_needed();
            return Ok(None);
        }
        let (Some(&ty), Some(len_slice)) = (avail.first(), avail.get(1..5)) else {
            return Ok(None);
        };
        let len_bytes: [u8; 4] = len_slice
            .try_into()
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "short frame header"))?;
        let len = u32::from_le_bytes(len_bytes) as usize;
        if len > MAX_FRAME {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "frame too large"));
        }
        let total = 5_usize.saturating_add(len);
        if avail.len() < total {
            self.compact_if_needed();
            return Ok(None);
        }
        let payload_start = self.head.saturating_add(5);
        let payload_end = self.head.saturating_add(total);
        self.head = payload_end;
        let payload = self.buf.get(payload_start..payload_end).unwrap_or(&[]);
        Ok(Some((ty, payload)))
    }

    pub fn next(&mut self) -> io::Result<Option<(u8, Vec<u8>)>> {
        let frame = self.next_ref()?.map(|(ty, payload)| (ty, payload.to_vec()));
        if self.head >= self.buf.len() {
            self.buf.clear();
            self.head = 0;
        }
        Ok(frame)
    }
}

/// Stack-backed buffer that spills to a `Vec<u8>` only when a control message exceeds
/// `STACK_CONTROL_CAP`, eliminating heap allocations for typical control messages.
struct ControlBuf {
    stack: [u8; STACK_CONTROL_CAP],
    stack_len: usize,
    heap: Vec<u8>,
}

impl ControlBuf {
    fn with_header(ty: u8) -> Self {
        let mut stack = [0u8; STACK_CONTROL_CAP];
        stack[0] = ty;
        Self { stack, stack_len: 5, heap: Vec::new() }
    }

    fn finish_frame(&mut self) -> &[u8] {
        if !self.heap.is_empty() {
            let payload_len = self.heap.len().saturating_sub(5);
            let len_bytes = (payload_len as u32).to_le_bytes();
            if let Some(dst) = self.heap.get_mut(1..5) {
                dst.copy_from_slice(&len_bytes);
            }
            &self.heap
        } else {
            let payload_len = self.stack_len.saturating_sub(5);
            let len_bytes = (payload_len as u32).to_le_bytes();
            if let Some(dst) = self.stack.get_mut(1..5) {
                dst.copy_from_slice(&len_bytes);
            }
            self.stack.get(..self.stack_len).unwrap_or(&[])
        }
    }
}

impl Write for ControlBuf {
    fn write(&mut self, src: &[u8]) -> io::Result<usize> {
        if !self.heap.is_empty() {
            self.heap.extend_from_slice(src);
            return Ok(src.len());
        }
        let next_len = self.stack_len.saturating_add(src.len());
        if next_len <= STACK_CONTROL_CAP {
            if let Some(dst) = self.stack.get_mut(self.stack_len..next_len) {
                dst.copy_from_slice(src);
                self.stack_len = next_len;
                return Ok(src.len());
            }
        }
        self.heap.reserve(next_len);
        if let Some(prefix) = self.stack.get(..self.stack_len) {
            self.heap.extend_from_slice(prefix);
        }
        self.heap.extend_from_slice(src);
        Ok(src.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub fn write_frame<S: Write + AsRawFd>(s: &mut S, ty: u8, payload: &[u8]) -> io::Result<()> {
    let len_bytes = (payload.len() as u32).to_le_bytes();
    let header = [ty, len_bytes[0], len_bytes[1], len_bytes[2], len_bytes[3]];
    let total = 5_usize.saturating_add(payload.len());
    if total <= STACK_FRAME_CAP {
        let mut stack = [0u8; STACK_FRAME_CAP];
        let (hdr_dst, rest) = stack.split_at_mut(5);
        hdr_dst.copy_from_slice(&header);
        if let Some(payload_dst) = rest.get_mut(..payload.len()) {
            payload_dst.copy_from_slice(payload);
            return write_all_nb(s, stack.get(..total).unwrap_or(&[]));
        }
    }
    write_pair_nb(s, &header, payload)
}

pub fn write_control<S: Write + AsRawFd>(s: &mut S, c: &Control) -> io::Result<()> {
    let mut buf = ControlBuf::with_header(FRAME_CONTROL);
    serde_json::to_writer(&mut buf, c).map_err(io::Error::other)?;
    write_all_nb(s, buf.finish_frame())
}

fn wait_writable(fd: std::os::fd::RawFd, deadline: &mut Option<Instant>) -> io::Result<()> {
    let now = Instant::now();
    let end = *deadline.get_or_insert_with(|| now + Duration::from_secs(1));
    let left = end.saturating_duration_since(now);
    if left.is_zero() {
        return Err(io::Error::new(io::ErrorKind::TimedOut, "send stalled for 1 s"));
    }
    let mut pfd = libc::pollfd { fd, events: libc::POLLOUT, revents: 0 };
    // SAFETY: one valid pollfd; bounded wait.
    let rc = unsafe { libc::poll(&mut pfd, 1, left.as_millis().clamp(1, 1000) as i32) };
    if rc == 0 {
        return Err(io::Error::new(io::ErrorKind::TimedOut, "send stalled for 1 s"));
    }
    Ok(())
}

/// Writes all bytes to a non-blocking stream, waiting for writability when the kernel
/// buffer is full (flow control keeps this rare: at most one frame is in flight).
fn write_all_nb<S: Write + AsRawFd>(s: &mut S, bytes: &[u8]) -> io::Result<()> {
    let mut deadline: Option<Instant> = None;
    write_all_nb_with_deadline(s, bytes, &mut deadline)
}

fn write_all_nb_with_deadline<S: Write + AsRawFd>(
    s: &mut S,
    mut bytes: &[u8],
    deadline: &mut Option<Instant>,
) -> io::Result<()> {
    while !bytes.is_empty() {
        match s.write(bytes) {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "closed")),
            Ok(n) => {
                bytes = bytes.get(n..).unwrap_or(&[]);
                if !bytes.is_empty() {
                    let now = Instant::now();
                    let end = *deadline.get_or_insert_with(|| now + Duration::from_secs(1));
                    if end.saturating_duration_since(now).is_zero() {
                        return Err(io::Error::new(
                            io::ErrorKind::TimedOut,
                            "send stalled for 1 s",
                        ));
                    }
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                wait_writable(s.as_raw_fd(), deadline)?;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

/// Writes a header slice followed by a payload slice via `write_vectored` with zero heap
/// allocations, falling back cleanly across partial writes under one shared deadline.
fn write_pair_nb<S: Write + AsRawFd>(
    s: &mut S,
    mut first: &[u8],
    mut second: &[u8],
) -> io::Result<()> {
    let mut deadline: Option<Instant> = None;
    while !first.is_empty() {
        let bufs = [IoSlice::new(first), IoSlice::new(second)];
        match s.write_vectored(&bufs) {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "closed")),
            Ok(n) => {
                if n >= first.len() {
                    let rem = n.saturating_sub(first.len());
                    first = &[];
                    second = second.get(rem..).unwrap_or(&[]);
                } else {
                    first = first.get(n..).unwrap_or(&[]);
                }
                if !first.is_empty() || !second.is_empty() {
                    let now = Instant::now();
                    let end = *deadline.get_or_insert_with(|| now + Duration::from_secs(1));
                    if end.saturating_duration_since(now).is_zero() {
                        return Err(io::Error::new(
                            io::ErrorKind::TimedOut,
                            "send stalled for 1 s",
                        ));
                    }
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                wait_writable(s.as_raw_fd(), &mut deadline)?;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    if second.is_empty() {
        return Ok(());
    }
    write_all_nb_with_deadline(s, second, &mut deadline)
}

/// Where media datagrams go.
pub enum DatagramOut {
    Udp { sock: UdpSocket, peer: SocketAddr },
    Stream,
}

impl DatagramOut {
    /// Bytes accepted by the socket, or None for best-effort buffer loss.
    pub fn send_observed<S: Write + AsRawFd>(
        &self,
        stream: &mut S,
        datagram: &[u8],
    ) -> io::Result<Option<usize>> {
        match self {
            DatagramOut::Udp { sock, peer } => match sock.send_to(datagram, peer) {
                Ok(n) if n == datagram.len() => Ok(Some(n)),
                Ok(_) => Ok(None),
                // Preserve best-effort loss without inventing a successful departure.
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => Ok(None),
                Err(e) => Err(e),
            },
            DatagramOut::Stream => {
                write_frame(stream, FRAME_DATAGRAM, datagram)?;
                Ok(Some(datagram.len() + 5))
            }
        }
    }
}

/// TCP keepalive (2 s idle, 1 s interval, 3 probes) and, on Linux, a 10 s user timeout, so
/// a viewer that vanishes without a FIN ends its session quickly.
pub fn harden_tcp(s: &TcpStream) {
    use std::os::fd::AsRawFd;
    let fd = s.as_raw_fd();
    let set = |level: i32, name: i32, value: i32| {
        // SAFETY: setsockopt with a valid fd and a pointer to a local int.
        unsafe {
            libc::setsockopt(
                fd,
                level,
                name,
                (&value as *const i32).cast(),
                std::mem::size_of::<i32>() as libc::socklen_t,
            );
        }
    };
    set(libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1);
    #[cfg(target_os = "linux")]
    set(libc::IPPROTO_TCP, libc::TCP_KEEPIDLE, 2);
    // macOS names the idle time TCP_KEEPALIVE and has no user timeout.
    #[cfg(target_os = "macos")]
    set(libc::IPPROTO_TCP, libc::TCP_KEEPALIVE, 2);
    set(libc::IPPROTO_TCP, libc::TCP_KEEPINTVL, 1);
    set(libc::IPPROTO_TCP, libc::TCP_KEEPCNT, 3);
    #[cfg(target_os = "linux")]
    set(libc::IPPROTO_TCP, libc::TCP_USER_TIMEOUT, 10_000);
}

/// Larger UDP buffers so a keyframe burst (hundreds of datagrams) is not dropped by the
/// kernel before pacing exists.
pub fn grow_udp_buffers(s: &std::net::UdpSocket) {
    use std::os::fd::AsRawFd;
    let size: i32 = 4 << 20;
    for name in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
        // SAFETY: setsockopt with a valid fd and a pointer to a local int.
        unsafe {
            libc::setsockopt(
                s.as_raw_fd(),
                libc::SOL_SOCKET,
                name,
                (&size as *const i32).cast(),
                std::mem::size_of::<i32>() as libc::socklen_t,
            );
        }
    }
}

#[cfg(test)]
#[path = "wire_tests.rs"]
mod tests;
