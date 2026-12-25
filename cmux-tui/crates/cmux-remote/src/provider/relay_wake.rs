//! Kernel wake notifications for [`super::registration_loop`]: wakes the registration loop
//! immediately on network route/interface changes (`cmux-netwatch`), on Linux `CLOCK_REALTIME`
//! steps (`TFD_TIMER_CANCEL_ON_SET`), and on macOS system sleep wakeups
//! (`IORegisterForSystemPower` / `kIOMessageSystemHasPoweredOn`) without polling at 1 Hz while idle.

use std::sync::OnceLock;

use tokio::sync::watch;

fn shared_network_watch() -> &'static cmux_netwatch::NetworkWatch {
    static WATCH: OnceLock<cmux_netwatch::NetworkWatch> = OnceLock::new();
    WATCH.get_or_init(cmux_netwatch::NetworkWatch::start)
}

#[cfg(target_os = "macos")]
mod mac_power_wake {
    use std::ffi::c_void;
    use std::sync::OnceLock;
    use std::sync::atomic::{AtomicU32, Ordering};

    use tokio::sync::watch;

    type CFRunLoopRef = *mut c_void;
    type CFRunLoopSourceRef = *mut c_void;
    type CFStringRef = *const c_void;
    type IONotificationPortRef = *mut c_void;
    type IOServiceInterestCallback = unsafe extern "C" fn(
        refcon: *mut c_void,
        service: u32,
        message_type: u32,
        message_argument: *mut c_void,
    );

    // `iokit_common_msg(0x270 / 0x280 / 0x300)` from <IOKit/IOMessage.h>.
    const K_IO_MESSAGE_CAN_SYSTEM_SLEEP: u32 = 0xe000_0270;
    const K_IO_MESSAGE_SYSTEM_WILL_SLEEP: u32 = 0xe000_0280;
    const K_IO_MESSAGE_SYSTEM_HAS_POWERED_ON: u32 = 0xe000_0300;

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFRunLoopDefaultMode: CFStringRef;
        fn CFRunLoopGetCurrent() -> CFRunLoopRef;
        fn CFRunLoopAddSource(rl: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef);
        fn CFRunLoopRun();
    }

    type RegisterFn = unsafe extern "C" fn(
        refcon: *mut c_void,
        the_port_ref: *mut IONotificationPortRef,
        callback: IOServiceInterestCallback,
        notifier: *mut u32,
    ) -> u32;
    type AllowFn = unsafe extern "C" fn(kernel_port: u32, notification_id: isize) -> i32;
    type PortSourceFn = unsafe extern "C" fn(notify: IONotificationPortRef) -> CFRunLoopSourceRef;

    struct PowerState {
        root_port: AtomicU32,
        allow_fn: AllowFn,
        tx: watch::Sender<u64>,
    }

    unsafe extern "C" fn power_callback(
        refcon: *mut c_void,
        _service: u32,
        message_type: u32,
        message_argument: *mut c_void,
    ) {
        if refcon.is_null() {
            return;
        }
        // SAFETY: `refcon` points to the leaked `Box<PowerState>` registered below for the
        // process lifetime of this background run-loop thread.
        let state = unsafe { &*(refcon.cast::<PowerState>()) };
        match message_type {
            K_IO_MESSAGE_CAN_SYSTEM_SLEEP | K_IO_MESSAGE_SYSTEM_WILL_SLEEP => {
                let port = state.root_port.load(Ordering::Acquire);
                if port != 0 {
                    // SAFETY: `allow_fn` is `IOAllowPowerChange` resolved from IOKit.framework;
                    // `message_argument` is the opaque notification ID passed by IOKit.
                    unsafe { (state.allow_fn)(port, message_argument as isize) };
                }
            }
            K_IO_MESSAGE_SYSTEM_HAS_POWERED_ON => {
                state.tx.send_modify(|epoch| *epoch = epoch.wrapping_add(1));
            }
            _ => {}
        }
    }

    /// Subscribes to process-wide macOS `kIOMessageSystemHasPoweredOn` wake events.
    ///
    /// Resolves IOKit power symbols via `dlopen`/`dlsym` so cross-linking against minimal macOS
    /// stubs never fails while real macOS hosts get sub-millisecond sleep/wake notifications even
    /// when returning on the exact same IP address.
    pub(super) fn subscribe() -> Option<watch::Receiver<u64>> {
        static WAKE_TX: OnceLock<Option<watch::Sender<u64>>> = OnceLock::new();
        WAKE_TX
            .get_or_init(|| {
                // SAFETY: `dlopen`/`dlsym` on the system IOKit framework path.
                let (register_fn, allow_fn, port_source_fn) = unsafe {
                    let lib = libc::dlopen(
                        c"/System/Library/Frameworks/IOKit.framework/IOKit".as_ptr(),
                        libc::RTLD_LAZY | libc::RTLD_LOCAL,
                    );
                    if lib.is_null() {
                        return None;
                    }
                    let reg = libc::dlsym(lib, c"IORegisterForSystemPower".as_ptr());
                    let allow = libc::dlsym(lib, c"IOAllowPowerChange".as_ptr());
                    let src = libc::dlsym(lib, c"IONotificationPortGetRunLoopSource".as_ptr());
                    if reg.is_null() || allow.is_null() || src.is_null() {
                        return None;
                    }
                    (
                        std::mem::transmute::<*mut c_void, RegisterFn>(reg),
                        std::mem::transmute::<*mut c_void, AllowFn>(allow),
                        std::mem::transmute::<*mut c_void, PortSourceFn>(src),
                    )
                };
                let (tx, _rx) = watch::channel(0_u64);
                let state = Box::leak(Box::new(PowerState {
                    root_port: AtomicU32::new(0),
                    allow_fn,
                    tx: tx.clone(),
                }));
                struct SendPtr(*mut c_void);
                // SAFETY: `PowerState` is immutable except for `AtomicU32` and `watch::Sender`,
                // both of which are `Send + Sync`, and the leaked allocation lives forever.
                unsafe impl Send for SendPtr {}
                impl SendPtr {
                    fn into_ptr(self) -> *mut c_void {
                        self.0
                    }
                }
                let refcon = SendPtr((state as *mut PowerState).cast::<c_void>());
                let spawned = std::thread::Builder::new()
                    .name("cmux-relay-power-wake".into())
                    .spawn(move || {
                        let ptr = refcon.into_ptr();
                        let mut notify_port: IONotificationPortRef = std::ptr::null_mut();
                        let mut notifier: u32 = 0;
                        // SAFETY: valid out-pointers and static callback; `ptr` lives forever.
                        let root_port = unsafe {
                            register_fn(ptr, &mut notify_port, power_callback, &mut notifier)
                        };
                        if root_port == 0 || notify_port.is_null() {
                            return;
                        }
                        // SAFETY: `ptr` is the leaked `PowerState` allocated above.
                        unsafe { &*(ptr.cast::<PowerState>()) }
                            .root_port
                            .store(root_port, Ordering::Release);
                        // SAFETY: `notify_port` was created by `IORegisterForSystemPower`;
                        // `CFRunLoopGetCurrent()` returns this thread's run loop.
                        unsafe {
                            let source = port_source_fn(notify_port);
                            if !source.is_null() {
                                CFRunLoopAddSource(
                                    CFRunLoopGetCurrent(),
                                    source,
                                    kCFRunLoopDefaultMode,
                                );
                                CFRunLoopRun();
                            }
                        }
                    });
                spawned.ok()?;
                Some(tx)
            })
            .as_ref()
            .map(watch::Sender::subscribe)
    }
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
            // SAFETY: `fd` is an exclusively owned non-blocking timerfd kept alive by `AsyncFd`.
            let async_fd =
                unsafe { AsyncFd::register_with_interest(fd, Interest::READABLE) }.ok()?;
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

/// Wakes the steady-state relay registration loop immediately on OS network changes,
/// Linux realtime clock jumps, or macOS system power wakes without periodic 1 Hz polling.
pub(super) struct ResumeWake {
    network: Option<watch::Receiver<u64>>,
    #[cfg(target_os = "macos")]
    mac_power: Option<watch::Receiver<u64>>,
    #[cfg(target_os = "linux")]
    clock_jump: Option<clock_jump::ClockJumpFd>,
    #[cfg(test)]
    test_wall_jump: watch::Receiver<u64>,
}

impl ResumeWake {
    pub(super) fn start() -> Self {
        Self {
            network: Some(shared_network_watch().subscribe()),
            #[cfg(target_os = "macos")]
            mac_power: mac_power_wake::subscribe(),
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

        #[cfg(target_os = "macos")]
        let mac_power = &mut self.mac_power;
        #[cfg(target_os = "macos")]
        let power_fut = async move {
            match mac_power.as_mut() {
                Some(rx) => {
                    if rx.changed().await.is_ok() {
                        rx.borrow_and_update();
                    } else {
                        *mac_power = None;
                        std::future::pending::<()>().await;
                    }
                }
                None => std::future::pending::<()>().await,
            }
        };
        #[cfg(not(target_os = "macos"))]
        let power_fut = std::future::pending::<()>();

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
            () = power_fut => {}
            () = clock_fut => {}
            () = test_fut => {}
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
mod linux_tests {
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

#[cfg(all(test, target_os = "macos"))]
mod macos_tests {
    use super::*;

    #[tokio::test]
    async fn macos_power_wake_subscribes_and_stays_quiet_while_awake() {
        let rx = mac_power_wake::subscribe();
        assert!(rx.is_some(), "IORegisterForSystemPower wake subscription should succeed on macOS");
        if let Some(mut rx) = rx {
            let woke =
                tokio::time::timeout(std::time::Duration::from_millis(20), rx.changed()).await;
            assert!(woke.is_err(), "awake macOS host must not emit spurious power-wake events");
        }
    }
}
