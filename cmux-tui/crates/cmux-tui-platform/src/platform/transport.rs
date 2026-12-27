//! The local control socket transport (moved out of platform.rs, behavior
//! unchanged).

use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::path::Path;
use std::time::Duration;

pub trait Stream: Read + Write + Send + Sync {
    fn try_clone_box(&self) -> io::Result<Box<dyn Stream>>;
    fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()>;
    fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()>;
    fn shutdown(&self, how: Shutdown) -> io::Result<()>;
    /// `token:<pid>.<pid version>` of the process at the other end of a
    /// local socket (request origin peer key); `None` where unknown.
    fn peer_process_key(&self) -> Option<String> {
        None
    }
    /// The peer's audit token (macOS Unix sockets only; P8 3b-2, prover A
    /// of `verified_app`). `None` elsewhere.
    fn peer_token(&self) -> Option<cmux_link::app_caller::PeerToken> {
        None
    }
    /// The client closed its end: a non-blocking poll reports a hang-up (on
    /// macOS also a client that shut down only its writing half). `false`
    /// where it cannot be told.
    fn peer_closed(&self) -> bool {
        false
    }
    /// The client is gone: it closed its whole end, so it reads nothing this
    /// side writes. One poll for writing that never blocks: a hang-up there
    /// says this side cannot send any more. A client that shut down only its
    /// writing half still reads its replies and is not gone, which
    /// [`Stream::peer_closed`] cannot tell on macOS. `false` where it cannot
    /// be told.
    fn peer_gone(&self) -> bool {
        false
    }
    /// Waits until a read will not block: data, the end or an error is
    /// waiting. The socket's read timeout still bounds the wait, which then
    /// fails as the read would (`WouldBlock`). The default does not wait.
    /// The daemon's line reader calls it before every read (server
    /// line_connection.rs, `LineSocket`), with the one `waiter` it owns.
    fn wait_readable(&self, waiter: &mut ReadWaiter) -> io::Result<()> {
        let _ = waiter;
        Ok(())
    }
    /// The socket's own descriptor, for a connection handed to another
    /// process (`server/takeover.rs`); `None` where it has none to pass.
    #[cfg(unix)]
    fn raw_fd(&self) -> Option<std::os::fd::RawFd> {
        None
    }
}

/// What one reader keeps between its waits in [`Stream::wait_readable`]. On
/// macOS: a kqueue that holds the socket's read filter, made at the first
/// wait and closed when the waiter drops (a kqueue is not inherited by a
/// forked child). With 10 clients at once a wait in kevent() cost about
/// 18 us less than one in poll() for each request and reply (opt-tools
/// probes/read_fill_cost.rs); both saw every half-close
/// (probes/shutdown_wake.rs). Elsewhere it holds nothing and the wait polls.
#[derive(Default)]
pub struct ReadWaiter {
    /// The kqueue and the descriptor whose read filter it holds.
    #[cfg(target_os = "macos")]
    queue: Option<(std::os::fd::OwnedFd, std::os::fd::RawFd)>,
}

impl ReadWaiter {
    pub fn new() -> Self {
        Self::default()
    }
}

pub struct Listener {
    inner: imp::Listener,
}

pub fn listen(path: &Path) -> io::Result<Listener> {
    imp::listen(path).map(|inner| Listener { inner })
}

pub fn connect(path: &Path) -> io::Result<Box<dyn Stream>> {
    cmux_unix_socket::selected_machine::check(path)?;
    imp::connect(path)
}

/// The kernel send buffer of each client the daemon accepts, on macOS
/// (CMUX-571). A macOS Unix stream socket's send buffer defaults to 8 KiB,
/// and there the sender's buffer alone bounds what one write may queue (a
/// larger receive buffer at the client changes nothing). Every attach
/// `output` line (up to 1 MiB at a flood) then left in 8 KiB writes, each
/// waiting for the app's reader to wake and drain it: the daemon sat blocked
/// in `writev` with no process near one core, and a 200 MB burst ran at
/// 65-73 MB/s. 256 KiB is the app reader's read size (LineTransport) and the
/// terminal host's own send buffer (`CLIENT_SEND_BUFFER_BYTES`); the kernel
/// holds it only while a client lags. Linux keeps its default (about 208 KiB).
pub const CLIENT_SEND_BUFFER_BYTES: i32 = 256 * 1024;

/// Overrides [`CLIENT_SEND_BUFFER_BYTES`]: bytes, `0` for the OS default (the
/// old behavior, a bench's base arm). The app passes it on from
/// `CMUX_NEXT_TUI_CLIENT_SEND_BUFFER` (DaemonDiagnosticKnobs).
pub const CLIENT_SEND_BUFFER_ENV: &str = "CMUX_TUI_CLIENT_SEND_BUFFER";

/// The send buffer for `value` of [`CLIENT_SEND_BUFFER_ENV`]: the default when
/// it is unset or not a number of bytes, else that size (`0`: the OS default),
/// at most 8 MiB (macOS `kern.ipc.maxsockbuf`).
pub fn client_send_buffer_from(value: Option<&str>) -> i32 {
    match value.map(str::trim).and_then(|v| v.parse::<i32>().ok()) {
        Some(bytes) if (0..=8 << 20).contains(&bytes) => bytes,
        _ => CLIENT_SEND_BUFFER_BYTES,
    }
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn client_send_buffer_bytes() -> i32 {
    static BYTES: std::sync::OnceLock<i32> = std::sync::OnceLock::new();
    *BYTES.get_or_init(|| {
        client_send_buffer_from(std::env::var(CLIENT_SEND_BUFFER_ENV).ok().as_deref())
    })
}

/// Connect and refuse a listener that runs as another user before the
/// caller writes anything. Windows sockets report no listener credentials:
/// there the socket file must be owned by our token user
/// (cmux-sdk local_socket).
pub fn connect_same_user(path: &Path) -> io::Result<Box<dyn Stream>> {
    cmux_unix_socket::selected_machine::check(path)?;
    imp::connect_same_user(path)
}

/// A listener serves its owner and root. Root can already open any
/// socket file, so refusing it would only get in the way of an admin.
#[cfg(unix)]
pub(crate) fn peer_may_connect(peer_uid: u32, owner_uid: u32) -> bool {
    peer_uid == owner_uid || peer_uid == 0
}

impl Listener {
    pub fn accept(&self) -> io::Result<Box<dyn Stream>> {
        self.inner.accept()
    }

    /// A second descriptor of this listening socket, to hand to the owner
    /// that takes the session over (`server/takeover.rs`).
    #[cfg(unix)]
    pub fn try_clone_fd(&self) -> io::Result<std::os::fd::OwnedFd> {
        self.inner.try_clone_fd()
    }

    /// The listening socket a former owner handed over.
    #[cfg(unix)]
    pub fn from_fd(fd: std::os::fd::OwnedFd) -> Self {
        Self { inner: imp::Listener::from_fd(fd) }
    }
}

/// A connection a former owner accepted and handed over, checked as an
/// accepted one is.
#[cfg(unix)]
pub fn stream_from_fd(fd: std::os::fd::OwnedFd) -> io::Result<Box<dyn Stream>> {
    imp::accepted(std::os::unix::net::UnixStream::from(fd))
}

#[cfg(unix)]
mod imp {
    use std::io;
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::Path;
    use std::time::{Duration, Instant};

    use super::{ReadWaiter, Stream};

    /// When a read of `stream` with its read timeout must give up.
    fn read_deadline(stream: &UnixStream) -> io::Result<Option<Instant>> {
        Ok(stream.read_timeout()?.map(|timeout| Instant::now() + timeout))
    }

    /// Waits until a read of `stream` will not block, for at most its read
    /// timeout (then `WouldBlock`, as the read would fail). On macOS 26 and
    /// 27 a thread blocked in recv() can miss the wake of the peer's shutdown
    /// (the daemon line reader with 8 clients at once: 1 in 7,000 to 1 in
    /// 17,000); one waiting in kevent() or poll() saw every one (opt-tools
    /// probes/shutdown_wake.rs).
    /// Every event returns (data, the end, an error): the read then takes the
    /// waiting bytes, the end or the error, so bytes sent before a hang-up
    /// are still read. EINTR waits again for the time left.
    #[cfg(target_os = "macos")]
    fn wait_readable(stream: &UnixStream, waiter: &mut ReadWaiter) -> io::Result<()> {
        let deadline = read_deadline(stream)?;
        let queue = waiter.queue_for(std::os::fd::AsRawFd::as_raw_fd(stream))?;
        loop {
            let left = deadline.map(|deadline| {
                let left = deadline.saturating_duration_since(Instant::now());
                libc::timespec {
                    tv_sec: libc::time_t::try_from(left.as_secs()).unwrap_or(libc::time_t::MAX),
                    tv_nsec: libc::c_long::from(left.subsec_nanos()),
                }
            });
            let timeout = left.as_ref().map_or(std::ptr::null(), |left| left as *const _);
            // SAFETY: an all-zero kevent is a valid value of this plain C
            // struct; it is only written by the call below.
            let mut event: libc::kevent = unsafe { std::mem::zeroed() };
            // SAFETY: `queue` is the waiter's open kqueue; one event slot
            // owned by this frame; `timeout` is null or points at `left`,
            // which lives across the call.
            let ready = unsafe { libc::kevent(queue, std::ptr::null(), 0, &mut event, 1, timeout) };
            if ready > 0 {
                return Ok(());
            }
            if ready == 0 {
                return Err(io::ErrorKind::WouldBlock.into());
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }

    #[cfg(target_os = "macos")]
    impl ReadWaiter {
        /// The kqueue that holds `fd`'s read filter (level-triggered: it
        /// reports while bytes, the end or an error wait). Made at the first
        /// wait; a waiter moved to another descriptor gets a new one.
        fn queue_for(&mut self, fd: std::os::fd::RawFd) -> io::Result<std::os::fd::RawFd> {
            use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
            if let Some((queue, watched)) = &self.queue
                && *watched == fd
            {
                return Ok(queue.as_raw_fd());
            }
            self.queue = None;
            // SAFETY: kqueue() has no preconditions.
            let raw = unsafe { libc::kqueue() };
            if raw < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: `raw` is a new descriptor nothing else owns.
            let queue = unsafe { OwnedFd::from_raw_fd(raw) };
            // SAFETY: an all-zero kevent is a valid value of this plain C
            // struct; the fields that matter are set next.
            let mut change: libc::kevent = unsafe { std::mem::zeroed() };
            change.ident = fd as libc::uintptr_t;
            change.filter = libc::EVFILT_READ;
            change.flags = libc::EV_ADD;
            // SAFETY: one change for an open descriptor, no event list.
            let added =
                unsafe { libc::kevent(raw, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
            if added < 0 {
                return Err(io::Error::last_os_error());
            }
            self.queue = Some((queue, fd));
            Ok(raw)
        }
    }

    /// The same wait in poll() where there is no kqueue.
    #[cfg(not(target_os = "macos"))]
    fn wait_readable(stream: &UnixStream, _waiter: &mut ReadWaiter) -> io::Result<()> {
        let deadline = read_deadline(stream)?;
        let mut poll = libc::pollfd {
            fd: std::os::fd::AsRawFd::as_raw_fd(stream),
            events: libc::POLLIN,
            revents: 0,
        };
        loop {
            let timeout_ms = match deadline {
                None => -1,
                Some(deadline) => {
                    let left = deadline.saturating_duration_since(Instant::now());
                    // Rounded up: a 0 ms poll for the last 0.4 ms would spin.
                    libc::c_int::try_from(left.as_micros().div_ceil(1000))
                        .unwrap_or(libc::c_int::MAX)
                }
            };
            poll.revents = 0;
            // SAFETY: one pollfd for a descriptor `stream` owns while it is
            // borrowed here.
            let ready = unsafe { libc::poll(&mut poll, 1, timeout_ms) };
            if ready > 0 {
                return Ok(());
            }
            if ready == 0 {
                return Err(io::ErrorKind::WouldBlock.into());
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }

    pub(super) struct Listener {
        inner: UnixListener,
    }

    pub(super) fn listen(path: &Path) -> io::Result<Listener> {
        cmux_unix_socket::bind(path).map(|inner| Listener { inner })
    }

    pub(super) fn connect(path: &Path) -> io::Result<Box<dyn Stream>> {
        Ok(Box::new(cmux_unix_socket::connect(path)?))
    }

    pub(super) fn connect_same_user(path: &Path) -> io::Result<Box<dyn Stream>> {
        let stream = cmux_unix_socket::connect(path)?;
        crate::platform::require_unix_peer_uid(&stream, crate::platform::effective_uid())?;
        Ok(Box::new(stream))
    }

    impl Listener {
        pub(super) fn accept(&self) -> io::Result<Box<dyn Stream>> {
            let (stream, _) = self.inner.accept()?;
            accepted(stream)
        }

        pub(super) fn try_clone_fd(&self) -> io::Result<std::os::fd::OwnedFd> {
            Ok(self.inner.try_clone()?.into())
        }

        pub(super) fn from_fd(fd: std::os::fd::OwnedFd) -> Self {
            Self { inner: UnixListener::from(fd) }
        }
    }

    /// An accepted connection: refused unless its peer may connect.
    pub(super) fn accepted(stream: UnixStream) -> io::Result<Box<dyn Stream>> {
        let peer_uid = crate::platform::unix_peer_uid(&stream)?;
        if !super::peer_may_connect(peer_uid, crate::platform::effective_uid()) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("refused a socket client running as uid {peer_uid}"),
            ));
        }
        #[cfg(target_os = "macos")]
        size_send_buffer(&stream, super::client_send_buffer_bytes());
        Ok(Box::new(stream))
    }

    /// Sizes an accepted client's kernel send buffer. Best effort: a socket
    /// that refuses keeps its default, which only costs more writes. `0`
    /// leaves the default.
    #[cfg(target_os = "macos")]
    fn size_send_buffer(stream: &UnixStream, bytes: libc::c_int) {
        if bytes <= 0 {
            return;
        }
        // SAFETY: the descriptor is `stream`'s open socket for this call, and
        // setsockopt reads one c_int from a live local of the given length.
        unsafe {
            libc::setsockopt(
                std::os::fd::AsRawFd::as_raw_fd(stream),
                libc::SOL_SOCKET,
                libc::SO_SNDBUF,
                (&raw const bytes).cast(),
                size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
    }

    impl Stream for UnixStream {
        fn try_clone_box(&self) -> io::Result<Box<dyn Stream>> {
            Ok(Box::new(self.try_clone()?))
        }

        fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            UnixStream::set_read_timeout(self, timeout)
        }

        fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            UnixStream::set_write_timeout(self, timeout)
        }

        fn shutdown(&self, how: std::net::Shutdown) -> io::Result<()> {
            UnixStream::shutdown(self, how)
        }

        fn peer_process_key(&self) -> Option<String> {
            crate::platform::peer_process::key(std::os::fd::AsRawFd::as_raw_fd(self))
        }

        fn peer_token(&self) -> Option<cmux_link::app_caller::PeerToken> {
            cmux_link::app_caller::peer_token(std::os::fd::AsRawFd::as_raw_fd(self))
        }

        fn peer_closed(&self) -> bool {
            hung_up(self, libc::POLLIN)
        }

        fn peer_gone(&self) -> bool {
            hung_up(self, libc::POLLOUT)
        }

        fn wait_readable(&self, waiter: &mut ReadWaiter) -> io::Result<()> {
            wait_readable(self, waiter)
        }

        fn raw_fd(&self) -> Option<std::os::fd::RawFd> {
            Some(std::os::fd::AsRawFd::as_raw_fd(self))
        }
    }

    /// Whether a poll of `stream` for `events` that never blocks reports a
    /// hang-up or an error.
    fn hung_up(stream: &UnixStream, events: libc::c_short) -> bool {
        let mut poll =
            libc::pollfd { fd: std::os::fd::AsRawFd::as_raw_fd(stream), events, revents: 0 };
        // SAFETY: one pollfd for a descriptor this stream owns; a zero
        // timeout never blocks.
        let ready = unsafe { libc::poll(&mut poll, 1, 0) };
        ready > 0 && poll.revents & (libc::POLLHUP | libc::POLLERR) != 0
    }
}

#[cfg(windows)]
mod imp {
    //! The shared local-socket transport (cmux-sdk local_socket): every peer is
    //! checked (our user, not sandboxed), the socket file is owned by our
    //! token user, and `connect_same_user` refuses a socket file another
    //! user owns. The runtime directory is made owner-only by
    //! `server::prepare_runtime_socket_directory`.
    use std::io;
    use std::path::Path;
    use std::time::Duration;

    use super::Stream;
    use uds_windows::UnixStream;

    pub(super) struct Listener {
        inner: cmux::local_socket::Listener,
    }

    pub(super) fn listen(path: &Path) -> io::Result<Listener> {
        cmux::local_socket::listen_explicit(path).map(|inner| Listener { inner })
    }

    pub(super) fn connect(path: &Path) -> io::Result<Box<dyn Stream>> {
        Ok(Box::new(cmux::local_socket::connect(path)?))
    }

    pub(super) fn connect_same_user(path: &Path) -> io::Result<Box<dyn Stream>> {
        Ok(Box::new(cmux::local_socket::connect_same_user(path)?))
    }

    impl Listener {
        pub(super) fn accept(&self) -> io::Result<Box<dyn Stream>> {
            Ok(Box::new(self.inner.accept()?))
        }
    }

    impl Stream for UnixStream {
        fn try_clone_box(&self) -> io::Result<Box<dyn Stream>> {
            Ok(Box::new(self.try_clone()?))
        }

        fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            UnixStream::set_read_timeout(self, timeout)
        }

        fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            UnixStream::set_write_timeout(self, timeout)
        }

        fn shutdown(&self, how: std::net::Shutdown) -> io::Result<()> {
            UnixStream::shutdown(self, how)
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod read_waiter_tests {
    use std::io::{Read, Write};
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixStream;
    use std::time::{Duration, Instant};

    use super::{ReadWaiter, Stream};

    fn queue(waiter: &ReadWaiter) -> Option<(i32, i32)> {
        waiter.queue.as_ref().map(|(queue, watched)| (queue.as_raw_fd(), *watched))
    }

    /// A reader keeps one kqueue for all its waits: no descriptor is made or
    /// added for each read.
    #[test]
    fn one_kqueue_serves_every_wait_of_a_reader() {
        let (ours, theirs) = UnixStream::pair().unwrap();
        let mut waiter = ReadWaiter::new();
        assert_eq!(queue(&waiter), None);
        let mut first = None;
        for round in 0..100u8 {
            (&theirs).write_all(&[round]).unwrap();
            Stream::wait_readable(&ours, &mut waiter).unwrap();
            let mut byte = [0];
            (&ours).read_exact(&mut byte).unwrap();
            assert_eq!(byte, [round]);
            let now = queue(&waiter).unwrap();
            assert_eq!(now.1, ours.as_raw_fd());
            assert_eq!(*first.get_or_insert(now), now);
        }
    }

    /// A waiter given another socket waits for that socket only: bytes on
    /// the first one do not end its wait.
    #[test]
    fn a_waiter_moved_to_another_socket_waits_for_that_socket() {
        let (first, first_peer) = UnixStream::pair().unwrap();
        let (second, second_peer) = UnixStream::pair().unwrap();
        let mut waiter = ReadWaiter::new();
        (&first_peer).write_all(b"x").unwrap();
        Stream::wait_readable(&first, &mut waiter).unwrap();

        second.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let started = Instant::now();
        let error = Stream::wait_readable(&second, &mut waiter).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::WouldBlock);
        assert!(started.elapsed() >= Duration::from_millis(100), "{:?}", started.elapsed());
        assert_eq!(queue(&waiter).unwrap().1, second.as_raw_fd());

        (&second_peer).write_all(b"y").unwrap();
        Stream::wait_readable(&second, &mut waiter).unwrap();
    }
}

#[cfg(test)]
mod client_send_buffer_tests {
    use super::{CLIENT_SEND_BUFFER_BYTES, client_send_buffer_from};

    #[test]
    fn the_override_is_bytes_and_zero_keeps_the_os_default() {
        assert_eq!(client_send_buffer_from(None), CLIENT_SEND_BUFFER_BYTES);
        assert_eq!(client_send_buffer_from(Some("0")), 0);
        assert_eq!(client_send_buffer_from(Some(" 1048576 ")), 1 << 20);
        for bad in ["", "big", "-1", "99999999999", "16777216"] {
            assert_eq!(client_send_buffer_from(Some(bad)), CLIENT_SEND_BUFFER_BYTES, "{bad:?}");
        }
    }
}

/// CMUX-571: an accepted client's socket queues a whole attach batch without
/// waiting for the client to read. With macOS's 8 KiB default a write blocked
/// after about 8 KiB.
#[cfg(all(test, target_os = "macos"))]
mod accepted_send_buffer_tests {
    use std::io::Write;
    use std::path::PathBuf;
    use std::time::Duration;

    #[test]
    fn an_accepted_client_takes_more_than_128_kib_before_a_write_blocks() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.subsec_nanos());
        let path = PathBuf::from(format!("/tmp/cmux-sndbuf-{}-{nanos}.sock", std::process::id()));
        let listener = super::listen(&path).expect("listen");
        let _client = super::connect(&path).expect("connect");
        let mut accepted = listener.accept().expect("accept");
        accepted.set_write_timeout(Some(Duration::from_millis(50))).expect("timeout");
        let chunk = [b'x'; 16 * 1024];
        let mut queued = 0usize;
        // The client never reads: each write lands in the kernel buffers until one times out.
        while queued < 1 << 20 {
            match accepted.write(&chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => queued += n,
            }
        }
        let _ = std::fs::remove_file(&path);
        assert!(queued > 128 * 1024, "queued {queued} bytes before a write blocked");
    }
}
