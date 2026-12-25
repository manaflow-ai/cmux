//! Event-driven stop waiting and shutdown wake bridge for `machine_agent`.
//!
//! Eliminates the 10 Hz (`100 ms`) polling loops in `MachineAgent::run()` and
//! `SystemWait::wait()` (`864,000` wakeups/day) by waiting directly on the
//! process signal wake descriptor (`SIGNAL_WAKE_READER`) via `libc::poll` on
//! Unix, or a `Condvar`/callback in tests.

#[cfg(unix)]
use std::os::fd::{AsRawFd, RawFd};
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Owned guard for an active stop-wake watcher. Dropping it signals the helper
/// thread (if any) via the closing pipe and joins it cleanly.
pub(super) struct StopWakeGuard {
    #[cfg(unix)]
    done_tx: Option<UnixStream>,
    handle: Option<JoinHandle<()>>,
    on_drop: Option<Box<dyn FnOnce() + Send>>,
}

impl StopWakeGuard {
    #[cfg(test)]
    pub(super) fn with_cleanup(cleanup: impl FnOnce() + Send + 'static) -> Self {
        Self {
            #[cfg(unix)]
            done_tx: None,
            handle: None,
            on_drop: Some(Box::new(cleanup)),
        }
    }
}

impl Drop for StopWakeGuard {
    fn drop(&mut self) {
        if let Some(cleanup) = self.on_drop.take() {
            cleanup();
        }
        #[cfg(unix)]
        {
            drop(self.done_tx.take());
        }
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// Waits up to `duration` for `fd` to become readable and `requested()` to turn
/// true. Returns `false` if interrupted by stop, `true` if `duration` elapsed.
#[cfg(unix)]
pub(super) fn poll_fd_until_stop(
    fd: RawFd,
    duration: Duration,
    requested: impl Fn() -> bool,
) -> bool {
    let deadline = Instant::now().checked_add(duration).unwrap_or_else(Instant::now);
    while !requested() {
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            return !requested();
        };
        if remaining.is_zero() {
            return !requested();
        }
        if fd < 0 {
            std::thread::sleep(remaining.min(Duration::from_millis(100)));
            continue;
        }
        let wait_ms = i32::try_from(remaining.as_millis().max(1)).unwrap_or(i32::MAX);
        let mut pfd = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: `pfd` references one valid pollfd for a live descriptor.
        let polled = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
        if polled > 0 {
            if requested() {
                return false;
            }
            // Readable descriptor while stop flag is still false: avoid busy-spinning.
            std::thread::sleep(remaining.min(Duration::from_millis(10)));
        }
    }
    false
}

/// Spawns an owned watcher thread that blocks in `libc::poll` on the signal
/// wake fd and an internal cancel pipe, invoking `wake()` as soon as a
/// termination signal arrives and exiting immediately when the returned guard drops.
#[cfg(unix)]
pub(super) fn spawn_fd_stop_watcher(
    fd: RawFd,
    requested: fn() -> bool,
    wake: Box<dyn Fn() + Send + Sync>,
) -> Option<StopWakeGuard> {
    if fd < 0 {
        return None;
    }
    let (done_rx, done_tx) = UnixStream::pair().ok()?;
    let handle = std::thread::Builder::new()
        .name("machine-agent-stop".into())
        .spawn(move || {
            loop {
                if requested() {
                    wake();
                    return;
                }
                let mut fds = [
                    libc::pollfd { fd, events: libc::POLLIN, revents: 0 },
                    libc::pollfd { fd: done_rx.as_raw_fd(), events: libc::POLLIN, revents: 0 },
                ];
                // SAFETY: `fds` holds two live descriptors: the process-lifetime wake fd
                // and `done_rx` owned by this thread.
                let polled = unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) };
                if polled < 0 {
                    if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    return;
                }
                let [signal_fd, done_fd] = fds;
                if done_fd.revents != 0 {
                    return;
                }
                if signal_fd.revents != 0 {
                    if requested() {
                        wake();
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
            }
        })
        .ok()?;
    Some(StopWakeGuard { done_tx: Some(done_tx), handle: Some(handle), on_drop: None })
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::io::Write;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn poll_fd_until_stop_wakes_immediately_on_signal_byte() -> std::io::Result<()> {
        let (rx, mut tx) = UnixStream::pair()?;
        let stopped = Arc::new(AtomicBool::new(false));
        let stopped_bg = Arc::clone(&stopped);
        let trigger = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(15));
            stopped_bg.store(true, Ordering::Release);
            let _ = tx.write_all(&[1]);
        });

        let started = Instant::now();
        let completed = poll_fd_until_stop(rx.as_raw_fd(), Duration::from_secs(5), || {
            stopped.load(Ordering::Acquire)
        });
        let _ = trigger.join();

        assert!(!completed, "stop signal must interrupt wait");
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "poll_fd_until_stop should wake immediately on signal byte"
        );
        Ok(())
    }

    #[test]
    fn spawn_fd_stop_watcher_invokes_wake_and_joins_cleanly_on_drop() -> std::io::Result<()> {
        static TEST_STOP: AtomicBool = AtomicBool::new(false);
        TEST_STOP.store(false, Ordering::Release);

        let (rx, mut tx) = UnixStream::pair()?;
        let (wake_tx, wake_rx) = std::sync::mpsc::channel();
        let guard = spawn_fd_stop_watcher(
            rx.as_raw_fd(),
            || TEST_STOP.load(Ordering::Acquire),
            Box::new(move || {
                let _ = wake_tx.send(());
            }),
        );
        assert!(guard.is_some());

        TEST_STOP.store(true, Ordering::Release);
        tx.write_all(&[1])?;
        assert!(wake_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        drop(guard);

        // Dropping a guard when no signal arrived must also wake and join immediately.
        TEST_STOP.store(false, Ordering::Release);
        let (rx2, _tx2) = UnixStream::pair()?;
        let guard2 = spawn_fd_stop_watcher(
            rx2.as_raw_fd(),
            || TEST_STOP.load(Ordering::Acquire),
            Box::new(|| {}),
        );
        let started = Instant::now();
        drop(guard2);
        assert!(started.elapsed() < Duration::from_secs(2));
        Ok(())
    }
}
