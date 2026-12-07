//! The holder's single-threaded event loop.
//!
//! `poll` set: listener, daemon link, pre-HELLO and superseded links, a SIGCHLD/SIGTERM
//! self-pipe, child start reports, PTY masters. Nothing waits: SPAWN forks, SPAWNED follows
//! the report. Detached, output fills a newest-bytes ring. Attached, nothing is lost: masters
//! read under [`UNSENT_HIGH_WATER`] unsent, [`wire::CREDIT_WINDOW`] past the ack; fast shells
//! block in their PTY. Pumps rotate fairly; small frames (echo) skip bulk. `poll` times out
//! only for a CLOSE grace, handshake deadline or idle exit.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::io;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, Ordering};
use std::time::{Duration, Instant, SystemTime};

use crate::ring::Ring;
use crate::wire::{self, Frame, In, Kind, Out};
use crate::{ExitStatus, Listed, SpawnRequest, pty};

/// Output kept per terminal for a daemon that reconnects.
pub const RING_BYTES: usize = 1 << 20;
/// Link queue cap; the rest waits in the rings.
const LINK_QUEUE_BYTES: usize = 1 << 20;
/// Largest DATA payload.
const DATA_CHUNK: usize = 256 * 1024;
/// Small frames jump bulk, unless their terminal has bulk queued.
const URGENT_FRAME_BYTES: usize = 4 * 1024;
/// Min per-pump link share per terminal.
const MIN_SHARE: usize = 16 * 1024;
/// Unsent ring bytes before reading a master stops; under [`RING_BYTES`], so none drop.
pub const UNSENT_HIGH_WATER: usize = 256 * 1024;
/// Per-master read per wakeup, against starvation.
const READ_PER_TURN: usize = 256 * 1024;
/// How long a new connection may take to authenticate.
const HANDSHAKE: Duration = Duration::from_secs(5);
/// Idle exit with no terminal or link; it keeps nothing.
pub const IDLE_EXIT: Duration = Duration::from_secs(30);
/// Poison pill (terminal-host-model-DESIGN.md section 3): strikes in [`STRIKE_WINDOW`]
/// drop the ring tail on restore.
const POISON_STRIKES: usize = 2;
const STRIKE_WINDOW: Duration = Duration::from_secs(10);

/// Old-link reads a takeover makes (`Holder::link_ended`) to drain a dead daemon's frames.
const LINK_END_READS: usize = 16;

/// Child exit ends the terminal once the master is drained, despite background jobs. Not
/// on Linux: its async flip buffer can hold last output; there EOF ends it.
const ENDS_ON_CHILD_EXIT: bool = !cfg!(target_os = "linux");

/// Error codes of [`Kind::Error`].
pub mod error_code {
    pub const UNKNOWN_KIND: u16 = 1;
    pub const BAD_TOKEN: u16 = 2;
    pub const NO_COMMON_VERSION: u16 = 3;
    pub const UNKNOWN_CHAN: u16 = 4;
    pub const BAD_PAYLOAD: u16 = 6;
    pub const SPAWN_FAILED: u16 = 8;
    pub const CHAN_IN_USE: u16 = 9;
    /// Another daemon authenticated and took this link's place.
    pub const SUPERSEDED: u16 = 10;
    /// Out of descriptors on [`crate::wire::STREAM_FAULT`]: ends the link. Passing descriptors
    /// costs none ([`Terminal::descriptors`]).
    pub const NO_DESCRIPTORS: u16 = 11;
}

struct Terminal {
    id: [u8; 16],
    /// Shared with each frame that passes it ([`Self::descriptors`]).
    master: Arc<OwnedFd>,
    pid: libc::pid_t,
    /// This holder started the child, so it reaps it and reads its status.
    own_child: bool,
    /// Child start unreported: nothing sent, not ended.
    starting: Option<Starting>,
    ring: Ring,
    status: Option<ExitStatus>,
    /// The master read end of file or EIO: every slave closed.
    eof: bool,
    exit_sent: bool,
    /// Next offset to send the attached daemon; `None` while not attached.
    sent: Option<u64>,
    /// A SPAWN's first offset or ADOPT's `resume`, until ATTACH, DETACH or link end: reading
    /// stops [`UNSENT_HIGH_WATER`] past it, so no byte drops before ATTACH's credit (SPAWN
    /// and ATTACH are two writes).
    held: Option<u64>,
    /// Offset the attached daemon acknowledged it parsed up to.
    acked: u64,
    /// CLOSE asked: forget once ended and EXIT sent.
    closing: bool,
    /// Input waiting for the PTY to accept it.
    input: VecDeque<u8>,
    /// SIGKILL the terminal's groups at this time (a CLOSE's grace).
    kill_at: Option<Instant>,
    /// VT replay of the screen at `prologue_base` (adoption or newest SNAPSHOT), sent before the
    /// ring on request. If older than the ring it still restores modes.
    prologue: Vec<u8>,
    prologue_base: u64,
    /// DETACH-less link ends while streaming (poison pill).
    strikes: Vec<Instant>,
}

/// Forked child yet to report ([`pty::Start`]).
struct Starting {
    start: pty::Start,
    /// Custody fds ([`Terminal::descriptors`]).
    custody: Vec<Arc<OwnedFd>>,
    /// SPAWN's link ([`Link::id`]); SPAWNED fds fit its version.
    link: u64,
}

/// Queued frame with fds shared with its terminal, open until it starts.
struct OutFrame {
    chan: u32,
    bytes: Vec<u8>,
    fds: Vec<Arc<OwnedFd>>,
    /// Bytes of it the socket already took.
    written: usize,
}

/// The authenticated daemon link.
struct Link {
    /// This link among every link the holder had (counting from 1).
    id: u64,
    stream: UnixStream,
    reader: wire::Reader,
    /// The daemon acknowledges what it parsed (wire version 2).
    credit: bool,
    /// Ring segments ([`wire::FLAG_RING`]).
    rings: bool,
    /// The wire version the link settled on.
    version: u16,
    /// The daemon's pid, when the socket tells it: the holder's title
    /// names it (`title.rs`).
    peer_pid: Option<i32>,
    /// The frame the socket took part of: it finishes first.
    current: Option<OutFrame>,
    /// Small frames, written before `bulk`.
    urgent: VecDeque<OutFrame>,
    bulk: VecDeque<OutFrame>,
    /// Per-channel bulk count; small frames queue behind their own.
    bulk_per_chan: HashMap<u32, usize>,
    /// Bytes queued and not yet written.
    out_bytes: usize,
}

impl Link {
    fn push(&mut self, chan: u32, bytes: Vec<u8>, fds: Vec<Arc<OwnedFd>>) {
        self.out_bytes += bytes.len();
        let urgent = bytes.len() <= URGENT_FRAME_BYTES && !self.bulk_per_chan.contains_key(&chan);
        let frame = OutFrame { chan, bytes, fds, written: 0 };
        if urgent {
            self.urgent.push_back(frame);
        } else {
            *self.bulk_per_chan.entry(chan).or_default() += 1;
            self.bulk.push_back(frame);
        }
    }

    fn next(&mut self) -> Option<OutFrame> {
        if let Some(frame) = self.urgent.pop_front() {
            return Some(frame);
        }
        let frame = self.bulk.pop_front()?;
        if let Some(count) = self.bulk_per_chan.get_mut(&frame.chan) {
            *count -= 1;
            if *count == 0 {
                self.bulk_per_chan.remove(&frame.chan);
            }
        }
        Some(frame)
    }

    fn has_output(&self) -> bool {
        self.current.is_some() || !self.urgent.is_empty() || !self.bulk.is_empty()
    }
}

/// A link ended while its daemon can hear why: superseded (ERROR SUPERSEDED, so two daemons
/// don't trade the holder), or unreadable (ERROR on [`wire::STREAM_FAULT`]: no descriptors or
/// bad frames). Queued frames drop; the partial frame finishes, then ERROR. Polled for
/// POLLOUT until written (a DATA chunk plus header at most) or the daemon is gone.
struct Retiring {
    stream: UnixStream,
    bytes: Vec<u8>,
    written: usize,
}

impl Retiring {
    /// Rest of the partial frame, then ERROR on channel 0.
    fn new(link: Link, request_kind: u16, code: u16, message: &str) -> Self {
        let mut bytes = link
            .current
            .filter(|frame| frame.written > 0)
            .map(|frame| frame.bytes.get(frame.written..).unwrap_or_default().to_vec())
            .unwrap_or_default();
        let payload = Out::default().u16(request_kind).u16(code).bytes(message.as_bytes()).0;
        bytes.extend_from_slice(&wire::encode(Kind::Error, 0, &payload));
        Self { stream: link.stream, bytes, written: 0 }
    }

    /// Writes what fits; true when all written or daemon gone.
    fn write(&mut self) -> bool {
        while self.written < self.bytes.len() {
            let rest = self.bytes.get(self.written..).unwrap_or_default();
            match wire::send_with_fds(self.stream.as_raw_fd(), rest, &[]) {
                Ok(0) => return false,
                Ok(n) => self.written += n,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return false,
                Err(_) => return true,
            }
        }
        true
    }
}

/// Unauthenticated connection; can't touch or drop the current link.
struct Pending {
    stream: UnixStream,
    reader: wire::Reader,
    deadline: Instant,
}

/// WELCOME's terminals: channel, LISTED, fds.
type Listing = Vec<(u32, Vec<u8>, Vec<Arc<OwnedFd>>)>;

/// What one [`Holder::read_terminal`] call ended on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ReadEnd {
    /// The master has nothing more right now.
    Drained,
    /// The terminal's room or this turn's share ran out; more may wait.
    Stopped,
    /// End of file or EIO: every slave closed.
    Eof,
}

/// Why a link is dropped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LinkDrop {
    /// Ended or broke: strikes its terminals.
    Lost,
    /// Another daemon of the session took the holder.
    Superseded,
    /// Unreadable ([`wire::Fault`]); daemon alive, no strike.
    Faulted,
}

/// Why reading the link ends it.
#[derive(Debug)]
enum LinkBreak {
    /// The socket ended or failed: the daemon is gone.
    Lost,
    /// The stream cannot be read on, with what went wrong.
    Fault(wire::Fault, String),
}

impl LinkBreak {
    /// The break an error reading the link stands for.
    fn of(error: &io::Error) -> Self {
        match wire::Fault::of(error) {
            Some(fault) => Self::Fault(fault, error.to_string()),
            None => Self::Lost,
        }
    }
}

/// Orphan wait start, two clocks: Mac `Instant` (`CLOCK_UPTIME_RAW`) skips sleep, so
/// [`crate::ABANDONED_GRACE`] took weeks (cmuxterm-hq#8377, 2026-11-21); wall time doesn't.
#[derive(Debug, Clone, Copy)]
struct OrphanSince {
    awake: Instant,
    wall: SystemTime,
}

impl OrphanSince {
    fn at(awake: Instant) -> Self {
        Self { awake, wall: SystemTime::now() }
    }

    /// The longer of the awake and the wall time since the wait began.
    fn elapsed_at(&self, awake: Instant, wall: SystemTime) -> Duration {
        let awake = awake.saturating_duration_since(self.awake);
        awake.max(wall.duration_since(self.wall).unwrap_or_default())
    }
}

/// The holder state.
pub struct Holder {
    listener: UnixListener,
    /// Accept short of fds/memory: listener unpolled, retried each turn ([`Self::accept`]).
    accept_stalled: bool,
    /// The socket file, removed when the holder exits.
    socket: Option<PathBuf>,
    token: [u8; 32],
    link: Option<Link>,
    /// Links the holder had: the next one's [`Link::id`] is one more.
    links: u64,
    /// Superseded links still writing their last frame.
    retiring: Vec<Retiring>,
    pending: Vec<Pending>,
    terminals: BTreeMap<u32, Terminal>,
    /// Child ended, master not at EOF: drain, then stop.
    ending: Vec<u32>,
    /// Terminals with `closing` set.
    closing: usize,
    /// Next pump's round-robin start channel.
    pump_cursor: u32,
    /// The soft `RLIMIT_NOFILE` children get back.
    child_open_file_limit: Option<u64>,
    /// No terminal and no link since this time.
    idle_since: Option<Instant>,
    idle_exit: Duration,
    /// Unlinked this long ends all terminals (DEV/debug/test builds);
    /// `None`: never (D1).
    orphan_grace: Option<Duration>,
    /// Terminals and no daemon link since this time.
    orphan_since: Option<OrphanSince>,
    /// `holder.token` ([`crate::TOKEN_FILE_ENV`]); gone or foreign, an
    /// orphan ends after [`UNADOPTABLE_GRACE`].
    token_file: Option<PathBuf>,
    /// Last `token_file` read: when, adoptable.
    token_checked: Option<(Instant, bool)>,
    /// Orphaned and unadoptable since this time.
    unadoptable_since: Option<OrphanSince>,
    /// [`UNADOPTABLE_GRACE`], or shorter for a test.
    unadoptable_grace: Duration,
    sigchld: OwnedFd,
    /// The holder reached its login session's services when it started
    /// ([`session_services_reachable`]).
    session_services: bool,
    /// What `ps` shows for the holder (`title.rs`).
    title: Option<crate::title::Title>,
}

/// Unadoptable orphan's grace (token file gone/foreign). CI deletes
/// Nightly state roots; week-long [`crate::ABANDONED_GRACE`] kept ~119
/// shells/run, five filled a Mac's ptys (ptmx_max 511, 2026-11-27).
pub const UNADOPTABLE_GRACE: Duration = Duration::from_secs(60);

/// How often an orphaned holder reads its token file.
const TOKEN_FILE_RECHECK: Duration = Duration::from_secs(10);

/// False only when gone or naming another token; read errors adopt.
pub(crate) fn token_file_adopts(path: &Path, token: &[u8; 32]) -> bool {
    match std::fs::read_to_string(path) {
        Ok(text) => crate::parse_token(text.trim()).is_none_or(|found| &found == token),
        Err(error) => error.kind() != io::ErrorKind::NotFound,
    }
}

static SIGNAL_WRITE: AtomicI32 = AtomicI32::new(-1);
/// launchd (or init) asked the holder to end: logout or shutdown.
static TERMINATE: AtomicBool = AtomicBool::new(false);
/// No refused SIGTERM since the loop last looked: a pid no sender has
/// (`si_pid` is 0 for a sender in another pid namespace).
const NO_SENDER: i32 = i32::MIN;
/// The sender of the last SIGTERM the holder refused ([`NO_SENDER`]: none
/// since the loop last read it); the loop writes it to [`SIGNALS_LOG`]. Two
/// senders within one turn: the last one is logged, with the count.
static REFUSED_SIGTERM_FROM: AtomicI32 = AtomicI32::new(NO_SENDER);
static REFUSED_SIGTERMS: AtomicU32 = AtomicU32::new(0);

/// Beside the session's token file: one line per turn in which the holder
/// refused a SIGTERM, with the sender's pid and program, so a kill that
/// follows has a name. At most [`SIGNALS_LOG_MAX`] bytes.
pub const SIGNALS_LOG: &str = "holder-signals.log";
const SIGNALS_LOG_MAX: u64 = 64 * 1024;

/// Whether this process reaches its login session's services, through which
/// user lookups go. A process that outlives its login session keeps a dead
/// bootstrap port, and every child it starts gets that port.
#[cfg(target_vendor = "apple")]
pub fn session_services_reachable() -> bool {
    unsafe extern "C" {
        static mach_task_self_: libc::mach_port_t;
        fn task_get_special_port(
            task: libc::mach_port_t,
            which: libc::c_int,
            port: *mut libc::mach_port_t,
        ) -> libc::kern_return_t;
        fn bootstrap_look_up(
            bootstrap: libc::mach_port_t,
            name: *const libc::c_char,
            service: *mut libc::mach_port_t,
        ) -> libc::kern_return_t;
        fn mach_port_deallocate(
            task: libc::mach_port_t,
            name: libc::mach_port_t,
        ) -> libc::kern_return_t;
    }
    const TASK_BOOTSTRAP_PORT: libc::c_int = 4;
    // SAFETY: each call writes only the port it is given; both send rights
    // it returns are released here.
    unsafe {
        let task = mach_task_self_;
        let mut bootstrap = 0;
        if task_get_special_port(task, TASK_BOOTSTRAP_PORT, &mut bootstrap) != 0 || bootstrap == 0 {
            return false;
        }
        let mut service = 0;
        let name = c"com.apple.system.opendirectoryd.libinfo";
        let found = bootstrap_look_up(bootstrap, name.as_ptr(), &mut service) == 0;
        if found {
            mach_port_deallocate(task, service);
        }
        mach_port_deallocate(task, bootstrap);
        found
    }
}

#[cfg(not(target_vendor = "apple"))]
pub fn session_services_reachable() -> bool {
    true
}

fn wake_loop() {
    let fd = SIGNAL_WRITE.load(Ordering::Relaxed);
    if fd >= 0 {
        // SAFETY: write is async-signal-safe; a full pipe already wakes the loop.
        unsafe { libc::write(fd, [1u8].as_ptr().cast(), 1) };
    }
}

extern "C" fn on_sigchld(_: libc::c_int) {
    wake_loop();
}

/// Only init/launchd's SIGTERM (logout) ends the holder, not group kills.
extern "C" fn on_sigterm(_: libc::c_int, info: *mut libc::siginfo_t, _: *mut libc::c_void) {
    if info.is_null() {
        return;
    }
    // SAFETY: the kernel passes a valid siginfo to an SA_SIGINFO handler.
    let sender = unsafe { sender_pid(info) };
    if sender == 1 {
        TERMINATE.store(true, Ordering::Relaxed);
    } else {
        REFUSED_SIGTERM_FROM.store(sender, Ordering::Relaxed);
        REFUSED_SIGTERMS.fetch_add(1, Ordering::Relaxed);
    }
    wake_loop();
}

#[cfg(target_vendor = "apple")]
unsafe fn sender_pid(info: *mut libc::siginfo_t) -> libc::pid_t {
    // SAFETY: the caller passes a valid siginfo.
    unsafe { (*info).si_pid }
}

#[cfg(not(target_vendor = "apple"))]
unsafe fn sender_pid(info: *mut libc::siginfo_t) -> libc::pid_t {
    // SAFETY: the caller passes a valid siginfo of a kill(2) signal.
    unsafe { (*info).si_pid() }
}

impl Holder {
    /// A holder serving `listener`, accepting daemons that present `token`.
    pub fn new(listener: UnixListener, token: [u8; 32]) -> io::Result<Self> {
        listener.set_nonblocking(true)?;
        let socket =
            listener.local_addr().ok().and_then(|addr| addr.as_pathname().map(Path::to_path_buf));
        let mut fds = [0; 2];
        // SAFETY: pipe fills two descriptors.
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        for fd in fds {
            pty::set_cloexec(fd);
            pty::set_nonblocking(fd);
        }
        SIGNAL_WRITE.store(fds[1], Ordering::Relaxed);
        // SAFETY: installs async-signal-safe handlers.
        unsafe {
            libc::signal(
                libc::SIGCHLD,
                on_sigchld as extern "C" fn(libc::c_int) as libc::sighandler_t,
            );
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_sigterm
                as extern "C" fn(libc::c_int, *mut libc::siginfo_t, *mut libc::c_void)
                as libc::sighandler_t;
            action.sa_flags = libc::SA_SIGINFO | libc::SA_RESTART;
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(libc::SIGTERM, &action, std::ptr::null_mut());
        }
        // SAFETY: pipe returned fds[0]; fds[1] stays open for the handlers.
        let sigchld = unsafe { std::os::fd::FromRawFd::from_raw_fd(fds[0]) };
        Ok(Self {
            listener,
            accept_stalled: false,
            socket,
            token,
            link: None,
            links: 0,
            retiring: Vec::new(),
            pending: Vec::new(),
            terminals: BTreeMap::new(),
            ending: Vec::new(),
            closing: 0,
            pump_cursor: 0,
            child_open_file_limit: None,
            idle_since: Some(Instant::now()),
            idle_exit: IDLE_EXIT,
            orphan_grace: None,
            orphan_since: None,
            token_file: None,
            token_checked: None,
            unadoptable_since: None,
            unadoptable_grace: UNADOPTABLE_GRACE,
            sigchld,
            session_services: session_services_reachable(),
            title: None,
        })
    }

    /// Say in the process's own command line whether a daemon uses the
    /// holder now (`title.rs`).
    pub(crate) fn set_title(&mut self, title: crate::title::Title) {
        self.title = Some(title);
        self.show_title();
    }

    /// Write who sent the SIGTERM the holder just refused to
    /// [`SIGNALS_LOG`] beside its token file. Best effort.
    fn log_refused_sigterm(&self) {
        let sender = REFUSED_SIGTERM_FROM.swap(NO_SENDER, Ordering::Relaxed);
        let count = REFUSED_SIGTERMS.swap(0, Ordering::Relaxed);
        if sender == NO_SENDER {
            return;
        }
        let Some(dir) = self.token_file.as_deref().and_then(Path::parent) else { return };
        let log = dir.join(SIGNALS_LOG);
        if std::fs::metadata(&log).is_ok_and(|meta| meta.len() >= SIGNALS_LOG_MAX) {
            return;
        }
        let wall = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default();
        let linked = self.link.as_ref().and_then(|link| link.peer_pid);
        let n = self.terminals.len();
        let line = format!(
            "{} refused SIGTERM from pid {sender} ({}){}; {n} open terminal{}; linked cmux pid {}\n",
            wall.as_secs(),
            program_of(sender).unwrap_or_else(|| "?".to_owned()),
            if count > 1 { format!(", {count} this turn") } else { String::new() },
            if n == 1 { "" } else { "s" },
            linked.map_or_else(|| "none".to_owned(), |pid| pid.to_string()),
        );
        let _ = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log)
            .and_then(|mut file| io::Write::write_all(&mut file, line.as_bytes()));
    }

    fn show_title(&mut self) {
        let status = crate::title::Status {
            linked: self.link.as_ref().map(|link| link.peer_pid),
            terminals: self.terminals.len(),
        };
        if let Some(title) = self.title.as_mut() {
            title.show(status);
        }
    }

    /// Children's soft `RLIMIT_NOFILE` (cmux's own).
    pub fn set_child_open_file_limit(&mut self, soft: Option<u64>) {
        self.child_open_file_limit = soft;
    }

    /// Default [`IDLE_EXIT`].
    pub fn set_idle_exit(&mut self, idle: Duration) {
        self.idle_exit = idle;
    }

    /// `None` (default): never.
    pub fn set_orphan_grace(&mut self, grace: Option<Duration>) {
        self.orphan_grace = grace;
    }

    /// `None` (default): only the orphan grace applies.
    pub fn set_token_file(&mut self, path: Option<PathBuf>) {
        self.token_file = path;
    }

    /// For tests; capped at the default.
    pub fn set_unadoptable_grace(&mut self, grace: Duration) {
        self.unadoptable_grace = grace.min(UNADOPTABLE_GRACE);
    }

    /// Token file still names our token (cached).
    fn adoptable(&mut self, now: Instant) -> bool {
        let Some(path) = &self.token_file else { return true };
        if let Some((at, adoptable)) = self.token_checked
            && now.saturating_duration_since(at) < TOKEN_FILE_RECHECK
        {
            return adoptable;
        }
        let adoptable = token_file_adopts(path, &self.token);
        self.token_checked = Some((now, adoptable));
        adoptable
    }

    /// Serve until SIGTERM or idle; remove the socket.
    pub fn run(&mut self) -> io::Result<()> {
        loop {
            self.turn()?;
            let idle_over = self.idle_since.is_some_and(|since| since.elapsed() >= self.idle_exit);
            if idle_over || TERMINATE.load(Ordering::Relaxed) {
                if let Some(socket) = &self.socket {
                    let _ = std::fs::remove_file(socket);
                }
                return Ok(());
            }
        }
    }

    /// One `poll` and the work it reports.
    fn turn(&mut self) -> io::Result<()> {
        let listening = if self.accept_stalled { 0 } else { libc::POLLIN };
        let mut fds = vec![
            pollfd(self.listener.as_raw_fd(), listening),
            pollfd(self.sigchld.as_raw_fd(), libc::POLLIN),
        ];
        let link_at = self.link.as_ref().map(|link| {
            let mut events = libc::POLLIN;
            if link.has_output() || self.unsent_output(link.credit) {
                events |= libc::POLLOUT;
            }
            fds.push(pollfd(link.stream.as_raw_fd(), events));
            fds.len() - 1
        });
        let first_retiring = fds.len();
        for retiring in &self.retiring {
            fds.push(pollfd(retiring.stream.as_raw_fd(), libc::POLLOUT));
        }
        let retiring_count = self.retiring.len();
        let first_pending = fds.len();
        for pending in &self.pending {
            fds.push(pollfd(pending.stream.as_raw_fd(), libc::POLLIN));
        }
        let pending_count = self.pending.len();
        let first_start = fds.len();
        let mut starts = Vec::new();
        for (chan, terminal) in &self.terminals {
            if let Some(starting) = &terminal.starting {
                fds.push(pollfd(starting.start.fd(), libc::POLLIN));
                starts.push(*chan);
            }
        }
        let first_terminal = fds.len();
        // EOF terminals stay out (POLLHUP forever); so do full ones with no
        // input to write.
        let mut chans = Vec::new();
        for (chan, terminal) in &self.terminals {
            if terminal.eof {
                continue;
            }
            let mut events = 0;
            if terminal.room() > 0 {
                events |= libc::POLLIN;
            }
            if !terminal.input.is_empty() {
                events |= libc::POLLOUT;
            }
            if events == 0 {
                continue;
            }
            fds.push(pollfd(terminal.master.as_raw_fd(), events));
            chans.push(*chan);
        }
        let timeout = self.next_deadline().map_or(-1, |deadline| {
            deadline.saturating_duration_since(Instant::now()).as_millis().min(60_000) as i32 + 1
        });
        // SAFETY: fds is a live array of pollfd.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
        if ready < 0 {
            let error = io::Error::last_os_error();
            return if error.kind() == io::ErrorKind::Interrupted { Ok(()) } else { Err(error) };
        }
        let revents = |index: usize| fds.get(index).map_or(0, |fd| fd.revents);
        if revents(1) != 0 {
            self.reap();
        }
        // Backward: swap_remove moves only handled ones.
        for index in (0..retiring_count).rev() {
            if revents(first_retiring + index) != 0
                && self.retiring.get_mut(index).is_some_and(Retiring::write)
            {
                self.retiring.swap_remove(index);
            }
        }
        // A reaped child's pipe still holds its report.
        for (index, chan) in starts.iter().enumerate() {
            let reaped = self.terminals.get(chan).is_some_and(|terminal| terminal.status.is_some());
            if revents(first_start + index) != 0 || reaped {
                self.finish_start(*chan);
            }
        }
        for (index, chan) in chans.iter().enumerate() {
            let events = revents(first_terminal + index);
            if events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
                && self.terminals.get(chan).is_some_and(|terminal| terminal.room() > 0)
            {
                self.read_terminal(*chan);
            }
            if events & (libc::POLLOUT | libc::POLLHUP | libc::POLLERR) != 0 {
                self.write_terminal(*chan);
            }
        }
        self.finish_ending();
        if let Some(index) = link_at
            && revents(index) & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
            && let Err(why) = self.read_link()
        {
            self.break_link(why);
        }
        // Backward: swap_remove moves only handled ones.
        for index in (0..pending_count).rev() {
            if revents(first_pending + index) != 0 {
                self.read_pending(index);
            }
        }
        let now = Instant::now();
        self.pending.retain(|pending| pending.deadline > now);
        if revents(0) & libc::POLLIN != 0 {
            self.accept();
        }
        self.kill_overdue();
        self.pump();
        self.retire_closed();
        self.end_orphans(now);
        // Last: only a turn frees descriptors.
        if self.accept_stalled {
            self.accept();
        }
        let idle = self.terminals.is_empty() && self.link.is_none();
        self.idle_since = if idle { Some(self.idle_since.unwrap_or(now)) } else { None };
        self.show_title();
        self.log_refused_sigterm();
        Ok(())
    }

    /// Past the orphan grace, CLOSE all terminals (2 s SIGKILL); then idle exit.
    fn end_orphans(&mut self, now: Instant) {
        let orphaned = self.link.is_none() && !self.terminals.is_empty();
        self.orphan_since = if orphaned {
            Some(self.orphan_since.unwrap_or_else(|| OrphanSince::at(now)))
        } else {
            None
        };
        let unadoptable = orphaned && !self.adoptable(now);
        if !orphaned {
            self.token_checked = None;
        }
        self.unadoptable_since = if unadoptable {
            Some(self.unadoptable_since.unwrap_or_else(|| OrphanSince::at(now)))
        } else {
            None
        };
        let wall = SystemTime::now();
        let grace_over = self
            .orphan_grace
            .zip(self.orphan_since)
            .is_some_and(|(grace, since)| since.elapsed_at(now, wall) >= grace);
        let unadoptable_over = self
            .unadoptable_since
            .is_some_and(|since| since.elapsed_at(now, wall) >= self.unadoptable_grace);
        if !grace_over && !unadoptable_over {
            return;
        }
        let open: Vec<u32> = self
            .terminals
            .iter()
            .filter(|(_, terminal)| !terminal.closing)
            .map(|(chan, _)| *chan)
            .collect();
        for chan in open {
            let _ = self.close(chan, &2000u32.to_le_bytes());
        }
        self.retire_closed();
    }

    /// Output past credit doesn't count: it waits for an ACK.
    fn unsent_output(&self, credit: bool) -> bool {
        self.terminals.values().any(|terminal| terminal.sendable(credit))
    }

    fn next_deadline(&self) -> Option<Instant> {
        let kill = self.terminals.values().filter_map(|terminal| terminal.kill_at).min();
        let handshake = self.pending.iter().map(|pending| pending.deadline).min();
        let idle = self.idle_since.map(|since| since + self.idle_exit);
        // Skip once all are hung up, or poll spins.
        let orphan = self
            .orphan_since
            .zip(self.orphan_grace)
            .filter(|_| self.terminals.values().any(|terminal| !terminal.closing))
            .map(|(since, grace)| {
                let now = Instant::now();
                now + grace.saturating_sub(since.elapsed_at(now, SystemTime::now()))
            });
        // Wake to reread the token, or to end terminals.
        let open = self.terminals.values().any(|terminal| !terminal.closing);
        let unadoptable = self.unadoptable_since.filter(|_| open).map(|since| {
            let now = Instant::now();
            now + self.unadoptable_grace.saturating_sub(since.elapsed_at(now, SystemTime::now()))
        });
        let recheck = self.orphan_since.filter(|_| open && self.token_file.is_some()).map(|_| {
            self.token_checked.map_or_else(Instant::now, |(at, _)| at + TOKEN_FILE_RECHECK)
        });
        kill.into_iter()
            .chain(handshake)
            .chain(idle)
            .chain(orphan)
            .chain(unadoptable)
            .chain(recheck)
            .min()
    }

    /// Queue new connections in `pending` until they authenticate.
    ///
    /// On Linux an accept failing for lack of descriptors (EMFILE, ENFILE)
    /// or kernel memory leaves the connection queued and would spin the
    /// loop. So stop polling the listener ([`Self::accept_stalled`]) and
    /// retry at each turn's end: only a turn frees a descriptor, so no timer
    /// is needed.
    fn accept(&mut self) {
        self.accept_stalled = false;
        loop {
            let stream = match self.listener.accept() {
                Ok((stream, _)) => stream,
                Err(error) => match error.kind() {
                    io::ErrorKind::WouldBlock => return,
                    io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted => continue,
                    _ => {
                        self.accept_stalled = true;
                        return;
                    }
                },
            };
            if !same_user(&stream) {
                continue;
            }
            if self.session_services && !session_services_reachable() {
                // The login session ended and its SIGTERM missed the holder:
                // every new shell would start without user lookups (login(1):
                // "Login incorrect"). End as on logout. The socket goes first,
                // so this daemon's relaunch never meets it.
                if let Some(socket) = self.socket.take() {
                    let _ = std::fs::remove_file(socket);
                }
                TERMINATE.store(true, Ordering::Relaxed);
                return;
            }
            if stream.set_nonblocking(true).is_err() {
                continue;
            }
            wire::tune_socket(stream.as_raw_fd());
            // No cap: dropping the oldest lost a daemon behind slow ones.
            self.pending.push(Pending {
                stream,
                reader: wire::Reader::default(),
                deadline: Instant::now() + HANDSHAKE,
            });
        }
    }

    /// A HELLO with the owner token becomes the link; anything else is
    /// dropped, the current link kept.
    fn read_pending(&mut self, index: usize) {
        let Some(pending) = self.pending.get_mut(index) else { return };
        match pending.reader.fill(pending.stream.as_raw_fd()) {
            Ok(true) => {}
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => return,
            Ok(false) | Err(_) => {
                self.pending.swap_remove(index);
                return;
            }
        }
        let frame = match pending.reader.next_frame() {
            Ok(Some(frame)) => frame,
            Ok(None) => return,
            Err(_) => {
                self.pending.swap_remove(index);
                return;
            }
        };
        let pending = self.pending.swap_remove(index);
        if Kind::from_u16(frame.kind) != Some(Kind::Hello) {
            return;
        }
        let code = match self.check_hello(&frame.payload) {
            Ok(version) => {
                let listing = self.listing(version >= wire::RING_VERSION);
                return self.promote(pending, version, listing);
            }
            Err(code) => code,
        };
        // Best effort: the peer may be gone.
        let payload = Out::default().u16(Kind::Hello as u16).u16(code).0;
        let frame = wire::encode(Kind::Error, 0, &payload);
        let _ = wire::send_with_fds(pending.stream.as_raw_fd(), &frame, &[]);
    }

    /// The replaced daemon always hears SUPERSEDED ([`Retiring`]).
    fn promote(&mut self, pending: Pending, version: u16, listing: Listing) {
        // Unread frames of a dead daemon: a lost link (strike), not a takeover;
        // a post-crash restart's HELLO can arrive in that same turn.
        if self.link_ended() {
            self.drop_link(LinkDrop::Lost);
        }
        if let Some(old) = self.drop_link(LinkDrop::Superseded) {
            let message = "another daemon took this holder";
            self.retire(Retiring::new(old, Kind::Hello as u16, error_code::SUPERSEDED, message));
        }
        self.links += 1;
        let peer_pid = peer_pid(pending.stream.as_raw_fd());
        self.link = Some(Link {
            id: self.links,
            stream: pending.stream,
            reader: pending.reader,
            credit: version >= 2,
            rings: version >= wire::RING_VERSION,
            version,
            peer_pid,
            current: None,
            urgent: VecDeque::new(),
            bulk: VecDeque::new(),
            bulk_per_chan: HashMap::new(),
            out_bytes: 0,
        });
        self.welcome(version, listing);
        // Frames the daemon sent right behind its HELLO.
        if let Err(why) = self.drain_link_frames() {
            self.break_link(why);
        }
    }

    /// Write what a retiring link's socket takes now; poll it for the rest.
    fn retire(&mut self, mut retiring: Retiring) {
        if !retiring.write() {
            self.retiring.push(retiring);
        }
    }

    /// End a broken link. A live peer ([`LinkBreak::Fault`]) gets ERROR
    /// `NO_DESCRIPTORS`/`BAD_PAYLOAD`, chan 0, kind [`wire::STREAM_FAULT`],
    /// after any partial frame. Only a lost link strikes.
    fn break_link(&mut self, why: LinkBreak) {
        match why {
            LinkBreak::Lost => {
                self.drop_link(LinkDrop::Lost);
            }
            LinkBreak::Fault(fault, message) => {
                let code = match fault {
                    wire::Fault::Descriptors => error_code::NO_DESCRIPTORS,
                    wire::Fault::Malformed => error_code::BAD_PAYLOAD,
                };
                if let Some(link) = self.drop_link(LinkDrop::Faulted) {
                    self.retire(Retiring::new(link, wire::STREAM_FAULT, code, &message));
                }
            }
        }
    }

    /// Forget and return the link. Only a lost link strikes its streamed
    /// terminals (poison pill).
    fn drop_link(&mut self, why: LinkDrop) -> Option<Link> {
        let link = self.link.take()?;
        let now = Instant::now();
        for terminal in self.terminals.values_mut() {
            if why == LinkDrop::Lost && terminal.sent.is_some() {
                terminal.strike(now);
            }
            terminal.sent = None;
            terminal.held = None;
            terminal.exit_sent = false;
        }
        Some(link)
    }

    /// Read and handle the link's frames; an error says why the link ends.
    fn read_link(&mut self) -> Result<(), LinkBreak> {
        let Some(link) = self.link.as_mut() else { return Ok(()) };
        match link.reader.fill(link.stream.as_raw_fd()) {
            Ok(true) => {}
            Ok(false) => return Err(LinkBreak::Lost),
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(()),
            Err(error) => return Err(LinkBreak::of(&error)),
        }
        self.drain_link_frames()
    }

    /// True if the link ended or broke. Stops at a would-block or after
    /// [`LINK_END_READS`] reads (a writer is alive).
    fn link_ended(&mut self) -> bool {
        for _ in 0..LINK_END_READS {
            let Some(link) = self.link.as_mut() else { return false };
            match link.reader.fill(link.stream.as_raw_fd()) {
                Ok(true) => {}
                Ok(false) => return true,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return false,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return true,
            }
            if self.drain_link_frames().is_err() {
                return true;
            }
        }
        false
    }

    /// Error: why the link ends.
    fn drain_link_frames(&mut self) -> Result<(), LinkBreak> {
        loop {
            let Some(link) = self.link.as_mut() else { return Ok(()) };
            let frame = match link.reader.next_frame() {
                Ok(Some(frame)) => frame,
                Ok(None) => return Ok(()),
                Err(error) => return Err(LinkBreak::of(&error)),
            };
            self.handle(frame)?;
        }
    }

    /// An error ends the link.
    fn handle(&mut self, frame: Frame) -> Result<(), LinkBreak> {
        let (raw_kind, chan) = (frame.kind, frame.chan);
        let result = match Kind::from_u16(raw_kind) {
            // The link authenticated once, as a pending connection.
            Some(Kind::Hello) => {
                let message = "a HELLO on an authenticated link".to_string();
                return Err(LinkBreak::Fault(wire::Fault::Malformed, message));
            }
            Some(Kind::Spawn) => self.spawn(frame.chan, &frame.payload),
            Some(Kind::Adopt) => self.adopt(frame),
            Some(Kind::Attach) => self.attach(frame.chan, frame.flags, &frame.payload),
            Some(Kind::Write) => self.terminal(frame.chan).map(|terminal| {
                terminal.input.extend(&frame.payload);
            }),
            Some(Kind::Resize) => self.resize(frame.chan, &frame.payload),
            Some(Kind::Signal) => self.signal(frame.chan, &frame.payload),
            Some(Kind::Close) => self.close(frame.chan, &frame.payload),
            Some(Kind::Snapshot) => self.snapshot(frame.chan, &frame.payload),
            Some(Kind::Detach) => self.terminal(frame.chan).map(|terminal| {
                terminal.sent = None;
                terminal.held = None;
                terminal.exit_sent = false;
            }),
            Some(Kind::Ack) => {
                // An ACK for a terminal already forgotten is no error.
                if let (Ok(offset), Some(terminal)) =
                    (In(&frame.payload).u64(), self.terminals.get_mut(&frame.chan))
                {
                    terminal.acked = terminal.acked.max(offset);
                }
                Ok(())
            }
            Some(Kind::Ping) => {
                self.queue(Kind::Pong, 0, &frame.payload, Vec::new());
                Ok(())
            }
            Some(Kind::SuspendNotice) => self.suspend_notice(&frame.payload),
            Some(Kind::Resumed) => self.resumed(&frame.payload),
            _ => Err((error_code::UNKNOWN_KIND, "unknown kind".to_string())),
        };
        if let Err((code, message)) = result {
            let payload = Out::default().u16(raw_kind).u16(code).bytes(message.as_bytes()).0;
            self.queue(Kind::Error, chan, &payload, Vec::new());
        }
        Ok(())
    }

    /// Agreed version, or the refusal code.
    fn check_hello(&self, payload: &[u8]) -> Result<u16, u16> {
        let mut input = In(payload);
        let (Ok(version), Ok(token)) = (input.u16(), input.array::<32>()) else {
            return Err(error_code::BAD_PAYLOAD);
        };
        if !constant_time_eq(&token, &self.token) {
            return Err(error_code::BAD_TOKEN);
        }
        if version < wire::MIN_VERSION {
            return Err(error_code::NO_COMMON_VERSION);
        }
        Ok(version.min(wire::VERSION))
    }

    /// WELCOME list: master, plus ring if `rings` ([`wire::RING_VERSION`];
    /// older ones could pass layout 2 to a layout-1 holder). No dup:
    /// lists all when short of fds.
    fn listing(&self, rings: bool) -> Listing {
        self.terminals
            .iter()
            .map(|(chan, terminal)| {
                let listed = Listed {
                    chan: *chan,
                    id: terminal.id,
                    pid: terminal.pid,
                    oldest: terminal.ring.oldest(),
                    end: terminal.ring.end(),
                    exited: terminal.ended(),
                    master: None,
                    ring: None,
                };
                (*chan, listed.encode(), terminal.descriptors(rings))
            })
            .collect()
    }

    /// WELCOME the new link with `listing` ([`Self::listing`]).
    fn welcome(&mut self, version: u16, listing: Listing) {
        let welcome = Out::default().u16(version).u32(listing.len() as u32).0;
        self.queue(Kind::Welcome, 0, &welcome, Vec::new());
        for (chan, payload, fds) in listing {
            self.queue_flagged(Kind::Listed, ring_flag(&fds), chan, &payload, fds);
        }
    }

    fn spawn(&mut self, chan: u32, payload: &[u8]) -> Result<(), (u16, String)> {
        if chan == 0 || self.terminals.contains_key(&chan) {
            return Err((error_code::CHAN_IN_USE, format!("channel {chan} is in use")));
        }
        let request = SpawnRequest::decode(payload)
            .map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        let spawned = pty::spawn(&request, self.child_open_file_limit)
            .map_err(|error| (error_code::SPAWN_FAILED, error.to_string()))?;
        let mut terminal = Terminal::new(request.id, spawned.master, spawned.pid, true, 0);
        // Until ATTACH (from 0), read as if attached.
        terminal.held = Some(terminal.ring.end());
        let (link, rings) = self.link.as_ref().map_or((0, false), |link| (link.id, link.rings));
        let custody = terminal.descriptors(rings);
        // Insert now for the next ATTACH; silent until started.
        terminal.starting = Some(Starting { start: spawned.start, custody, link });
        self.terminals.insert(chan, terminal);
        Ok(())
    }

    /// A starting child reported ([`pty::Start::poll`]). Started: hang up
    /// a pending CLOSE, send SPAWNED (custody fds) to the asking link.
    /// Failed: ERROR SPAWN_FAILED, forget the terminal (child exits 127 or
    /// is killed; reaped), also to a link that attached meanwhile.
    fn finish_start(&mut self, chan: u32) {
        let Some(terminal) = self.terminals.get_mut(&chan) else { return };
        let Some(result) = terminal.starting.as_mut().and_then(|starting| starting.start.poll())
        else {
            return;
        };
        let Some(starting) = terminal.starting.take() else { return };
        let (pid, attached, reaped) =
            (terminal.pid, terminal.sent.is_some(), terminal.status.is_some());
        let asked = self.link.as_ref().is_some_and(|link| link.id == starting.link);
        match result {
            Ok(()) => {
                // A CLOSE came while starting: hang up now (unless already reaped).
                if terminal.closing && terminal.kill_at.is_some() && !reaped {
                    terminal.hang_up();
                }
                if asked {
                    let payload = Out::default().i32(pid).0;
                    let flags = ring_flag(&starting.custody);
                    self.queue_flagged(Kind::Spawned, flags, chan, &payload, starting.custody);
                }
            }
            Err(error) => {
                if !reaped {
                    // SAFETY: SIGKILL to this holder's own child, not reaped
                    // yet (its pid is still its own).
                    unsafe { libc::kill(pid, libc::SIGKILL) };
                }
                if self.terminals.remove(&chan).is_some_and(|removed| removed.closing) {
                    self.closing -= 1;
                }
                if asked || attached {
                    let payload = Out::default()
                        .u16(Kind::Spawn as u16)
                        .u16(error_code::SPAWN_FAILED)
                        .bytes(error.to_string().as_bytes())
                        .0;
                    self.queue(Kind::Error, chan, &payload, Vec::new());
                }
            }
        }
    }

    fn adopt(&mut self, mut frame: Frame) -> Result<(), (u16, String)> {
        if frame.chan == 0 || self.terminals.contains_key(&frame.chan) {
            return Err((error_code::CHAN_IN_USE, format!("channel {} is in use", frame.chan)));
        }
        let mut input = In(&frame.payload);
        let parsed = (input.i32(), input.u64(), input.array::<16>());
        let (Ok(pid), Ok(base), Ok(id)) = parsed else {
            return Err((error_code::BAD_PAYLOAD, "short adopt".to_string()));
        };
        let with_ring = frame.flags & wire::FLAG_RING != 0;
        let resume = if with_ring {
            input.u64().map_err(|_| (error_code::BAD_PAYLOAD, "short adopt".to_string()))?
        } else {
            base
        };
        // The master first, then the ring segment.
        let mut fds = std::mem::take(&mut frame.fds).into_iter();
        let Some(master) = fds.next() else {
            return Err((error_code::BAD_PAYLOAD, "adopt carried no descriptor".to_string()));
        };
        pty::set_nonblocking(master.as_raw_fd());
        // Reuse the dead holder's ring: the daemon gets the unsent bytes. A
        // segment that is not a ring or ends before `resume` (stale) gets a
        // fresh ring: a stale one would number output below what the daemon
        // parsed, and it would be dropped silently.
        let mut ring = with_ring
            .then(|| fds.next())
            .flatten()
            .and_then(|segment| Ring::adopt(segment).ok())
            .filter(|ring| ring.end() >= resume)
            .unwrap_or_else(|| Ring::new(resume, RING_BYTES));
        let version = self.link.as_ref().map_or(0, |link| link.version);
        if version >= wire::RING_VERSION {
            // Only a holder of this version continues it from here on.
            ring.upgrade_layout();
        }
        let mut terminal = Terminal::with_ring(id, master, pid, false, ring);
        // Until ATTACH, read as if attached from `resume`.
        terminal.held = Some(resume);
        terminal.prologue = input.rest().to_vec();
        terminal.prologue_base = base;
        // Name the ring this holder writes, so custody never passes a dead one.
        let adopted = (version >= wire::RING_VERSION).then(|| {
            let payload = Out::default().u64(terminal.ring.oldest()).u64(terminal.ring.end()).0;
            let fds: Vec<Arc<OwnedFd>> = terminal.ring.segment().cloned().into_iter().collect();
            (payload, fds)
        });
        self.terminals.insert(frame.chan, terminal);
        if let Some((payload, fds)) = adopted {
            let flags = if fds.is_empty() { 0 } else { wire::FLAG_RING };
            self.queue_flagged(Kind::Adopted, flags, frame.chan, &payload, fds);
        }
        Ok(())
    }

    /// Stream from `from`; with [`wire::FLAG_WITH_PROLOGUE`] the prologue
    /// first. Poison pill skips the ring tail. Credit counts from the
    /// parsed offset (v5).
    fn attach(&mut self, chan: u32, flags: u16, payload: &[u8]) -> Result<(), (u16, String)> {
        let mut input = In(payload);
        let from = input.u64().map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        let parsed = input.u64().ok();
        let terminal = self.terminal(chan)?;
        let (oldest, end) = (terminal.ring.oldest(), terminal.ring.end());
        let mut start = from.clamp(oldest, end);
        let mut frames = Vec::new();
        let with_prologue = flags & wire::FLAG_WITH_PROLOGUE != 0;
        if with_prologue && !terminal.prologue.is_empty() {
            let payload = Out::default().u64(terminal.prologue_base).bytes(&terminal.prologue).0;
            frames.push(wire::encode_flagged(Kind::Data, wire::FLAG_PROLOGUE, chan, &payload));
            // Prologue covers the ring up to its base.
            start = start.max(terminal.prologue_base.min(end));
        } else if from < oldest {
            frames.push(wire::encode(Kind::Gap, chan, &Out::default().u64(from).u64(oldest).0));
        }
        if with_prologue && terminal.poisoned(Instant::now()) {
            // Poison pill: two quick link ends parsing this; skip the tail (GAP).
            if end > start {
                frames.push(wire::encode(Kind::Gap, chan, &Out::default().u64(start).u64(end).0));
            }
            start = end;
            terminal.strikes.clear();
        }
        terminal.sent = Some(start);
        terminal.held = None;
        // Unparsed `from - parsed` counts against the window: the ring holds
        // at most window + UNSENT_HIGH_WATER past it.
        terminal.acked = match parsed {
            Some(parsed) => start.saturating_sub(from.saturating_sub(parsed.min(from))),
            None => start,
        };
        terminal.exit_sent = false;
        if let Some(link) = self.link.as_mut() {
            for frame in frames {
                link.push(chan, frame, Vec::new());
            }
        }
        Ok(())
    }

    /// Keep the newest in-range VT replay as prologue.
    fn snapshot(&mut self, chan: u32, payload: &[u8]) -> Result<(), (u16, String)> {
        let mut input = In(payload);
        let base = input.u64().map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        let terminal = self.terminal(chan)?;
        let newer = base >= terminal.prologue_base || terminal.prologue.is_empty();
        if newer && base <= terminal.ring.end() {
            terminal.prologue = input.rest().to_vec();
            terminal.prologue_base = base;
        }
        Ok(())
    }

    fn resize(&mut self, chan: u32, payload: &[u8]) -> Result<(), (u16, String)> {
        let mut input = In(payload);
        let size = (input.u16(), input.u16(), input.u16(), input.u16());
        let (Ok(cols), Ok(rows), Ok(px_w), Ok(px_h)) = size else {
            return Err((error_code::BAD_PAYLOAD, "short resize".to_string()));
        };
        let terminal = self.terminal(chan)?;
        pty::resize(terminal.master.as_raw_fd(), cols, rows, px_w, px_h)
            .map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))
    }

    fn signal(&mut self, chan: u32, payload: &[u8]) -> Result<(), (u16, String)> {
        let signal =
            In(payload).i32().map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        let terminal = self.terminal(chan)?;
        // SAFETY: signals this terminal's own process group (its session leader's pid).
        unsafe { libc::killpg(terminal.pid, signal) };
        terminal.signal_starting_child(signal);
        Ok(())
    }

    fn close(&mut self, chan: u32, payload: &[u8]) -> Result<(), (u16, String)> {
        let grace = In(payload).u32().unwrap_or(2000);
        let terminal = self.terminal(chan)?;
        let was_closing = terminal.closing;
        terminal.closing = true;
        if terminal.ended() {
            // Attached: `retire_closed` forgets it after its EXIT; else now.
            let exit_pending = terminal.sent.is_some() && !terminal.exit_sent;
            if !exit_pending {
                self.terminals.remove(&chan);
                if was_closing {
                    self.closing -= 1;
                }
            } else if !was_closing {
                self.closing += 1;
            }
            return Ok(());
        }
        // Unexec'd child: holder dispositions, maybe no group; hang up in
        // [`Self::finish_start`]. The SIGKILL reaches it anyway.
        if terminal.starting.is_none() {
            terminal.hang_up();
        }
        terminal.kill_at = Some(Instant::now() + Duration::from_millis(u64::from(grace)));
        if !was_closing {
            self.closing += 1;
        }
        Ok(())
    }

    fn terminal(&mut self, chan: u32) -> Result<&mut Terminal, (u16, String)> {
        self.terminals
            .get_mut(&chan)
            .ok_or_else(|| (error_code::UNKNOWN_CHAN, format!("no terminal on channel {chan}")))
    }

    fn kill_overdue(&mut self) {
        let now = Instant::now();
        for terminal in self.terminals.values_mut() {
            if terminal.kill_at.is_some_and(|at| at <= now) {
                terminal.kill_at = None;
                pty::signal_terminal(terminal.pid, terminal.master.as_raw_fd(), libc::SIGKILL);
                terminal.signal_starting_child(libc::SIGKILL);
            }
        }
    }

    /// Read the master (non-blocking) into the ring: at most its room and
    /// [`READ_PER_TURN`] per wakeup. The ring is a shared segment the daemon
    /// dups, so a holder crash loses no read byte.
    ///
    /// After a short read, a zero-timeout `poll` checks for more first,
    /// skipping the `EAGAIN` read (one per keystroke echo): each ring read
    /// publishes `reading`, so a holder killed in it left a false loss
    /// marker, and the daemon put a CAN there, often mid-escape.
    fn read_terminal(&mut self, chan: u32) -> ReadEnd {
        let Some(terminal) = self.terminals.get_mut(&chan) else { return ReadEnd::Eof };
        let mut read = 0;
        loop {
            let len = (64 * 1024).min(terminal.room()).min(READ_PER_TURN - read);
            if len == 0 {
                return ReadEnd::Stopped;
            }
            let master = terminal.master.as_raw_fd();
            let mut offered = 0;
            let n = terminal.ring.read_with(len, |room| {
                offered = room.len();
                // SAFETY: reads into a live slice of the ring of `room.len()` bytes.
                unsafe { libc::read(master, room.as_mut_ptr().cast(), room.len()) }
            });
            if n > 0 {
                read += n as usize;
                cmux_flow_trace::hop_id("holder.pty.read", 0, &terminal.id);
                if (n as usize) < offered && !readable_now(master) {
                    return ReadEnd::Drained;
                }
                continue;
            }
            if n == 0 {
                terminal.eof = true;
                return ReadEnd::Eof;
            }
            match io::Error::last_os_error().kind() {
                io::ErrorKind::Interrupted => continue,
                io::ErrorKind::WouldBlock => return ReadEnd::Drained,
                // EIO: every slave closed (the child and its group ended).
                _ => {
                    terminal.eof = true;
                    return ReadEnd::Eof;
                }
            }
        }
    }

    /// A dead child ends its terminal once its output is read; PTY-holding
    /// jobs or daemon dups can't delay it.
    fn finish_ending(&mut self) {
        if self.ending.is_empty() {
            return;
        }
        let ending = std::mem::take(&mut self.ending);
        for chan in ending {
            let open =
                self.terminals.get(&chan).map(|terminal| (terminal.eof, terminal.room() > 0));
            let end = match open {
                Some((false, true)) => self.read_terminal(chan),
                Some((false, false)) => ReadEnd::Stopped,
                _ => continue,
            };
            match end {
                ReadEnd::Drained => {
                    if let Some(terminal) = self.terminals.get_mut(&chan) {
                        terminal.eof = true;
                    }
                }
                ReadEnd::Stopped => self.ending.push(chan),
                ReadEnd::Eof => {}
            }
        }
    }

    fn write_terminal(&mut self, chan: u32) {
        let Some(terminal) = self.terminals.get_mut(&chan) else { return };
        while !terminal.input.is_empty() {
            let (head, _) = terminal.input.as_slices();
            // SAFETY: writes from a live slice.
            let n = unsafe {
                libc::write(terminal.master.as_raw_fd(), head.as_ptr().cast(), head.len())
            };
            if n > 0 {
                terminal.input.drain(..n as usize);
                continue;
            }
            match io::Error::last_os_error().kind() {
                _ if n == 0 => return,
                io::ErrorKind::Interrupted => continue,
                io::ErrorKind::WouldBlock => return,
                // EIO: nobody reads this PTY any more; its input goes nowhere.
                _ => {
                    terminal.input.clear();
                    return;
                }
            }
        }
    }

    /// Reap every exited child this holder started.
    fn reap(&mut self) {
        let mut drain = [0u8; 64];
        // SAFETY: drains the non-blocking self-pipe.
        while unsafe {
            libc::read(self.sigchld.as_raw_fd(), drain.as_mut_ptr().cast(), drain.len())
        } > 0
        {}
        loop {
            let mut status = 0;
            // SAFETY: reaps any exited child of this process.
            let pid = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
            if pid <= 0 {
                return;
            }
            let exit = if libc::WIFSIGNALED(status) {
                ExitStatus::Signaled(libc::WTERMSIG(status))
            } else {
                ExitStatus::Exited(libc::WEXITSTATUS(status))
            };
            if let Some((chan, terminal)) =
                self.terminals.iter_mut().find(|(_, t)| t.pid == pid && t.own_child)
            {
                terminal.status = Some(exit);
                if ENDS_ON_CHILD_EXIT && !terminal.eof {
                    self.ending.push(*chan);
                }
            }
        }
    }

    /// Forget ended closed terminals once EXIT went out.
    fn retire_closed(&mut self) {
        if self.closing == 0 {
            return;
        }
        self.terminals.retain(|_, terminal| {
            !(terminal.closing
                && terminal.ended()
                && (terminal.sent.is_none() || terminal.exit_sent))
        });
        self.closing = self.terminals.values().filter(|terminal| terminal.closing).count();
    }

    /// Queue DATA (EXIT after the last byte) and write. Round robin from
    /// the last start, equal shares, so a quiet echo never waits on lower
    /// channels.
    fn pump(&mut self) {
        let Some(link) = self.link.as_mut() else { return };
        let credit = link.credit;
        let ready: Vec<u32> = self
            .terminals
            .iter()
            .filter(|(_, terminal)| terminal.sendable(credit))
            .map(|(chan, _)| *chan)
            .collect();
        if !ready.is_empty() {
            let mut budget = LINK_QUEUE_BYTES.saturating_sub(link.out_bytes);
            let share = (budget / ready.len()).max(MIN_SHARE);
            let first = ready.iter().position(|chan| *chan >= self.pump_cursor).unwrap_or(0);
            let (before, after) = ready.split_at_checked(first).unwrap_or((&[], ready.as_slice()));
            if let Some(chan) = after.first() {
                self.pump_cursor = chan.wrapping_add(1);
            }
            for chan in after.iter().chain(before) {
                let Some(terminal) = self.terminals.get_mut(chan) else { continue };
                let Some(mut sent) = terminal.sent else { continue };
                // Ring-dropped unsent bytes become a GAP.
                let oldest = terminal.ring.oldest();
                if sent < oldest {
                    let gap = Out::default().u64(sent).u64(oldest).0;
                    link.push(*chan, wire::encode(Kind::Gap, *chan, &gap), Vec::new());
                    sent = oldest;
                }
                let limit = terminal.send_limit(credit).min(terminal.ring.end());
                let mut allowed = share.min(budget);
                while allowed > 0 && sent < limit {
                    let max = DATA_CHUNK.min(allowed).min((limit - sent) as usize);
                    let (from, head, tail) = terminal.ring.slices(sent, max);
                    let len = head.len() + tail.len();
                    if len == 0 {
                        break;
                    }
                    let offset = from.to_le_bytes();
                    let frame =
                        wire::encode_parts(Kind::Data, 0, *chan, &[&offset[..], head, tail]);
                    link.push(*chan, frame, Vec::new());
                    allowed -= len;
                    budget = budget.saturating_sub(len);
                    sent = from + len as u64;
                }
                terminal.sent = Some(sent);
                if sent >= terminal.ring.end() && !terminal.exit_sent && terminal.ended() {
                    let (kind, code) = terminal.status.unwrap_or(ExitStatus::Unobserved).encode();
                    let payload = Out::default().u8(kind).i32(code).u64(terminal.ring.end()).0;
                    link.push(*chan, wire::encode(Kind::Exit, *chan, &payload), Vec::new());
                    terminal.exit_sent = true;
                }
            }
        }
        if !self.flush_link() {
            self.drop_link(LinkDrop::Lost);
        }
    }

    fn queue(&mut self, kind: Kind, chan: u32, payload: &[u8], fds: Vec<Arc<OwnedFd>>) {
        self.queue_flagged(kind, 0, chan, payload, fds);
    }

    fn queue_flagged(
        &mut self,
        kind: Kind,
        flags: u16,
        chan: u32,
        payload: &[u8],
        fds: Vec<Arc<OwnedFd>>,
    ) {
        if let Some(link) = self.link.as_mut() {
            let frame = wire::encode_with_fds(kind, flags, chan, payload, fds.len());
            link.push(chan, frame, fds);
        }
    }

    /// Write until would-block: partial frame, small, bulk. False: lost.
    fn flush_link(&mut self) -> bool {
        let Some(link) = self.link.as_mut() else { return true };
        loop {
            if link.current.is_none() {
                link.current = link.next();
            }
            let Some(frame) = link.current.as_mut() else { return true };
            // The descriptors go with the frame's first byte.
            let fds: Vec<RawFd> = if frame.written == 0 {
                frame.fds.iter().map(|fd| fd.as_raw_fd()).collect()
            } else {
                Vec::new()
            };
            let rest = frame.bytes.get(frame.written..).unwrap_or_default();
            match wire::send_with_fds(link.stream.as_raw_fd(), rest, &fds) {
                Ok(n) => {
                    if n > 0 {
                        frame.fds.clear();
                    }
                    frame.written += n;
                    link.out_bytes -= n;
                    if frame.written < frame.bytes.len() {
                        return true;
                    }
                    link.current = None;
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return true,
                Err(_) => return false,
            }
        }
    }
}

impl Terminal {
    fn new(id: [u8; 16], master: OwnedFd, pid: libc::pid_t, own_child: bool, base: u64) -> Self {
        Self::with_ring(id, master, pid, own_child, Ring::new(base, RING_BYTES))
    }

    /// A terminal whose output continues `ring` (a dead holder's segment).
    fn with_ring(
        id: [u8; 16],
        master: OwnedFd,
        pid: libc::pid_t,
        own_child: bool,
        ring: Ring,
    ) -> Self {
        let base = ring.end();
        Self {
            id,
            master: Arc::new(master),
            pid,
            own_child,
            starting: None,
            ring,
            status: None,
            eof: false,
            exit_sent: false,
            sent: None,
            held: None,
            acked: base,
            closing: false,
            input: VecDeque::new(),
            kill_at: None,
            prologue: Vec::new(),
            prologue_base: base,
            strikes: Vec::new(),
        }
    }

    /// Master, plus the shared ring segment if `rings`. Shared handles,
    /// not dups: open until the frame is written, and cost no descriptor.
    fn descriptors(&self, rings: bool) -> Vec<Arc<OwnedFd>> {
        let mut fds = vec![self.master.clone()];
        if rings && let Some(segment) = self.ring.segment() {
            fds.push(segment.clone());
        }
        fds
    }

    /// Child gone (or adopted) and output drained; never before its start
    /// report (a failed start isn't ended).
    fn ended(&self) -> bool {
        self.starting.is_none() && self.eof && (self.status.is_some() || !self.own_child)
    }

    /// Readable now: attached or held, up to [`UNSENT_HIGH_WATER`]
    /// unsent; else unbounded (ring keeps newest).
    fn room(&self) -> usize {
        match self.sent.or(self.held) {
            Some(sent) => {
                let unsent = self.ring.end().saturating_sub(sent);
                UNSENT_HIGH_WATER.saturating_sub(usize::try_from(unsent).unwrap_or(usize::MAX))
            }
            None => usize::MAX,
        }
    }

    /// Credit limit when acking (wire v2).
    fn send_limit(&self, credit: bool) -> u64 {
        if credit { self.acked.saturating_add(wire::CREDIT_WINDOW) } else { u64::MAX }
    }

    /// A GAP, credited output or EXIT is due; nothing before SPAWNED.
    fn sendable(&self, credit: bool) -> bool {
        self.starting.is_none()
            && self.sent.is_some_and(|sent| {
                let end = self.ring.end();
                sent < self.ring.oldest()
                    || (sent < end && sent < self.send_limit(credit))
                    || (sent >= end && !self.exit_sent && self.ended())
            })
    }

    /// SIGHUP, then SIGTERM, to its groups.
    fn hang_up(&self) {
        for signal in [libc::SIGHUP, libc::SIGTERM] {
            pty::signal_terminal(self.pid, self.master.as_raw_fd(), signal);
        }
    }

    /// Signal the unexec'd child directly: before `setsid` it leads no group,
    /// so group signals miss it. Unreaped, its pid is still ours.
    fn signal_starting_child(&self, signal: libc::c_int) {
        if self.starting.is_some() && self.status.is_none() {
            // SAFETY: signals this holder's own child, not reaped yet.
            unsafe { libc::kill(self.pid, signal) };
        }
    }

    /// Record a link that ended while it streamed this terminal.
    fn strike(&mut self, now: Instant) {
        self.strikes.retain(|at| now.saturating_duration_since(*at) < STRIKE_WINDOW);
        self.strikes.push(now);
    }

    /// Whether recent streams of this terminal kept ending without DETACH.
    fn poisoned(&self, now: Instant) -> bool {
        self.strikes.iter().filter(|at| now.saturating_duration_since(**at) < STRIKE_WINDOW).count()
            >= POISON_STRIKES
    }
}

/// [`wire::FLAG_RING`] when `fds` carries a ring segment after the master.
fn ring_flag(fds: &[Arc<OwnedFd>]) -> u16 {
    if fds.len() > 1 { wire::FLAG_RING } else { 0 }
}

fn pollfd(fd: RawFd, events: libc::c_short) -> libc::pollfd {
    libc::pollfd { fd, events, revents: 0 }
}

/// Non-blocking check: bytes or closed slaves.
fn readable_now(master: RawFd) -> bool {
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

fn constant_time_eq(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// The peer runs as this process's user (the threat model: other users only).
fn same_user(stream: &UnixStream) -> bool {
    peer_uid(stream.as_raw_fd()).is_some_and(|uid| {
        // SAFETY: getuid has no failure mode.
        uid == unsafe { libc::getuid() }
    })
}

#[cfg(any(target_os = "macos", target_os = "freebsd"))]
fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: out-pointers to live locals.
    (unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } == 0).then_some(uid)
}

/// The executable of process `pid`, for the signals log.
#[cfg(target_vendor = "apple")]
fn program_of(pid: i32) -> Option<String> {
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the buffer is PROC_PIDPATHINFO_MAXSIZE bytes.
    let len = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    buffer.truncate(usize::try_from(len).ok().filter(|len| *len > 0)?);
    Some(String::from_utf8_lossy(&buffer).into_owned())
}

#[cfg(target_os = "linux")]
fn program_of(pid: i32) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|path| path.display().to_string())
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
fn program_of(_pid: i32) -> Option<String> {
    None
}

/// The pid of the process at the other end of a Unix socket.
#[cfg(target_vendor = "apple")]
fn peer_pid(fd: RawFd) -> Option<i32> {
    let mut pid: libc::pid_t = 0;
    let mut len = size_of::<libc::pid_t>() as libc::socklen_t;
    // SAFETY: LOCAL_PEERPID fills one pid_t.
    let ok = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast(),
            &mut len,
        )
    } == 0;
    (ok && pid > 0).then_some(pid)
}

#[cfg(target_os = "linux")]
fn peer_pid(fd: RawFd) -> Option<i32> {
    // SAFETY: zeroed ucred is a valid out-buffer.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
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
    (ok && cred.pid > 0).then_some(cred.pid)
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
fn peer_pid(_fd: RawFd) -> Option<i32> {
    None
}

#[cfg(target_os = "linux")]
fn peer_uid(fd: RawFd) -> Option<libc::uid_t> {
    // SAFETY: zeroed ucred is a valid out-buffer.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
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

#[path = "holder_suspend.rs"]
mod suspend_frames;

#[cfg(test)]
#[path = "holder_orphan_since_tests.rs"]
mod orphan_since_tests;
