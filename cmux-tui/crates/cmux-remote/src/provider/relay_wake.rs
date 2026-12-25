//! Kernel wake notifications for [`super::registration_loop`]: wakes the registration loop
//! immediately on network route/interface changes (`cmux-netwatch`) and, on Linux, on
//! `CLOCK_REALTIME` steps (`TFD_TIMER_CANCEL_ON_SET`) without polling at 1 Hz while idle.

use std::sync::OnceLock;

use tokio::sync::watch;

fn shared_network_watch() -> &'static cmux_netwatch::NetworkWatch {
    static WATCH: OnceLock<cmux_netwatch::NetworkWatch> = OnceLock::new();
    WATCH.get_or_init(cmux_netwatch::NetworkWatch::start)
}

#[cfg(target_os = "linux")]
mod clock_jump {
    use std::io;
    use std::mem::MaybeUninit;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    use tokio::io::Interest;
    use tokio::io::unix::AsyncFd;

    pub(super) struct ClockJumpFd(AsyncFd<OwnedFd>);

    impl ClockJumpFd {
        pub(super) fn start() -> Option<Self> {
            // SAFETY: `timerfd_create` with valid clock and flags returns a fresh fd or -1.
            let raw = unsafe {
                libc::timerfd_create(libc::CLOCK_REALTIME, libc::TFD_NONBLOCK | libc::TFD_CLOEXEC)
            };
            if raw < 0 {
                return None;
            }
            // SAFETY: `raw` is a fresh fd owned exclusively here.
            let fd = unsafe { OwnedFd::from_raw_fd(raw) };
            arm(&fd).ok()?;
            let async_fd = AsyncFd::with_interest(fd, Interest::READABLE).ok()?;
            Some(Self(async_fd))
        }

        /// Waits until `CLOCK_REALTIME` steps (`ECANCELED`) or the far timer expires.
        /// Returns `false` if the descriptor hit an unrecoverable error and should be retired.
        pub(super) async fn wait(&self) -> bool {
            loop {
                let Ok(mut guard) = self.0.readable().await else {
                    return false;
                };
                let mut bytes = [0_u8; 8];
                // SAFETY: `bytes` is a valid 8-byte writable buffer for timerfd read(2).
                let n = unsafe {
                    libc::read(self.0.get_ref().as_raw_fd(), bytes.as_mut_ptr().cast(), bytes.len())
                };
                if n >= 0 {
                    guard.clear_ready();
                    return arm(self.0.get_ref()).is_ok();
                }
                let err = io::Error::last_os_error();
                match err.raw_os_error() {
                    Some(libc::EINTR) => continue,
                    Some(libc::EAGAIN) => {
                        guard.clear_ready();
                        continue;
                    }
                    Some(libc::ECANCELED) => {
                        guard.clear_ready();
                        let _ = arm(self.0.get_ref());
                        return true;
                    }
                    _ => return false,
                }
            }
        }
    }

    fn arm(fd: &OwnedFd) -> io::Result<()> {
        let mut now = MaybeUninit::<libc::timespec>::uninit();
        // SAFETY: `now` is valid writable storage for `clock_gettime`.
        if unsafe { libc::clock_gettime(libc::CLOCK_REALTIME, now.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: initialized by the successful `clock_gettime` call above.
        let now = unsafe { now.assume_init() };
        let spec = libc::itimerspec {
            it_interval: libc::timespec { tv_sec: 0, tv_nsec: 0 },
            it_value: libc::timespec {
                tv_sec: now.tv_sec.saturating_add(10 * 365 * 86_400),
                tv_nsec: 0,
            },
        };
        // SAFETY: `spec` is valid for the duration of `timerfd_settime`.
        let rc = unsafe {
            libc::timerfd_settime(
                fd.as_raw_fd(),
                libc::TFD_TIMER_ABSTIME | libc::TFD_TIMER_CANCEL_ON_SET,
                &spec,
                std::ptr::null_mut(),
            )
        };
        if rc < 0 {
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::ECANCELED) {
                return Ok(());
            }
            return Err(err);
        }
        Ok(())
    }
}

/// Wakes the steady-state relay registration loop immediately on OS network changes or
/// realtime clock jumps without periodic 1 Hz timer polling.
pub(super) struct ResumeWake {
    network: Option<watch::Receiver<u64>>,
    #[cfg(target_os = "linux")]
    clock_jump: Option<clock_jump::ClockJumpFd>,
    #[cfg(test)]
    test_wall_jump: watch::Receiver<u64>,
}

impl ResumeWake {
    pub(super) fn start() -> Self {
        Self {
            network: Some(shared_network_watch().subscribe()),
            #[cfg(target_os = "linux")]
            clock_jump: clock_jump::ClockJumpFd::start(),
            #[cfg(test)]
            test_wall_jump: super::test_wall::subscribe(),
        }
    }

    pub(super) async fn woken(&mut self) {
        let network = &mut self.network;
        let net_fut = async move {
            match network.as_mut() {
                Some(rx) => {
                    if rx.changed().await.is_ok() {
                        rx.borrow_and_update();
                    } else {
                        *network = None;
                        std::future::pending::<()>().await;
                    }
                }
                None => std::future::pending::<()>().await,
            }
        };

        #[cfg(target_os = "linux")]
        let clock = &mut self.clock_jump;
        #[cfg(target_os = "linux")]
        let clock_fut = async move {
            match clock.as_ref() {
                Some(fd) => {
                    if !fd.wait().await {
                        *clock = None;
                        std::future::pending::<()>().await;
                    }
                }
                None => std::future::pending::<()>().await,
            }
        };
        #[cfg(not(target_os = "linux"))]
        let clock_fut = std::future::pending::<()>();

        #[cfg(test)]
        let test_rx = &mut self.test_wall_jump;
        #[cfg(test)]
        let test_fut = async move {
            if test_rx.changed().await.is_ok() {
                test_rx.borrow_and_update();
            } else {
                std::future::pending::<()>().await;
            }
        };
        #[cfg(not(test))]
        let test_fut = std::future::pending::<()>();

        tokio::select! {
            () = net_fut => {}
            () = clock_fut => {}
            () = test_fut => {}
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn linux_clock_jump_timerfd_arms_and_stays_quiet_when_undisturbed() {
        let fd = clock_jump::ClockJumpFd::start();
        assert!(
            fd.is_some(),
            "timerfd_create(CLOCK_REALTIME) + TFD_TIMER_CANCEL_ON_SET should arm on Linux"
        );
        if let Some(fd) = fd {
            let woke = tokio::time::timeout(std::time::Duration::from_millis(20), fd.wait()).await;
            assert!(woke.is_err(), "undisturbed realtime clock must not wake spuriously");
        }
    }
}
