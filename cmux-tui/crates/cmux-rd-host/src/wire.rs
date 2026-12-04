//! Carriers for `cmux.rd/1` until the overlay datagram service (port 4103, lane 12) lands:
//! UDP datagrams, or one TCP stream that carries control messages and datagrams as frames
//! `u8 type (1 control JSON, 2 datagram)`, `u32 len`, payload.

use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream, UdpSocket};
use std::os::fd::AsRawFd;

pub const FRAME_CONTROL: u8 = 1;
pub const FRAME_DATAGRAM: u8 = 2;
const MAX_FRAME: usize = 1 << 20;

pub use cmux_rd_proto::control::Control;

/// Accumulates bytes from a non-blocking stream and yields complete frames.
#[derive(Default)]
pub struct FrameReader {
    buf: Vec<u8>,
    pos: usize,
}

const COMPACT_THRESHOLD: usize = 65536;

impl FrameReader {
    fn unread(&self) -> &[u8] {
        self.buf.get(self.pos..).unwrap_or_default()
    }

    fn compact(&mut self) {
        if self.pos >= self.buf.len() {
            self.buf.clear();
            self.pos = 0;
        } else if self.pos > 0 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }
    }

    /// Reads what is available; returns Err on EOF or a hard error.
    pub fn fill<S: Read>(&mut self, s: &mut S) -> io::Result<()> {
        if self.pos > 0 && (self.pos >= self.buf.len() || self.buf.len() > MAX_FRAME + 5) {
            self.compact();
        }
        let mut chunk = [0u8; 65536];
        // Bounded: process what is buffered before reading more from a fast sender.
        while self.unread().len() <= MAX_FRAME + 5 {
            match s.read(&mut chunk) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "peer closed")),
                Ok(n) => self.buf.extend_from_slice(&chunk[..n]),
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
        self.unread().first().is_some_and(|&b| b != FRAME_CONTROL)
    }

    pub fn next(&mut self) -> io::Result<Option<(u8, Vec<u8>)>> {
        let unread = self.unread();
        if unread.len() < 5 {
            return Ok(None);
        }
        let len = usize::try_from(u32::from_le_bytes([unread[1], unread[2], unread[3], unread[4]]))
            .unwrap_or(usize::MAX);
        if len > MAX_FRAME {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "frame too large"));
        }
        let frame_len = 5 + len;
        if unread.len() < frame_len {
            return Ok(None);
        }
        let ty = unread[0];
        let payload = unread[5..frame_len].to_vec();
        self.pos += frame_len;
        if self.pos >= self.buf.len()
            || (self.pos >= COMPACT_THRESHOLD && self.pos >= self.buf.len() / 2)
        {
            self.compact();
        }
        Ok(Some((ty, payload)))
    }
}

pub fn write_frame<S: Write + AsRawFd>(s: &mut S, ty: u8, payload: &[u8]) -> io::Result<()> {
    if payload.len() > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "frame too large"));
    }
    let len = u32::try_from(payload.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "frame too large"))?;
    let len_bytes = len.to_le_bytes();
    let header = [ty, len_bytes[0], len_bytes[1], len_bytes[2], len_bytes[3]];
    write_pair_nb(s, &header, payload)
}

pub fn write_control<S: Write + AsRawFd>(s: &mut S, c: &Control) -> io::Result<()> {
    let json = serde_json::to_vec(c).map_err(io::Error::other)?;
    write_frame(s, FRAME_CONTROL, &json)
}

/// Writes `head` then `body` to a non-blocking stream without copying the payload into a
/// temporary buffer, waiting for writability when the kernel buffer is full (flow control keeps
/// this rare: at most one frame is in flight).
fn write_pair_nb<S: Write + AsRawFd>(
    s: &mut S,
    mut head: &[u8],
    mut body: &[u8],
) -> io::Result<()> {
    // One deadline for the whole write: a viewer that drains slowly cannot hold the loop.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
    while !head.is_empty() || !body.is_empty() {
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "send stalled for 1 s"));
        }
        let written = if head.is_empty() {
            s.write(body)
        } else if body.is_empty() {
            s.write(head)
        } else {
            s.write_vectored(&[io::IoSlice::new(head), io::IoSlice::new(body)])
        };
        match written {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "closed")),
            Ok(n) => {
                let from_head = n.min(head.len());
                head = &head[from_head..];
                let from_body = (n - from_head).min(body.len());
                body = &body[from_body..];
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                let mut pfd = libc::pollfd { fd: s.as_raw_fd(), events: libc::POLLOUT, revents: 0 };
                // SAFETY: one valid pollfd; bounded wait.
                let rc = unsafe { libc::poll(&mut pfd, 1, left.as_millis().clamp(1, 1000) as i32) };
                if rc == 0 {
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "send stalled for 1 s"));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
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
