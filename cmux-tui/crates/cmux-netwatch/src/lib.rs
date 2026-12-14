//! Notices when this computer's network changes (an address comes or goes, an interface goes up
//! or down: Wi-Fi back after a wake, a switch of networks, a VPN), so each link that rides the
//! network can act at once: a parked recovery dials now, a dial on the old network is dropped,
//! and a live link is probed. Without it a link that rode the old route waited out its
//! heartbeat, and a parked one its backoff. Its users: cmux-remote's machine link
//! (`network_watch::forward`) and acpmux's peer links (`peer_network.rs`).
//!
//! macOS reads its kernel network events (`PF_SYSTEM`), Linux its netlink route groups; both are kernel
//! messages read on one thread, with no polling. A burst (an interface coming up adds several
//! addresses) is one change, [`SETTLE`] after its first message, and only when it left this
//! computer's usable addresses ([`Usable`]: each up and running interface's, loopback and
//! link-local left out) other than they were. A burst that changes none is no change: on
//! a busy Mac (2026-11-22) a VM bridge (`bridge0`) added and removed the same ULA address every
//! minute or two, and each such burst had all 39 peer links probe and several reconnect (1-6 MB
//! of frames each). An address list that cannot be read counts as a change, as before. Changes
//! that come fast are damped ([`HOLD`] doubling to [`MAX_HOLD`]): at most one per hold, and an
//! address that comes and goes inside a hold is none, so the cost stays constant however fast
//! addresses churn. Route messages (`RTM_MISS`, cloned routes) never count, and macOS never
//! delivers them: the routing socket woke an idle daemon for each (1.4 a second on an idle Mac).
//! Nor does the macOS kernel deliver network events of a subclass that is never a change (an IPv6
//! router advertisement, link quality): each socket is filtered to one subclass that can be.
//!
//! A wake from sleep is a change too, at once and whatever the addresses are (`sleep.rs`). Each
//! time the thread wakes for any reason, it compares a clock that counts sleep with one that
//! does not; when the gap between them grew, the computer slept. On macOS a wake brings kernel
//! network events (Wi-Fi's link comes up), so the thread sees it then. Linux also has a kernel
//! event: a realtime timer cancelled when the clock is set, which the kernel does on resume (and
//! for a set clock). One wake seen both ways is one change.
//!
//! Each change bumps a generation. A link phase that starts later (the first connect, a
//! recovery) does not subscribe afresh, which would mark a change made in between as seen: the
//! owner takes one receiver before its first dial and keeps it, so a change made while it was
//! dialing still reaches the link once it exists.

use std::collections::BTreeSet;
use std::net::IpAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::sync::watch;

mod sleep;

/// How long a burst of routing messages is gathered into one change.
pub const SETTLE: Duration = Duration::from_millis(300);

/// The network's change generation for one process. Dropping its last clone ends the watch
/// thread at once: the thread waits on the kernel's socket and on a pipe this holds the write end
/// of, with no timeout, so an idle watch never wakes (it checked for its owner every 2 s before,
/// 0.5 wakes a second in every acpmux daemon, where the watch is a static nobody drops).
#[derive(Debug, Clone)]
pub struct NetworkWatch {
    generation: Arc<watch::Sender<u64>>,
    /// The wake pipe's write end; closed when the last clone drops, which ends the thread.
    #[allow(dead_code)]
    owner: Option<Arc<OwnerEnd>>,
}

/// The write end of the watch thread's wake pipe: dropped, it hangs up the thread's read end.
#[cfg(unix)]
#[derive(Debug)]
struct OwnerEnd(#[allow(dead_code)] std::os::fd::OwnedFd);

/// The read end the watch thread polls beside the kernel's socket: hung up when its owner drops.
#[cfg(unix)]
#[derive(Debug)]
struct Ended(std::os::fd::OwnedFd);

/// No wake pipe off unix: [`imp::open`] finds no socket there, so no watch thread starts.
#[cfg(not(unix))]
#[derive(Debug)]
struct OwnerEnd;

/// No wake pipe off unix (see [`OwnerEnd`]).
#[cfg(not(unix))]
#[derive(Debug)]
struct Ended;

/// Off unix there is no pipe(2), and no kernel watch for one to end.
#[cfg(not(unix))]
fn owner_pipe() -> Option<(OwnerEnd, Ended)> {
    None
}

/// A wake pipe (both ends close on exec), or None when the system has no fd for one.
#[cfg(unix)]
fn owner_pipe() -> Option<(OwnerEnd, Ended)> {
    use std::os::fd::FromRawFd;
    let mut fds = [0; 2];
    // SAFETY: pipe(2) fills two fds owned below.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return None;
    }
    for fd in fds {
        // SAFETY: fcntl(2) on a fd pipe(2) just opened.
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    // SAFETY: fresh fds from pipe(2), each owned once.
    let (read, write) = unsafe {
        (std::os::fd::OwnedFd::from_raw_fd(fds[0]), std::os::fd::OwnedFd::from_raw_fd(fds[1]))
    };
    Some((OwnerEnd(write), Ended(read)))
}

impl NetworkWatch {
    /// Starts the kernel watch on its own thread. On a platform without one, or when its socket
    /// cannot be opened, nothing ever bumps the generation: the link relies on its heartbeat,
    /// as before.
    pub fn start() -> Self {
        let mut watch = Self::manual();
        if let (Some(socket), Some((owner, ended))) = (imp::open(), owner_pipe()) {
            let weak = Arc::downgrade(&watch.generation);
            watch.owner = Some(Arc::new(owner));
            let _ =
                std::thread::Builder::new().name("cmux-network-watch".into()).spawn(move || {
                    run_until(
                        socket,
                        ended,
                        usable,
                        || {
                            if let Some(generation) = weak.upgrade() {
                                bump(&generation);
                            }
                        },
                        || {},
                    );
                });
        }
        watch
    }

    /// A watch no kernel socket feeds; [`NetworkWatch::signal`] is its only source.
    pub fn manual() -> Self {
        Self { generation: Arc::new(watch::channel(0).0), owner: None }
    }

    /// Record a change, as the kernel watch does after a burst settles.
    pub fn signal(&self) {
        bump(&self.generation);
    }

    /// A receiver that sees every change made after this call, however late it is read.
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.generation.subscribe()
    }

    /// Test hook: runs the watch loop of [`NetworkWatch::start`] on this thread, with no kernel
    /// socket and the time asleep (the sleep clocks' gap) read from `readings`: the first when the
    /// loop starts, then one after each wake of the thread (each with nothing to read). Returns
    /// when the readings run out. A sleep between two readings bumps this watch, as on a real
    /// wake.
    #[doc(hidden)]
    pub fn replay_time_asleep(&self, readings: impl IntoIterator<Item = Duration>) {
        let source = sleep::Replay::new(readings.into_iter());
        run(source, || Some(Usable::new()), || self.signal(), || {});
    }
}

fn bump(generation: &watch::Sender<u64>) {
    generation.send_modify(|value| *value = value.wrapping_add(1));
}

/// This computer's usable addresses: each address of an interface that is up and running, by
/// interface, leaving out loopback and link-local ones (IPv6 `fe80::/10`, which every interface
/// has, AWDL's and a VM bridge's too, and IPv4 `169.254/16`, the self-assigned address a
/// Thunderbolt bridge or USB NIC with no DHCP gets and drops: no peer link rides either). None
/// when they cannot be read.
pub type Usable = BTreeSet<(String, IpAddr)>;

/// How long a reported change holds the next one back, at first. A change after a quiet network
/// is reported at once ([`SETTLE`]); one inside the hold waits for its end and is reported then
/// only if the addresses still differ from the last ones reported.
pub const HOLD: Duration = Duration::from_secs(5);

/// The longest hold. Each change reported less than this after the last hold's end doubles the
/// hold up to this; one reported later starts at [`HOLD`] again. However fast addresses churn,
/// the watch reports at most one change per `MAX_HOLD`, and the peer links' own heartbeat still
/// catches a dead route inside it. On a fleet Mac (2026-11-27, 03:20-04:20Z) a churning address
/// had all 43 peer links probe 2-4 times a minute (86-185 checks a minute, the daemon at 50-260%
/// CPU).
pub const MAX_HOLD: Duration = Duration::from_secs(300);

/// Whether a settled burst changed the network: the usable addresses differ from the last ones
/// reported, or cannot be read (then every burst counts, as before this check). Reports are
/// damped ([`HOLD`], [`MAX_HOLD`]): an address that comes and goes inside a hold is no change.
#[derive(Debug)]
struct Seen {
    /// The addresses last reported (or read when the watch started).
    last: Option<Usable>,
    /// The hold the next report starts.
    hold: Duration,
    /// No change is reported before this; None before the first report.
    quiet_until: Option<Instant>,
    /// A change seen inside the hold, decided when it ends.
    held: bool,
}

impl Seen {
    fn new(last: Option<Usable>) -> Self {
        Self { last, hold: HOLD, quiet_until: None, held: false }
    }

    fn differs(&self, now: &Option<Usable>) -> bool {
        now.is_none() || *now != self.last
    }

    /// A burst settled at `at` with `now` read. True: report a change now.
    fn settled(&mut self, at: Instant, now: Option<Usable>) -> bool {
        if !self.differs(&now) {
            // Back to the addresses last reported: a held change undid itself.
            self.held = false;
            return false;
        }
        if self.quiet_until.is_some_and(|until| at < until) {
            self.held = true;
            return false;
        }
        self.report(at, now);
        true
    }

    /// When the watch must wake to decide a held change.
    fn deadline(&self) -> Option<Instant> {
        if self.held { self.quiet_until } else { None }
    }

    /// The hold ended at `at` with `now` read. True: report a change now.
    fn hold_ended(&mut self, at: Instant, now: Option<Usable>) -> bool {
        self.held = false;
        if !self.differs(&now) {
            return false;
        }
        self.report(at, now);
        true
    }

    fn report(&mut self, at: Instant, now: Option<Usable>) {
        if let Some(until) = self.quiet_until {
            self.hold = if at.saturating_duration_since(until) < MAX_HOLD {
                (self.hold * 2).min(MAX_HOLD)
            } else {
                HOLD
            };
        }
        self.quiet_until = Some(at + self.hold);
        self.last = now;
        self.held = false;
    }
}

/// How long the watch waits with no burst open: for ever (`poll`'s -1). Only a routing message
/// or its owner's end wakes it.
const IDLE_WAIT: Option<Duration> = None;

/// What the watch loop waits on, and the clock it reads after each wait: the kernel's sockets in
/// production ([`Kernel`]), a script in tests.
trait Source {
    /// One message, none within `wait` (None: no timeout), a wake, or the end.
    fn read(&mut self, buf: &mut [u8], wait: Option<Duration>) -> Read;
    /// The time this computer has slept since it booted ([`sleep::asleep`]).
    fn asleep(&mut self) -> Option<Duration>;
}

/// The kernel's sockets and the owner's wake pipe, with the real clocks.
struct Kernel {
    socket: imp::Socket,
    ended: Ended,
}

impl Source for Kernel {
    fn read(&mut self, buf: &mut [u8], wait: Option<Duration>) -> Read {
        imp::read(&self.socket, &self.ended, buf, wait)
    }

    fn asleep(&mut self) -> Option<Duration> {
        sleep::asleep()
    }
}

/// Reads `socket` until `ended` hangs up (the owner dropped) or the socket fails ([`run`]).
fn run_until(
    socket: imp::Socket,
    ended: Ended,
    usable: impl FnMut() -> Option<Usable>,
    changed: impl FnMut(),
    woke_idle: impl FnMut(),
) {
    run(Kernel { socket, ended }, usable, changed, woke_idle);
}

/// Reads `source` until it ends or fails: each burst of changes is settled [`SETTLE`] after its
/// first message, and `changed` is called when `usable` (read then) is not what was last
/// reported, at once or when the hold ends ([`Seen`]). Only address and interface messages open
/// a burst ([`imp::is_change`]): a route lookup miss (Linux; macOS reads only network events) or
/// a cloned route wakes the thread for one read and nothing else. A sleep seen when the thread
/// wakes ([`sleep::Sleep`]) or the Linux wake clock calls `changed` at once, once for both. With
/// no burst open and nothing held it waits with no timeout; `woke_idle` is called for each wait
/// that ends with nothing to read and nothing to decide (tests count them).
fn run(
    mut source: impl Source,
    mut usable: impl FnMut() -> Option<Usable>,
    mut changed: impl FnMut(),
    mut woke_idle: impl FnMut(),
) {
    let mut sleep = sleep::Sleep::new(source.asleep());
    let mut seen = Seen::new(usable());
    let mut first: Option<Instant> = None;
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let due = [first.map(|at| at + SETTLE), seen.deadline()].into_iter().flatten().min();
        let wait = due
            .map(|due| due.saturating_duration_since(Instant::now()).max(Duration::from_millis(1)));
        let mut woke = false;
        match source.read(&mut buf, wait.or(IDLE_WAIT)) {
            Read::Message(n) => {
                if first.is_none() && imp::is_change(buf.get(..n).unwrap_or_default()) {
                    first = Some(Instant::now());
                }
            }
            Read::Wake => woke = true,
            Read::Quiet => {
                if due.is_none() {
                    woke_idle();
                }
            }
            Read::Ended | Read::Failed => return,
        }
        // Every look moves the sleep baseline, so a sleep the wake clock reported is not
        // reported again by the next message.
        if sleep.slept(source.asleep()) || woke {
            changed();
        }
        let now = Instant::now();
        if first.is_some_and(|at| now >= at + SETTLE) {
            first = None;
            if seen.settled(now, usable()) {
                changed();
            }
        }
        if seen.deadline().is_some_and(|until| now >= until) && seen.hold_ended(now, usable()) {
            changed();
        }
    }
}

/// This computer's usable addresses now ([`Usable`]), read with `getifaddrs` (no process, no
/// socket); None when the list cannot be read.
#[cfg(unix)]
pub fn usable() -> Option<Usable> {
    use std::net::{Ipv4Addr, Ipv6Addr};
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: `list` is a valid out pointer; freed below.
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        return None;
    }
    let wanted = (libc::IFF_UP | libc::IFF_RUNNING) as libc::c_uint;
    let mut out = Usable::new();
    let mut at = list;
    while !at.is_null() {
        // SAFETY: a non-null node of the list getifaddrs returned.
        let entry = unsafe { &*at };
        at = entry.ifa_next;
        let flags = entry.ifa_flags;
        if entry.ifa_addr.is_null()
            || flags & wanted != wanted
            || flags & libc::IFF_LOOPBACK as libc::c_uint != 0
        {
            continue;
        }
        // SAFETY: ifa_addr is non-null and points to a sockaddr whose family tells its type.
        let family = i32::from(unsafe { (*entry.ifa_addr).sa_family });
        let ip = if family == libc::AF_INET {
            // SAFETY: an AF_INET address is a sockaddr_in.
            let sin = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in>() };
            let v4 = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
            if v4.is_link_local() {
                continue;
            }
            IpAddr::V4(v4)
        } else if family == libc::AF_INET6 {
            // SAFETY: an AF_INET6 address is a sockaddr_in6.
            let sin6 = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in6>() };
            let v6 = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            if v6.is_unicast_link_local() {
                continue;
            }
            IpAddr::V6(v6)
        } else {
            continue;
        };
        // SAFETY: ifa_name is a NUL-terminated name getifaddrs filled.
        let name = unsafe { std::ffi::CStr::from_ptr(entry.ifa_name) };
        out.insert((name.to_string_lossy().into_owned(), ip));
    }
    // SAFETY: the list getifaddrs returned, freed once.
    unsafe { libc::freeifaddrs(list) };
    Some(out)
}

#[cfg(not(unix))]
pub fn usable() -> Option<Usable> {
    None
}

enum Read {
    Message(usize),
    /// The computer woke from sleep, or its clock was set (Linux: a cancel-on-set timer on the
    /// realtime clock, which the kernel fires on resume): a change whatever the addresses are,
    /// since every connection may have died while it slept. Any other system sees a wake by its
    /// clocks only ([`sleep`]).
    Wake,
    Quiet,
    /// The owner's wake pipe hung up: the last `NetworkWatch` dropped.
    Ended,
    Failed,
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
mod imp {
    use super::Read;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::time::Duration;

    /// The kernel sockets the watch waits on: one on Linux, one per event subclass on macOS.
    /// Linux adds a wake clock ([`open_wake_clock`]); `None` elsewhere or when it cannot open.
    pub struct Socket(pub Vec<OwnedFd>, pub Option<OwnedFd>);

    /// macOS: the kernel's network events (`PF_SYSTEM`, the source configd watches addresses
    /// with), filtered in the kernel to the subclasses that can be a change ([`subclasses`]), one
    /// socket each: a kernel filter takes one subclass, and the whole network class also carries
    /// IPv6 router advertisements, link quality and the rest, which woke the watch for nothing. Not the routing socket: it hands
    /// every listener each route message of the machine, a failed lookup (`RTM_MISS`, 1.4 a
    /// second on an idle Mac) or any process's route query, so an idle daemon's watch woke for
    /// each (daemon_idle on the fleet, 2026-11-29: this thread ran in all 6 idle windows).
    #[cfg(target_os = "macos")]
    pub fn open() -> Option<Socket> {
        let fds: Option<Vec<OwnedFd>> = subclasses().into_iter().map(open_subclass).collect();
        fds.map(|fds| Socket(fds, None))
    }

    /// One kernel event socket that the kernel filters to `subclass` of the network class.
    #[cfg(target_os = "macos")]
    fn open_subclass(subclass: u32) -> Option<OwnedFd> {
        /// `struct kev_request` (`sys/kern_event.h`).
        #[repr(C)]
        struct KevRequest {
            vendor_code: u32,
            kev_class: u32,
            kev_subclass: u32,
        }
        /// `_IOW('e', 2, struct kev_request)`.
        const SIOCSKEVFILT: libc::c_ulong = 0x800c_6502;
        // SAFETY: plain socket(2); the fd is owned below.
        let fd = unsafe { libc::socket(libc::PF_SYSTEM, libc::SOCK_RAW, libc::SYSPROTO_EVENT) };
        if fd < 0 {
            return None;
        }
        // SAFETY: a valid fd this function just opened and nothing else owns.
        let socket = unsafe { OwnedFd::from_raw_fd(fd) };
        // No ssh this process starts inherits it.
        // SAFETY: fcntl(2) on an owned, open fd.
        unsafe { libc::fcntl(socket.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
        let filter = KevRequest {
            vendor_code: KEV_VENDOR_APPLE,
            kev_class: KEV_NETWORK_CLASS,
            kev_subclass: subclass,
        };
        // SAFETY: SIOCSKEVFILT reads one kev_request.
        let set = unsafe { libc::ioctl(socket.as_raw_fd(), SIOCSKEVFILT, &filter) };
        (set == 0).then_some(socket)
    }

    /// The kernel event subclasses the watch's sockets are filtered to (0: the whole class).
    #[cfg(target_os = "macos")]
    pub fn subclasses() -> Vec<u32> {
        vec![super::KEV_INET_SUBCLASS, super::KEV_DL_SUBCLASS, super::KEV_INET6_SUBCLASS]
    }

    impl Socket {
        /// The kernel sockets the watch waits on.
        #[cfg(all(test, target_os = "macos"))]
        pub fn fds(&self) -> Vec<&OwnedFd> {
            self.0.iter().collect()
        }
    }

    #[cfg(target_os = "macos")]
    const KEV_VENDOR_APPLE: u32 = 1;
    #[cfg(target_os = "macos")]
    const KEV_NETWORK_CLASS: u32 = 1;

    #[cfg(target_os = "linux")]
    pub fn open() -> Option<Socket> {
        // SAFETY: plain socket(2); the fd is owned below.
        let fd = unsafe {
            libc::socket(libc::AF_NETLINK, libc::SOCK_RAW | libc::SOCK_CLOEXEC, libc::NETLINK_ROUTE)
        };
        if fd < 0 {
            return None;
        }
        // SAFETY: a valid fd this function just opened and nothing else owns.
        let socket = unsafe { OwnedFd::from_raw_fd(fd) };
        // SAFETY: a zeroed sockaddr_nl is valid; the fields set are plain integers.
        let mut addr: libc::sockaddr_nl = unsafe { std::mem::zeroed() };
        addr.nl_family = libc::AF_NETLINK as libc::sa_family_t;
        addr.nl_groups =
            (libc::RTMGRP_LINK | libc::RTMGRP_IPV4_IFADDR | libc::RTMGRP_IPV6_IFADDR) as u32;
        // SAFETY: `addr` is a sockaddr_nl of the size given.
        let bound = unsafe {
            libc::bind(
                socket.as_raw_fd(),
                (&addr as *const libc::sockaddr_nl).cast(),
                size_of::<libc::sockaddr_nl>() as libc::socklen_t,
            )
        };
        (bound == 0).then(|| Socket(vec![socket], open_wake_clock()))
    }

    /// A timer on the realtime clock that never expires but is cancelled whenever the clock is
    /// set: the kernel sets it on resume from suspend (`timerfd_resume`), as for a manual
    /// `settimeofday`. Its fd is readable then ([`super::Read::Wake`]). No polling.
    #[cfg(target_os = "linux")]
    fn open_wake_clock() -> Option<OwnedFd> {
        // SAFETY: plain timerfd_create(2); the fd is owned below.
        let fd = unsafe {
            libc::timerfd_create(libc::CLOCK_REALTIME, libc::TFD_CLOEXEC | libc::TFD_NONBLOCK)
        };
        if fd < 0 {
            return None;
        }
        // SAFETY: a valid fd this function just opened and nothing else owns.
        let clock = unsafe { OwnedFd::from_raw_fd(fd) };
        arm_wake_clock(&clock).then_some(clock)
    }

    /// Arms (or re-arms, after a set) the wake clock: an absolute expiry at the clock's end.
    #[cfg(target_os = "linux")]
    fn arm_wake_clock(clock: &OwnedFd) -> bool {
        let spec = libc::itimerspec {
            it_interval: libc::timespec { tv_sec: 0, tv_nsec: 0 },
            it_value: libc::timespec { tv_sec: libc::time_t::MAX, tv_nsec: 0 },
        };
        // SAFETY: a valid timerfd and an itimerspec that lives through the call.
        unsafe {
            libc::timerfd_settime(
                clock.as_raw_fd(),
                libc::TFD_TIMER_ABSTIME | libc::TFD_TIMER_CANCEL_ON_SET,
                &spec,
                std::ptr::null_mut(),
            ) == 0
        }
    }

    /// One message, none within `wait` (None: no timeout), or the owner's end.
    pub fn read(
        socket: &Socket,
        ended: &super::Ended,
        buf: &mut [u8],
        wait: Option<Duration>,
    ) -> Read {
        // The owner's pipe first, then the wake clock, then each kernel socket.
        let clock = socket.1.as_ref().map(AsRawFd::as_raw_fd);
        let mut polls: Vec<libc::pollfd> = std::iter::once(ended.0.as_raw_fd())
            .chain(clock)
            .chain(socket.0.iter().map(AsRawFd::as_raw_fd))
            .map(|fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 })
            .collect();
        let ms = wait.map_or(-1, |wait| wait.as_millis().clamp(1, i32::MAX as u128) as i32);
        // SAFETY: `polls.len()` valid pollfds.
        let ready = unsafe { libc::poll(polls.as_mut_ptr(), polls.len() as libc::nfds_t, ms) };
        if ready == 0 {
            return Read::Quiet;
        }
        if ready < 0 {
            return match std::io::Error::last_os_error().kind() {
                std::io::ErrorKind::Interrupted => Read::Quiet,
                _ => Read::Failed,
            };
        }
        let Some((pipe, sockets)) = polls.split_first() else {
            return Read::Failed;
        };
        // Nothing is ever written to the pipe: any event on it is the write end closing.
        if pipe.revents != 0 {
            return Read::Ended;
        }
        let (clock_poll, sockets) = match clock {
            Some(_) => match sockets.split_first() {
                Some((clock_poll, sockets)) => (Some(clock_poll), sockets),
                None => return Read::Failed,
            },
            None => (None, sockets),
        };
        if clock_poll.is_some_and(|poll| poll.revents != 0) {
            #[cfg(target_os = "linux")]
            if let Some(clock) = socket.1.as_ref() {
                let mut expirations = [0_u8; 8];
                // SAFETY: reads at most 8 bytes into `expirations`. A set clock answers
                // ECANCELED; either way the timer is armed again below.
                let _ = unsafe {
                    libc::read(
                        clock.as_raw_fd(),
                        expirations.as_mut_ptr().cast(),
                        expirations.len(),
                    )
                };
                if !arm_wake_clock(clock) {
                    return Read::Failed;
                }
            }
            return Read::Wake;
        }
        let Some(ready) = sockets.iter().find(|poll| poll.revents & libc::POLLIN != 0) else {
            return if sockets.iter().all(|poll| poll.revents == 0) {
                Read::Quiet
            } else {
                Read::Failed
            };
        };
        let fd = ready.fd;
        // SAFETY: `buf` is valid for `buf.len()` bytes.
        let n = unsafe { libc::recv(fd, buf.as_mut_ptr().cast(), buf.len(), 0) };
        if n > 0 {
            return Read::Message(n as usize);
        }
        if n == 0 {
            return Read::Failed;
        }
        let error = std::io::Error::last_os_error();
        match error.kind() {
            std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock => Read::Quiet,
            // A burst larger than the socket buffer: something changed.
            _ if error.raw_os_error() == Some(libc::ENOBUFS) => Read::Message(0),
            _ => Read::Failed,
        }
    }

    /// Whether a message says the network changed: an address added or removed, or an
    /// interface's state. Linux: a netlink message's type (route additions are left out). macOS:
    /// a kernel network event's subclass and code ([`is_change_event`]). An overflow (no message)
    /// counts.
    pub fn is_change(message: &[u8]) -> bool {
        if message.is_empty() {
            return true;
        }
        #[cfg(target_os = "macos")]
        {
            // `struct kern_event_msg`: u32 total_size, vendor_code, kev_class, kev_subclass, id,
            // event_code.
            let word = |at: usize| {
                message
                    .get(at..at + 4)
                    .and_then(|b| <[u8; 4]>::try_from(b).ok())
                    .map_or(0, u32::from_ne_bytes)
            };
            super::is_change_event(word(12), word(20))
        }
        #[cfg(not(target_os = "macos"))]
        {
            // `nlmsghdr`'s `nlmsg_type`: a u16 at byte 4, after a u32 length.
            let kind = message
                .get(4..6)
                .and_then(|b| <[u8; 2]>::try_from(b).ok())
                .map_or(0, u16::from_ne_bytes);
            super::is_change_type(kind)
        }
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod imp {
    use super::Read;
    use std::time::Duration;

    pub struct Socket;

    pub fn open() -> Option<Socket> {
        None
    }

    pub fn read(_: &Socket, _: &super::Ended, _: &mut [u8], _: Option<Duration>) -> Read {
        Read::Failed
    }

    pub fn is_change(_: &[u8]) -> bool {
        false
    }
}

/// `KEV_INET_SUBCLASS` (`net/net_kev.h`): IPv4 addresses.
#[cfg(target_os = "macos")]
const KEV_INET_SUBCLASS: u32 = 1;
/// `KEV_DL_SUBCLASS`: interfaces and links.
#[cfg(target_os = "macos")]
const KEV_DL_SUBCLASS: u32 = 2;
/// `KEV_INET6_SUBCLASS`: IPv6 addresses.
#[cfg(target_os = "macos")]
const KEV_INET6_SUBCLASS: u32 = 6;

/// A kernel network event (`net/net_kev.h`) that can change the usable addresses: an IPv4 or
/// IPv6 address added, changed or removed, or an interface's flags, link or presence. Link
/// quality, AWDL peers, ARP results and the rest are no change of network.
#[cfg(target_os = "macos")]
fn is_change_event(subclass: u32, code: u32) -> bool {
    match subclass {
        // NEW_ADDR, CHANGED_ADDR, ADDR_DELETED, SIFNETMASK.
        KEV_INET_SUBCLASS => matches!(code, 1..=3 | 6),
        // NEW_USER_ADDR, CHANGED_ADDR, ADDR_DELETED, NEW_LL_ADDR, NEW_RTADV_ADDR.
        KEV_INET6_SUBCLASS => matches!(code, 1..=5),
        // SIFFLAGS, IF_ATTACHED, IF_DETACHED, LINK_OFF, LINK_ON, LINK_ADDRESS_CHANGED.
        KEV_DL_SUBCLASS => matches!(code, 1 | 9 | 11 | 12 | 13 | 16),
        _ => false,
    }
}

#[cfg(target_os = "linux")]
fn is_change_type(kind: u16) -> bool {
    [libc::RTM_NEWADDR, libc::RTM_DELADDR, libc::RTM_NEWLINK, libc::RTM_DELLINK].contains(&kind)
}

// Every test here drives the Linux netlink watch.
#[cfg(test)]
#[cfg(target_os = "linux")]
#[path = "tests.rs"]
mod tests;

// The macOS watch: it wakes for network changes only.
#[cfg(test)]
#[cfg(target_os = "macos")]
#[path = "macos_tests.rs"]
mod macos_tests;

/// What the watch loop decides of a sleep seen when its thread wakes, on a scripted source.
#[cfg(test)]
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[path = "wake_tests.rs"]
mod wake_tests;

/// Runs on every platform: what the watch decides of a settled burst.
#[cfg(test)]
#[path = "seen_tests.rs"]
mod seen_tests;
