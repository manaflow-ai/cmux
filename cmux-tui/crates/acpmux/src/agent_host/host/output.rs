//! Keep the stdout read position and immediate text interrupt ordered.
//! The host numbers whole entries, but a later tool line may already be
//! in the pipe, a custody replay, BufReader or the reader's event channel.

use std::os::fd::{AsRawFd, RawFd};
use std::pin::Pin;
use std::sync::{Arc, Mutex, Weak};
use std::task::{Context, Poll};
use tokio::io::{AsyncRead, ReadBuf};

pub(super) trait Source: AsyncRead + Unpin + Send {
    fn live_fd(&self) -> Option<RawFd>;
}

impl Source for tokio::process::ChildStdout {
    fn live_fd(&self) -> Option<RawFd> {
        Some(self.as_raw_fd())
    }
}

impl Source for super::super::custody::RingPipe {
    fn live_fd(&self) -> Option<RawFd> {
        self.live_pipe()
    }
}

pub(super) type Pipe = Box<dyn Source>;

struct Progress {
    pipe: Pipe,
    read: u64,
}

pub(super) struct Reader(Arc<Mutex<Progress>>);

pub(super) struct Fence {
    progress: Weak<Mutex<Progress>>,
    pub(super) handled: u64,
}

pub(super) fn track(pipe: Pipe, start: u64) -> (Reader, Fence) {
    let reader = Reader(Arc::new(Mutex::new(Progress { pipe, read: start })));
    let fence = Fence { progress: Arc::downgrade(&reader.0), handled: start };
    (reader, fence)
}

impl AsyncRead for Reader {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        // The lock covers one nonblocking poll, never a wait for output.
        let Ok(mut progress) = self.0.lock() else {
            return Poll::Ready(Err(std::io::Error::other("stdout position lost")));
        };
        let before = buf.filled().len();
        let polled = Pin::new(&mut progress.pipe).poll_read(cx, buf);
        progress.read += (buf.filled().len() - before) as u64;
        polled
    }
}

impl Fence {
    /// Never await a reader or a writer. Check the kernel directly, since
    /// tokio may not have delivered readiness yet. Keep the reader from
    /// taking bytes between this observation and the single pipe write.
    pub(super) fn while_quiet(&self, write: impl FnOnce() -> bool) -> bool {
        let Some(progress) = self.progress.upgrade() else { return false };
        let Ok(progress) = progress.try_lock() else { return false };
        if progress.read != self.handled {
            return false;
        }
        let Some(fd) = progress.pipe.live_fd() else { return false };
        let mut p = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: the locked reader owns fd and p is one writable pollfd.
        let ready = unsafe { libc::poll(&mut p, 1, 0) };
        ready == 0 && write()
    }
}
