//! Linux: inotify with masks that leave out opens, reads and read-only
//! closes. notify 8 adds IN_OPEN to every watch, so a watched busy directory
//! (/etc while /etc/cmux is missing: every exec opens /etc/ld.so.cache) woke
//! its thread on each process start, and the daemon's own reads of its
//! settings file queued events too. With these masks the kernel queues
//! nothing for an open, so an idle daemon does not wake.
//!
//! A directory watch cannot name an entry: the kernel queues its events for
//! every entry, and an event the watch thread drops is still a wake of that
//! thread. So a directory is watched only for its entries being created,
//! removed or renamed, and each watched regular file has a watch of its own
//! (of the file, not of its directory) for a close after a write and a
//! metadata change, as on macOS (`kqueue.rs`). A write, a close or a
//! metadata change of any other entry queues nothing: another program's busy
//! log beside a watched file (Codex appends to ~/.codex several times a
//! second) does not wake the daemon. IN_MODIFY is left out: a writer that
//! keeps the file open is seen when it closes it. A watched name that is not
//! a regular file (a folder, a socket, a FIFO, a device) has no watch of its
//! own: its entry being made, removed or renamed hints; a metadata change of
//! it does not, and neither does a write through a FIFO or a device, nor the
//! close after it, unless its directory has those events for a file that
//! got no watch (the next paragraph).
//!
//! A file that may exist and got no watch of its own (inotify refuses a file
//! the process may not read, a folder that may not be searched hides its
//! names, the user's watches can run out) is seen through its directory:
//! that directory's watch then also has the close and metadata events, for
//! each of its entries.
//!
//! A watch's mask only grows: each add has IN_MASK_ADD, and no call takes a
//! bit away from a watch that exists. A call that sets a mask goes through a
//! path, the path can name another inode by then (a link that another
//! program points elsewhere), and for the time of that call a watch would be
//! without a bit that it needs: an event in that time is lost. So a
//! directory that got the close and metadata events keeps them until its
//! watch goes (the directory is removed or replaced, or the watcher ends),
//! also after its file has a watch of its own.
//!
//! [`super::Watcher::start_with_writes`] adds IN_MODIFY to each file's own
//! watch, so a write that its writer keeps open (a database's write-ahead
//! log) hints.
//!
//! A file's watch is on the file that was at its name when it was armed.
//! When the name gets another file (a save by rename, a delete and create),
//! the directory's event counts, and `run` arms the watches again before it
//! hints: the consumer reads after the new file is watched, so no write to it
//! is missed. A watched name that is a symbolic link is followed: the watch
//! is on the file it names, wherever that is.
//!
//! The process has one inotify descriptor for all its watchers (the
//! hub). The kernel allows each user 128 of them by default
//! (fs.inotify.max_user_instances), for all of the user's programs, and a
//! daemon had one per watcher (settings, keybindings, projects, the acpmux
//! socket, ...): with the instances gone, the watch of the acpmux socket
//! could not be armed and agent chat notices fell back to a connect every
//! 10 s for good (cmux_next_ daemon tests, 2026-11-28: parallel test daemons
//! on one CI runner ran out). One thread reads the hub's descriptor and
//! forwards each event to the watchers that hold its watch and asked for its
//! kind (the kernel has one watch, and one mask, for an inode in a
//! descriptor, whoever added it), one packet per read for each, over a
//! socket of each watcher's own; a watch is removed when the last watcher
//! that holds it lets it go. Each watcher's thread waits in `poll` on its
//! socket and on a stop socket; dropping the handle closes the stop socket's
//! other end. An event that nobody asked for wakes only the hub's thread.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::{CString, OsStr, OsString, c_char, c_int, c_short, c_ulong};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use super::{MAX_DELAY, Plan, QUIET};

// <sys/inotify.h> and <poll.h>; the values are the same on every Linux
// architecture Rust targets except the O_CLOEXEC-based IN_CLOEXEC, which
// differs only on alpha, sparc and parisc.
const IN_MODIFY: u32 = 0x0000_0002;
const IN_ATTRIB: u32 = 0x0000_0004;
const IN_CLOSE_WRITE: u32 = 0x0000_0008;
const IN_MOVED_FROM: u32 = 0x0000_0040;
const IN_MOVED_TO: u32 = 0x0000_0080;
const IN_CREATE: u32 = 0x0000_0100;
const IN_DELETE: u32 = 0x0000_0200;
const IN_DELETE_SELF: u32 = 0x0000_0400;
const IN_MOVE_SELF: u32 = 0x0000_0800;
const IN_UNMOUNT: u32 = 0x0000_2000;
const IN_Q_OVERFLOW: u32 = 0x0000_4000;
const IN_IGNORED: u32 = 0x0000_8000;
const IN_ONLYDIR: u32 = 0x0100_0000;
const IN_MASK_ADD: u32 = 0x2000_0000;
const IN_CLOEXEC: c_int = 0o2_000_000;
const POLLIN: c_short = 0x001;
const POLLERR: c_short = 0x008;
const POLLHUP: c_short = 0x010;
const POLLNVAL: c_short = 0x020;
// <sys/socket.h>: the same on every Linux architecture (SOCK_CLOEXEC is
// O_CLOEXEC, as IN_CLOEXEC is).
const AF_UNIX: c_int = 1;
const SOCK_SEQPACKET: c_int = 5;
const SOCK_CLOEXEC: c_int = IN_CLOEXEC;
const MSG_DONTWAIT: c_int = 0x40;
const MSG_NOSIGNAL: c_int = 0x4000;
/// Event kinds the kernel queues whatever the mask asked: each watcher that
/// holds the watch gets them.
const ALWAYS: u32 = IN_UNMOUNT | IN_Q_OVERFLOW | IN_IGNORED;
/// How long the hub waits before it tries again to tell a watcher whose
/// socket was full that it missed events.
const LOST_RETRY: Duration = Duration::from_millis(100);

/// A directory that holds a watched file: its entries being created, removed
/// or renamed, and the directory itself going away. Nothing an entry that
/// stays in place can cause.
const FILE_DIR_MASK: u32 = IN_MOVED_FROM
    | IN_MOVED_TO
    | IN_CREATE
    | IN_DELETE
    | IN_DELETE_SELF
    | IN_MOVE_SELF
    | IN_ONLYDIR;
/// A watched regular file itself: a close after a write and a metadata
/// change. Also added to the directory's watch when one of its watched
/// names cannot have a watch of its own (`Watches::arm_files`).
const FILE_MASK: u32 = IN_CLOSE_WRITE | IN_ATTRIB;
/// The nearest existing ancestor of a missing directory: only an entry
/// appearing (the missing directory) or the ancestor itself going away.
const ANCESTOR_MASK: u32 = IN_CREATE | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR;

/// The fixed part of `struct inotify_event`: wd, mask, cookie, len.
const EVENT_HEADER: usize = 16;

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: c_short,
    revents: c_short,
}

unsafe extern "C" {
    safe fn inotify_init1(flags: c_int) -> c_int;
    fn inotify_add_watch(fd: c_int, path: *const c_char, mask: u32) -> c_int;
    safe fn inotify_rm_watch(fd: c_int, wd: c_int) -> c_int;
    fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: c_int) -> c_int;
    fn socketpair(domain: c_int, kind: c_int, protocol: c_int, fds: *mut c_int) -> c_int;
    fn send(fd: c_int, buffer: *const u8, length: usize, flags: c_int) -> isize;
}

pub(super) struct Handle {
    stop: Option<UnixStream>,
    thread: Option<JoinHandle<()>>,
}

pub(super) fn start(
    files: Vec<PathBuf>,
    writes: bool,
    mut on_hint: impl FnMut() + Send + 'static,
) -> notify::Result<Handle> {
    let mut watches = Watches::shared(writes).map_err(notify::Error::io)?;
    watches.rearm(&files).map_err(notify::Error::io)?;
    let (stop, stopped) = UnixStream::pair().map_err(notify::Error::io)?;
    let thread = std::thread::Builder::new()
        .name("cmux-config-watch".to_string())
        .spawn(move || {
            on_hint();
            run(&mut watches, &stopped, &files, &mut on_hint);
        })
        .map_err(notify::Error::io)?;
    Ok(Handle { stop: Some(stop), thread: Some(thread) })
}

impl Drop for Handle {
    fn drop(&mut self) {
        // Closing this end makes the thread's poll return.
        self.stop.take();
        if let Some(thread) = self.thread.take() {
            // The last owner may drop the watcher from its own callback.
            if thread.thread().id() != std::thread::current().id() {
                let _ = thread.join();
            }
        }
    }
}

struct Watches {
    /// What `run` waits on and reads: the inotify descriptor itself
    /// ([`Kernel::Own`]), or this watcher's socket from the hub.
    file: File,
    kernel: Kernel,
    /// Watched path (a directory, or a watched file itself) -> (watch
    /// descriptor, the mask the last rearm asked of it; the kernel's mask
    /// can hold more, because a mask only grows).
    by_dir: BTreeMap<PathBuf, (c_int, u32)>,
    /// Watch descriptor -> the entry names that matter in its directory
    /// (a file's own watch: the empty name its events carry).
    names: HashMap<c_int, BTreeSet<OsString>>,
    /// Each watched regular file's own watch also has IN_MODIFY.
    writes: bool,
    /// `note_fault` wrote its line.
    fault_noted: bool,
}

/// The watches of one `Watches::rearm`.
#[derive(Default)]
struct Pass {
    /// The next `Watches::by_dir`.
    armed: BTreeMap<PathBuf, (c_int, u32)>,
    /// Watch descriptor -> the mask and the names this pass asked of it. Two
    /// planned paths can be one inode (a link to a planned directory): the
    /// kernel has one watch for an inode, so both paths' names count in it.
    asked: HashMap<c_int, (u32, BTreeSet<OsString>)>,
}

enum Wake {
    Events,
    Timeout,
    Stop,
}

fn run(watches: &mut Watches, stop: &UnixStream, files: &[PathBuf], on_hint: &mut impl FnMut()) {
    let mut buffer = vec![0u8; 64 * 1024];
    loop {
        match wait(watches.file.as_raw_fd(), stop.as_raw_fd(), None) {
            Wake::Stop => return,
            Wake::Timeout => continue,
            Wake::Events => {}
        }
        match watches.read(&mut buffer) {
            Err(_) => return,
            Ok(false) => continue,
            Ok(true) => {}
        }
        // One hint per burst: wait until the events stop for QUIET.
        let started = Instant::now();
        loop {
            let left = MAX_DELAY.saturating_sub(started.elapsed()).min(QUIET);
            if left.is_zero() {
                break;
            }
            match wait(watches.file.as_raw_fd(), stop.as_raw_fd(), Some(left)) {
                Wake::Stop => return,
                Wake::Timeout => break,
                Wake::Events => {
                    if watches.read(&mut buffer).is_err() {
                        return;
                    }
                }
            }
        }
        // A directory that appeared or vanished moves the watch, and a
        // watched name that got another file gets its watch. Before the
        // hint: the consumer then reads a file that is already watched.
        let _ = watches.rearm(files);
        on_hint();
    }
}

/// Blocks until `events` is readable, `stop` is closed or `timeout` passes.
fn wait(events: RawFd, stop: RawFd, timeout: Option<Duration>) -> Wake {
    let mut fds = [
        PollFd { fd: events, events: POLLIN, revents: 0 },
        PollFd { fd: stop, events: POLLIN, revents: 0 },
    ];
    let millis = timeout
        .map_or(-1, |timeout| c_int::try_from(timeout.as_millis().max(1)).unwrap_or(c_int::MAX));
    // SAFETY: `fds` is a live array of two pollfd structs and nfds is its
    // length; poll only writes their revents fields.
    let ready = unsafe { poll(fds.as_mut_ptr(), fds.len() as c_ulong, millis) };
    if ready < 0 {
        return match io::Error::last_os_error().kind() {
            io::ErrorKind::Interrupted => Wake::Timeout,
            _ => Wake::Stop,
        };
    }
    let [watch, stopper] = &fds;
    if stopper.revents != 0 || watch.revents & (POLLERR | POLLHUP | POLLNVAL) != 0 {
        Wake::Stop
    } else if watch.revents & POLLIN != 0 {
        Wake::Events
    } else {
        Wake::Timeout
    }
}

impl Watches {
    /// A new inotify descriptor of its own with no watch yet (the tests: what
    /// the kernel queues for one watcher's watches).
    #[cfg(test)]
    fn new(writes: bool) -> io::Result<Self> {
        Ok(Self::with(new_inotify()?, Kernel::Own, writes))
    }

    /// No watch yet, on the process's one inotify descriptor.
    fn shared(writes: bool) -> io::Result<Self> {
        let hub = Hub::get()?;
        let (id, file) = hub.subscribe()?;
        Ok(Self::with(file, Kernel::Shared { hub, id }, writes))
    }

    fn with(file: File, kernel: Kernel, writes: bool) -> Self {
        Self {
            file,
            kernel,
            by_dir: BTreeMap::new(),
            names: HashMap::new(),
            writes,
            fault_noted: false,
        }
    }

    /// The inotify descriptor the watches are on.
    fn inotify(&self) -> RawFd {
        match &self.kernel {
            Kernel::Own => self.file.as_raw_fd(),
            Kernel::Shared { hub, .. } => hub.file.as_raw_fd(),
        }
    }

    /// Lets watch `wd` go: the kernel's watch is removed when no other
    /// watcher on the hub holds it.
    fn remove(&self, wd: c_int) {
        match &self.kernel {
            Kernel::Own => {
                inotify_rm_watch(self.file.as_raw_fd(), wd);
            }
            Kernel::Shared { hub, id } => hub.release(*id, wd),
        }
    }

    /// Reads the queued events; true when one of them matters.
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<bool> {
        let length = loop {
            match (&self.file).read(buffer) {
                Ok(length) => break length,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        };
        let mut relevant = false;
        let mut rest = buffer.get(..length).unwrap_or_default();
        while let Some((header, tail)) = rest.split_first_chunk::<EVENT_HEADER>() {
            let [w0, w1, w2, w3, m0, m1, m2, m3, _, _, _, _, l0, l1, l2, l3] = *header;
            let wd = c_int::from_ne_bytes([w0, w1, w2, w3]);
            let mask = u32::from_ne_bytes([m0, m1, m2, m3]);
            let name_length = u32::from_ne_bytes([l0, l1, l2, l3]) as usize;
            let Some((name, next)) = tail.split_at_checked(name_length) else { break };
            rest = next;
            // The name is NUL-padded.
            let end = name.iter().position(|byte| *byte == 0).unwrap_or(name.len());
            let name = OsStr::from_bytes(name.get(..end).unwrap_or_default());
            relevant |= self.note(wd, mask, name);
        }
        Ok(relevant)
    }

    /// Whether one event matters; forgets a watch the kernel ended.
    fn note(&mut self, wd: c_int, mask: u32, name: &OsStr) -> bool {
        if mask & IN_Q_OVERFLOW != 0 {
            return true;
        }
        if mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF) != 0 {
            // A moved directory keeps its watch under the old inode; drop it
            // so the next rearm watches whatever is at the path now.
            return self.forget(wd, mask & IN_MOVE_SELF != 0);
        }
        self.names.get(&wd).is_some_and(|names| names.contains(name))
    }

    /// Drops the record of watch `wd` (and the kernel watch when `remove`);
    /// false when `wd` is not a current watch (a watch this side removed).
    fn forget(&mut self, wd: c_int, remove: bool) -> bool {
        if self.names.remove(&wd).is_none() {
            return false;
        }
        self.by_dir.retain(|_, (watch, _)| *watch != wd);
        if remove {
            self.remove(wd);
        }
        true
    }

    /// Points the watches at the directories of the current plan. Every
    /// planned directory is added again (the kernel returns the same watch
    /// for the same inode), so a directory replaced at the same path is
    /// watched even when its old inode's IN_DELETE_SELF is late or lost. A
    /// directory is watched before its names, so a name that appears in
    /// between is an event of the directory. A directory that cannot be
    /// watched (no permission) is skipped; the error is returned only when no
    /// directory is watched.
    fn rearm(&mut self, files: &[PathBuf]) -> io::Result<()> {
        let plan = Plan::of(files);
        let mut first_error = None;
        let mut pass = Pass::default();
        for (dir, interest) in plan.0 {
            let mask = if interest.holds_file { FILE_DIR_MASK } else { ANCESTOR_MASK };
            match self.arm(&dir, mask, &interest.names, &mut pass) {
                Ok(_) => {
                    if interest.holds_file && !self.arm_files(&dir, &interest.names, &mut pass) {
                        // More bits for the watch `dir` has, which needs no
                        // new watch. When it fails, the entry events stay
                        // watched.
                        let _ = self.arm(&dir, mask | FILE_MASK, &interest.names, &mut pass);
                    }
                }
                Err(error) => {
                    first_error.get_or_insert(error);
                }
            }
        }
        let Pass { armed, asked } = pass;
        // Then drop the watches no longer wanted (only after the new ones
        // are in place, so a file is never left without a watch).
        let kept: BTreeSet<c_int> = armed.values().map(|(wd, _)| *wd).collect();
        let dropped: BTreeSet<c_int> = std::mem::replace(&mut self.by_dir, armed)
            .into_values()
            .map(|(wd, _)| wd)
            .chain(asked.into_keys())
            .filter(|wd| !kept.contains(wd))
            .collect();
        for wd in dropped {
            self.names.remove(&wd);
            self.remove(wd);
        }
        match first_error {
            Some(error) if self.by_dir.is_empty() => Err(error),
            _ => Ok(()),
        }
    }

    /// Watches `path` for `mask` and counts its events that carry one of
    /// `names`, together with what this pass already asked of the same inode
    /// (the kernel has one mask, and `names` has one set, for a watch).
    ///
    /// The mask is only added to the one the inode's watch has (IN_MASK_ADD),
    /// and nothing takes a bit away later (the module's text says why).
    fn arm(
        &mut self,
        path: &Path,
        mask: u32,
        names: &BTreeSet<OsString>,
        pass: &mut Pass,
    ) -> io::Result<c_int> {
        let wd = self.add_watch(path, mask | IN_MASK_ADD)?;
        let (mut mask, mut names) = (mask, names.clone());
        if let Some((asked, counted)) = pass.asked.get(&wd) {
            mask |= asked;
            names.extend(counted.iter().cloned());
        }
        self.names.insert(wd, names.clone());
        pass.asked.insert(wd, (mask, names));
        pass.armed.insert(path.to_path_buf(), (wd, mask));
        Ok(wd)
    }

    /// Gives each of `names` in `dir` that is a regular file now a watch of
    /// its own (`FILE_MASK`, with IN_MODIFY when `writes`), following a
    /// symbolic link. A socket, a folder or a missing name has none: its
    /// entry in `dir` is what matters. A file replaced by rename changes an
    /// entry of `dir`, whose watch then rearms and watches the new file.
    ///
    /// False when a file that may exist got no watch: the look at the name
    /// failed for a cause other than "no such name" (a folder that may not be
    /// searched hides its names), or inotify refused it (a file the process
    /// may not read; no watch left for the user). The caller then watches
    /// `dir` for the same events, as for each of its entries.
    fn arm_files(&mut self, dir: &Path, names: &BTreeSet<OsString>, pass: &mut Pass) -> bool {
        // A file's own events carry no name.
        let own = BTreeSet::from([OsString::new()]);
        let mask = if self.writes { FILE_MASK | IN_MODIFY } else { FILE_MASK };
        let mut all = true;
        for name in names {
            let path = dir.join(name);
            let armed = match std::fs::metadata(&path) {
                Ok(metadata) if metadata.is_file() => self.arm(&path, mask, &own, pass).map(|_| ()),
                Ok(_) => Ok(()),
                Err(error) => Err(error),
            };
            match armed {
                Ok(()) => {}
                // No such name (or gone since the look): an entry event of
                // `dir` says when there is one.
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => {
                    all = false;
                    self.note_fault(&path, &error);
                }
            }
        }
        all
    }

    /// Writes one line, one time for this watcher, when a name got no watch
    /// of its own for a cause other than its mode (the user's inotify watches
    /// ran out: ENOSPC). Its directory is then watched for each entry, so the
    /// writes of other programs there wake this thread again.
    fn note_fault(&mut self, path: &Path, error: &io::Error) {
        if error.kind() == io::ErrorKind::PermissionDenied
            || std::mem::replace(&mut self.fault_noted, true)
        {
            return;
        }
        eprintln!(
            "cmux-config: watch: no watch for {}: {error}; its folder is watched for every entry",
            path.display()
        );
    }

    /// Adds the watch on `path` (a directory, or a watched file itself). The
    /// callers pass IN_MASK_ADD, so the mask of a watch its inode has only
    /// grows.
    fn add_watch(&self, path: &Path, mask: u32) -> io::Result<c_int> {
        let path = CString::new(path.as_os_str().as_bytes())
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
        let add = || {
            // SAFETY: `path` is a NUL-terminated string that outlives the call.
            let wd = unsafe { inotify_add_watch(self.inotify(), path.as_ptr(), mask) };
            if wd < 0 { Err(io::Error::last_os_error()) } else { Ok(wd) }
        };
        match &self.kernel {
            Kernel::Own => add(),
            // Added and held under the hub's lock: the hub's thread forwards
            // the first event of the watch to this watcher.
            Kernel::Shared { hub, id } => {
                let mut state = hub.lock();
                let wd = add()?;
                *state.holders.entry(wd).or_default().entry(*id).or_default() |=
                    mask & !(IN_MASK_ADD | IN_ONLYDIR);
                Ok(wd)
            }
        }
    }
}

impl Drop for Watches {
    fn drop(&mut self) {
        if let Kernel::Shared { hub, id } = &self.kernel {
            hub.unsubscribe(*id);
        }
    }
}

/// The inotify descriptor of a [`Watches`].
enum Kernel {
    /// Its own: [`Watches::file`] is the descriptor (the tests).
    #[cfg_attr(not(test), allow(dead_code))]
    Own,
    /// The hub's; [`Watches::file`] reads what the hub forwards to `id`.
    Shared { hub: Arc<Hub>, id: u64 },
}

/// The process's one inotify descriptor (the module's text says why).
struct Hub {
    file: File,
    state: Mutex<HubState>,
}

#[derive(Default)]
struct HubState {
    /// Watch descriptor -> each watcher that holds it, with the event kinds
    /// it asked of it (they only grow, as a watch's mask does).
    holders: HashMap<c_int, HashMap<u64, u32>>,
    /// Watcher -> the hub's end of its socket.
    watchers: HashMap<u64, Forward>,
    next_id: u64,
    /// The hub's thread ended (a read of the descriptor failed): the next
    /// watcher gets a new hub.
    ended: bool,
}

struct Forward {
    socket: OwnedFd,
    /// A packet did not fit in the socket: the watcher gets an overflow, as
    /// the kernel's own queue gives when it is full.
    lost: bool,
}

/// The hub that new watchers join.
static HUB: Mutex<Option<Arc<Hub>>> = Mutex::new(None);

fn new_inotify() -> io::Result<File> {
    let fd = inotify_init1(IN_CLOEXEC);
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `fd` is a new descriptor from inotify_init1 that nothing else
    // owns; the File closes it.
    Ok(File::from(unsafe { OwnedFd::from_raw_fd(fd) }))
}

impl Hub {
    /// The process's hub, started on first use. A failed start is not kept:
    /// the next watcher tries again (another program may have let an
    /// instance go).
    fn get() -> io::Result<Arc<Self>> {
        let mut current = HUB.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hub) = current.as_ref().filter(|hub| !hub.lock().ended) {
            return Ok(hub.clone());
        }
        let hub = Arc::new(Self { file: new_inotify()?, state: Mutex::default() });
        let reader = hub.clone();
        std::thread::Builder::new()
            .name("cmux-config-inotify".to_string())
            .spawn(move || reader.run())?;
        *current = Some(hub.clone());
        Ok(hub)
    }

    fn lock(&self) -> MutexGuard<'_, HubState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A new watcher: its id and its end of the socket the hub forwards on.
    fn subscribe(&self) -> io::Result<(u64, File)> {
        let mut fds: [c_int; 2] = [-1, -1];
        // SAFETY: `fds` is a live array of two ints, which socketpair fills.
        if unsafe { socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, fds.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let [own, forward] = fds;
        // SAFETY: both are new descriptors from socketpair that nothing else
        // owns.
        let (own, forward) = unsafe { (OwnedFd::from_raw_fd(own), OwnedFd::from_raw_fd(forward)) };
        let mut state = self.lock();
        if state.ended {
            // `forward` is dropped: the watcher's thread sees the hang-up.
            return Ok((u64::MAX, File::from(own)));
        }
        let id = state.next_id;
        state.next_id = state.next_id.saturating_add(1);
        state.watchers.insert(id, Forward { socket: forward, lost: false });
        Ok((id, File::from(own)))
    }

    /// Watcher `id` lets watch `wd` go.
    fn release(&self, id: u64, wd: c_int) {
        let mut state = self.lock();
        let Some(holders) = state.holders.get_mut(&wd) else { return };
        holders.remove(&id);
        if holders.is_empty() {
            state.holders.remove(&wd);
            inotify_rm_watch(self.file.as_raw_fd(), wd);
        }
    }

    /// Watcher `id` ended: its watches go, unless another watcher holds them.
    fn unsubscribe(&self, id: u64) {
        let mut state = self.lock();
        state.watchers.remove(&id);
        let fd = self.file.as_raw_fd();
        state.holders.retain(|wd, holders| {
            holders.remove(&id);
            let held = !holders.is_empty();
            if !held {
                inotify_rm_watch(fd, *wd);
            }
            held
        });
    }

    /// Reads the descriptor and forwards each event, for the life of the
    /// process (or until a read fails).
    fn run(&self) {
        let mut buffer = vec![0u8; 64 * 1024];
        let mut packets: HashMap<u64, Vec<u8>> = HashMap::new();
        loop {
            let lost = self.lock().watchers.values().any(|forward| forward.lost);
            match wait_one(self.file.as_raw_fd(), lost.then_some(LOST_RETRY)) {
                Wake::Stop => break,
                Wake::Timeout => {
                    self.forward(&mut packets);
                    continue;
                }
                Wake::Events => {}
            }
            let length = match (&self.file).read(&mut buffer) {
                Ok(length) => length,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            };
            let mut state = self.lock();
            let mut rest = buffer.get(..length).unwrap_or_default();
            while let Some((header, tail)) = rest.split_first_chunk::<EVENT_HEADER>() {
                let [w0, w1, w2, w3, m0, m1, m2, m3, _, _, _, _, l0, l1, l2, l3] = *header;
                let wd = c_int::from_ne_bytes([w0, w1, w2, w3]);
                let mask = u32::from_ne_bytes([m0, m1, m2, m3]);
                let name_length = u32::from_ne_bytes([l0, l1, l2, l3]) as usize;
                let Some(record) = rest.get(..EVENT_HEADER.saturating_add(name_length)) else {
                    break;
                };
                rest = tail.get(name_length..).unwrap_or_default();
                if mask & IN_Q_OVERFLOW != 0 {
                    for id in state.watchers.keys() {
                        packets.entry(*id).or_default().extend_from_slice(record);
                    }
                    continue;
                }
                let Some(holders) = state.holders.get(&wd) else { continue };
                for (id, asked) in holders {
                    if mask & (asked | ALWAYS) != 0 {
                        packets.entry(*id).or_default().extend_from_slice(record);
                    }
                }
                if mask & IN_IGNORED != 0 {
                    // The kernel ended the watch: no one holds it now.
                    state.holders.remove(&wd);
                }
            }
            drop(state);
            self.forward(&mut packets);
        }
        let mut state = self.lock();
        state.ended = true;
        // Each watcher's thread sees its socket hang up and ends.
        state.watchers.clear();
    }

    /// Sends each watcher its packet; one that does not fit is lost and
    /// becomes an overflow, sent before the next packet (or on its own).
    fn forward(&self, packets: &mut HashMap<u64, Vec<u8>>) {
        let mut state = self.lock();
        for (id, forward) in &mut state.watchers {
            let mut packet = packets.remove(id).unwrap_or_default();
            if forward.lost {
                // wd -1, IN_Q_OVERFLOW, no cookie, no name: the kernel's own.
                let overflow: Vec<u8> = (-1 as c_int)
                    .to_ne_bytes()
                    .into_iter()
                    .chain(IN_Q_OVERFLOW.to_ne_bytes())
                    .chain([0u8; 8])
                    .collect();
                packet.splice(0..0, overflow);
            }
            if packet.is_empty() {
                continue;
            }
            // SAFETY: `packet` is live for the call and `length` is its length.
            let sent = unsafe {
                send(
                    forward.socket.as_raw_fd(),
                    packet.as_ptr(),
                    packet.len(),
                    MSG_DONTWAIT | MSG_NOSIGNAL,
                )
            };
            // A full socket (or another failure) loses the packet: the
            // overflow says so. A watcher that ended meanwhile is dropped by
            // its unsubscribe.
            forward.lost = sent < 0
                && !matches!(
                    io::Error::last_os_error().kind(),
                    io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
                );
        }
        packets.clear();
    }
}

/// Blocks until `events` is readable or `timeout` passes; Stop when the
/// descriptor fails.
fn wait_one(events: RawFd, timeout: Option<Duration>) -> Wake {
    let mut fds = [PollFd { fd: events, events: POLLIN, revents: 0 }];
    let millis = timeout
        .map_or(-1, |timeout| c_int::try_from(timeout.as_millis().max(1)).unwrap_or(c_int::MAX));
    // SAFETY: `fds` is a live array of one pollfd struct and nfds is its
    // length; poll only writes its revents field.
    let ready = unsafe { poll(fds.as_mut_ptr(), fds.len() as c_ulong, millis) };
    if ready < 0 {
        return match io::Error::last_os_error().kind() {
            io::ErrorKind::Interrupted => Wake::Timeout,
            _ => Wake::Stop,
        };
    }
    let [watch] = &fds;
    if watch.revents & (POLLERR | POLLHUP | POLLNVAL) != 0 {
        Wake::Stop
    } else if watch.revents & POLLIN != 0 {
        Wake::Events
    } else {
        Wake::Timeout
    }
}

#[cfg(test)]
mod tests;
