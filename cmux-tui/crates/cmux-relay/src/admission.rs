use std::future::Future;
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;

use axum::serve::Listener;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::time::{Instant, Sleep};

use crate::config::RelayConfig;

const ACCEPT_RETRY_INITIAL: Duration = Duration::from_millis(50);
const ACCEPT_RETRY_MAX: Duration = Duration::from_secs(1);

/// Applies resource and time bounds before a connection reaches HTTP parsing.
pub struct AdmissionListener {
    inner: TcpListener,
    permits: std::sync::Arc<Semaphore>,
    header_timeout: Duration,
    keepalive_timeout: Duration,
    maximum_header_bytes: usize,
}

impl AdmissionListener {
    pub(crate) fn new(inner: TcpListener, config: &RelayConfig) -> Self {
        Self {
            inner,
            permits: std::sync::Arc::new(Semaphore::new(config.max_http_connections)),
            header_timeout: config.http_header_timeout,
            keepalive_timeout: config.http_keepalive_timeout,
            maximum_header_bytes: config.max_http_header_bytes,
        }
    }
}

impl Listener for AdmissionListener {
    type Io = AdmissionStream;
    type Addr = std::net::SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        let mut retry_attempt = 0u32;
        loop {
            // The semaphore is private and nothing closes it, so acquire
            // fails only if that changes; then this listener admits no one.
            let Ok(permit) = self.permits.clone().acquire_owned().await else {
                eprintln!("cmux-relay: admission semaphore closed; accepting no connections");
                return std::future::pending().await;
            };
            match self.inner.accept().await {
                Ok((stream, address)) => {
                    let _ = stream.set_nodelay(true);
                    return (
                        AdmissionStream::new(
                            stream,
                            permit,
                            self.header_timeout,
                            self.keepalive_timeout,
                            self.maximum_header_bytes,
                        ),
                        address,
                    );
                }
                Err(_) => {
                    // Back off every listener failure, including per-connection aborts. A
                    // peer can cause those errors repeatedly, so an immediate retry would
                    // let it turn the accept task into a CPU spin. The sleep future is
                    // cancellation-safe: dropping the listener drops this future.
                    tokio::time::sleep(accept_retry_delay(retry_attempt)).await;
                    retry_attempt = retry_attempt.saturating_add(1);
                }
            }
        }
    }

    fn local_addr(&self) -> io::Result<Self::Addr> {
        self.inner.local_addr()
    }
}

fn accept_retry_delay(attempt: u32) -> Duration {
    let shift = attempt.min(6);
    let multiplier = 1u32 << shift;
    ACCEPT_RETRY_INITIAL.checked_mul(multiplier).unwrap_or(ACCEPT_RETRY_MAX).min(ACCEPT_RETRY_MAX)
}

pub struct AdmissionStream {
    inner: TcpStream,
    _permit: OwnedSemaphorePermit,
    deadline: Pin<Box<Sleep>>,
    idle_deadline: Option<Instant>,
    keepalive_timeout: Duration,
    maximum_header_bytes: usize,
    header_bytes: usize,
    delimiter_bytes: u8,
    header_complete: bool,
}

impl AdmissionStream {
    fn new(
        inner: TcpStream,
        permit: OwnedSemaphorePermit,
        header_timeout: Duration,
        keepalive_timeout: Duration,
        maximum_header_bytes: usize,
    ) -> Self {
        Self {
            inner,
            _permit: permit,
            deadline: Box::pin(tokio::time::sleep(header_timeout)),
            idle_deadline: None,
            keepalive_timeout,
            maximum_header_bytes,
            header_bytes: 0,
            delimiter_bytes: 0,
            header_complete: false,
        }
    }

    fn observe_read(&mut self, bytes: &[u8]) -> io::Result<()> {
        if self.header_complete || bytes.is_empty() {
            if !bytes.is_empty() {
                self.record_activity();
            }
            return Ok(());
        }
        let mut cursor = 0_usize;
        while self.delimiter_bytes != 0 {
            let Some(&byte) = bytes.get(cursor) else {
                return Ok(());
            };
            self.header_bytes = self.header_bytes.checked_add(1).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "HTTP header byte count overflowed")
            })?;
            if self.header_bytes > self.maximum_header_bytes {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "HTTP headers exceeded the relay byte limit",
                ));
            }
            cursor = cursor.saturating_add(1);
            self.delimiter_bytes = match (self.delimiter_bytes, byte) {
                (1, b'\n') => 2,
                (1, b'\r') => 1,
                (2, b'\r') => 3,
                (3, b'\n') => 4,
                (_, b'\r') => 1,
                _ => 0,
            };
            if self.delimiter_bytes == 4 {
                self.header_complete = true;
                self.record_activity();
                return Ok(());
            }
        }
        let rest = bytes.get(cursor..).unwrap_or_default();
        if rest.is_empty() {
            return Ok(());
        }
        let allowed = self.maximum_header_bytes.saturating_sub(self.header_bytes);
        let scan_len = rest.len().min(allowed);
        let scan = rest.get(..scan_len).unwrap_or_default();
        if let Some(end) = find_header_end(scan) {
            self.header_bytes = self.header_bytes.saturating_add(end);
            self.delimiter_bytes = 4;
            self.header_complete = true;
            self.record_activity();
            return Ok(());
        }
        if rest.len() > allowed {
            if self.header_bytes == usize::MAX {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "HTTP header byte count overflowed",
                ));
            }
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "HTTP headers exceeded the relay byte limit",
            ));
        }
        self.header_bytes = self.header_bytes.saturating_add(scan_len);
        self.delimiter_bytes = trailing_delimiter_state(scan);
        Ok(())
    }

    fn record_activity(&mut self) {
        if let Some(idle_deadline) = Instant::now().checked_add(self.keepalive_timeout) {
            self.idle_deadline = Some(idle_deadline);
            self.deadline.as_mut().reset(idle_deadline);
        }
    }

    fn poll_deadline(&mut self, context: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.deadline.as_mut().poll(context) {
            Poll::Ready(()) => {
                if let Some(idle_deadline) = self.idle_deadline
                    && Instant::now() < idle_deadline
                {
                    self.deadline.as_mut().reset(idle_deadline);
                    let _ = self.deadline.as_mut().poll(context);
                    return Poll::Pending;
                }
                Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    if self.header_complete {
                        "relay connection exceeded its keepalive deadline"
                    } else {
                        "relay HTTP headers were not completed before the deadline"
                    },
                )))
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl AsyncRead for AdmissionStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let previous_length = buffer.filled().len();
        match Pin::new(&mut self.inner).poll_read(context, buffer) {
            Poll::Ready(Ok(())) => {
                let bytes = buffer.filled().get(previous_length..).unwrap_or_default();
                Poll::Ready(self.observe_read(bytes))
            }
            Poll::Ready(Err(error)) => Poll::Ready(Err(error)),
            Poll::Pending => self.poll_deadline(context),
        }
    }
}

impl AsyncWrite for AdmissionStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
        buffer: &[u8],
    ) -> Poll<Result<usize, io::Error>> {
        match Pin::new(&mut self.inner).poll_write(context, buffer) {
            Poll::Ready(Ok(written)) => {
                if written != 0 && self.header_complete {
                    self.record_activity();
                }
                Poll::Ready(Ok(written))
            }
            Poll::Ready(Err(error)) => Poll::Ready(Err(error)),
            Poll::Pending => match self.poll_deadline(context) {
                Poll::Ready(Err(error)) => Poll::Ready(Err(error)),
                Poll::Ready(Ok(())) | Poll::Pending => Poll::Pending,
            },
        }
    }

    fn poll_flush(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Result<(), io::Error>> {
        match Pin::new(&mut self.inner).poll_flush(context) {
            Poll::Pending => self.poll_deadline(context),
            ready => ready,
        }
    }

    fn poll_shutdown(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Result<(), io::Error>> {
        Pin::new(&mut self.inner).poll_shutdown(context)
    }
}

/// Finds the byte offset immediately after the first `\r\n\r\n` in `bytes`.
/// Uses an 8-byte SWAR `\n` scan to skip non-newline header bytes in bulk.
fn find_header_end(bytes: &[u8]) -> Option<usize> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const NL: u64 = 0x0A0A_0A0A_0A0A_0A0A;

    if bytes.len() < 4 {
        return None;
    }
    let mut base = 0_usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else {
            break;
        };
        let x = u64::from_le_bytes(arr) ^ NL;
        let mut hits = x.wrapping_sub(LO) & !x & HI;
        while hits != 0 {
            let off = (hits.trailing_zeros() / 8) as usize;
            let pos = base.saturating_add(off);
            if pos >= 3 && bytes.get(pos.saturating_sub(3)..=pos) == Some(b"\r\n\r\n".as_slice()) {
                return Some(pos.saturating_add(1));
            }
            hits &= hits.wrapping_sub(1);
        }
        base = base.saturating_add(8);
    }
    for (off, &b) in chunks.remainder().iter().enumerate() {
        if b == b'\n' {
            let pos = base.saturating_add(off);
            if pos >= 3 && bytes.get(pos.saturating_sub(3)..=pos) == Some(b"\r\n\r\n".as_slice()) {
                return Some(pos.saturating_add(1));
            }
        }
    }
    None
}

fn trailing_delimiter_state(bytes: &[u8]) -> u8 {
    if bytes.ends_with(b"\r\n\r") {
        3
    } else if bytes.ends_with(b"\r\n") {
        2
    } else if bytes.ends_with(b"\r") {
        1
    } else {
        0
    }
}

#[cfg(test)]
#[path = "admission_tests.rs"]
mod tests;
