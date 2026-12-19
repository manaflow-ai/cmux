//! The controller side of an agent host: start one, or adopt one a previous
//! controller started, and exchange frames with it.

use super::*;
use crate::no_panic::LockExt;
use std::ffi::OsString;
use std::sync::Arc;
#[cfg(unix)]
use tokio::net::UnixStream;
use tokio::sync::{Mutex, mpsc, oneshot};

/// How to start `__agent-host`: the acpmux binary and the arguments before the
/// host word (`cmux acp …` inside the cmux multicall binary).
#[derive(Debug, Clone)]
pub struct HostLauncher {
    pub exe: PathBuf,
    pub prefix: Vec<OsString>,
}

impl HostLauncher {
    /// This process's own binary, with the prefix it starts its daemon with
    /// (`exe` without Linux's ` (deleted)`: [`SelfCommand::current`]).
    ///
    /// [`SelfCommand::current`]: crate::self_command::SelfCommand::current
    pub fn current() -> Result<Self> {
        let this = crate::self_command::SelfCommand::current()?;
        Ok(Self { exe: this.exe, prefix: this.prefix })
    }

    /// The program [`spawn`] execs; `exe` stays the host's argv0. For this
    /// process's own binary on Linux, the open inode
    /// ([`crate::self_command::program`]): once an update replaced the file,
    /// every new chat failed with "start PATH (deleted): No such file or
    /// directory" (the app's `agent_session.refused`).
    fn program(&self) -> PathBuf {
        crate::self_command::program(&self.exe)
    }
}

/// A root-owned file whose presence starts every new agent host with no_new_privs (agents without sudo; off
/// unless an administrator creates it). The host, its harness and every tool under it then gain no
/// privilege through a setuid binary, so a lane cannot `sudo` even where its user is a sudoer. It is read at each
/// start: turning it on needs no daemon restart and leaves running sessions as they are. A file not owned by root is
/// ignored, and a lane cannot write /etc.
pub(crate) const AGENTS_NO_NEW_PRIVS_FLAG: &str = "/etc/acpmux/agents-no-new-privs";

/// Whether `flag` turns no_new_privs on: a regular file owned by root (Linux only).
pub(crate) fn agents_no_new_privs(flag: &std::path::Path) -> bool {
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::MetadataExt;
        std::fs::symlink_metadata(flag).is_ok_and(|m| m.is_file() && m.uid() == 0)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = flag;
        false
    }
}

/// prctl(PR_SET_NO_NEW_PRIVS): async-signal-safe, for a `pre_exec`.
#[cfg(target_os = "linux")]
pub(crate) fn set_no_new_privs() -> std::io::Result<()> {
    // SAFETY: prctl with integer arguments touches no Rust state.
    if unsafe { libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Start a host for `spec` and return its record once the harness runs.
///
/// The start has no time budget (P-AUSTIN B10). It ends on a signal from the
/// host: its answer on the bootstrap pipe, or the pipe's end, which only the
/// host's exit closes before it answers; or when the caller drops it, which
/// ends the host (it is still this process's child). A busy Mac makes a host
/// slow, never wrong, so time alone never ends it; a caller with a deadline
/// of its own (for example a user-facing agent-start hazard) may drop the
/// start; pooled starts themselves wait on liveness and report progress.
#[cfg(unix)]
pub async fn spawn(launcher: &HostLauncher, spec: &SpawnSpec) -> Result<HostRecord> {
    spawn_with_fds(launcher, spec, &[]).await
}

/// [`spawn`], the host inheriting `fds` as its descriptors 3, 4, ... (a replacement host of the
/// agent holder, `custody::respawn`).
#[cfg(unix)]
pub async fn spawn_with_fds(
    launcher: &HostLauncher,
    spec: &SpawnSpec,
    fds: &[std::os::fd::RawFd],
) -> Result<HostRecord> {
    // The build-session kill switch: no host and no harness (cx-9ettq).
    crate::launch_policy::refuse_if_disabled()?;
    let mut cmd = tokio::process::Command::new(launcher.program());
    cmd.arg0(&launcher.exe)
        .args(&launcher.prefix)
        .arg(HOST_ARG)
        // The host itself is inspectable by its same-uid harness child on
        // some platforms. It needs only OS identity/locale; the complete
        // child environment arrives over the private bootstrap pipe.
        .env_clear()
        .envs(crate::agent::host_environment())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(false);
    // Debug builds only: the hello-stall test seam (`host.rs`) names a folder
    // of marker files and carries no authority; release builds have no seam.
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os(super::host::HELLO_STALL_DIR_ENV) {
        cmd.env(super::host::HELLO_STALL_DIR_ENV, dir);
    }
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os(super::host::HELLO_EXIT_DIR_ENV) {
        cmd.env(super::host::HELLO_EXIT_DIR_ENV, dir);
    }
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var_os(super::host::POOLED_OWNER_WAIT_ENV) {
        cmd.env(super::host::POOLED_OWNER_WAIT_ENV, ms);
    }
    // Debug builds only: the test process whose end ends the host (`daemon/owner_exit.rs`).
    #[cfg(debug_assertions)]
    if let Some(pid) = std::env::var_os(crate::owner_exit::TEST_OWNER_PID_ENV) {
        cmd.env(crate::owner_exit::TEST_OWNER_PID_ENV, pid);
    }
    // Above every target number first, so no dup2 below overwrites a source not moved yet.
    let high: Vec<std::os::fd::OwnedFd> = fds
        .iter()
        .map(|fd| {
            // SAFETY: fcntl F_DUPFD_CLOEXEC on a descriptor the caller holds open.
            let raw = unsafe { libc::fcntl(*fd, libc::F_DUPFD_CLOEXEC, 64) };
            if raw < 0 {
                return Err(std::io::Error::last_os_error());
            }
            // SAFETY: a new descriptor owned here.
            Ok(unsafe { <std::os::fd::OwnedFd as std::os::fd::FromRawFd>::from_raw_fd(raw) })
        })
        .collect::<std::io::Result<_>>()
        .context("dup the inherited descriptors")?;
    let inherit: Vec<std::os::fd::RawFd> =
        high.iter().map(std::os::fd::AsRawFd::as_raw_fd).collect();
    let no_new_privs = agents_no_new_privs(std::path::Path::new(AGENTS_NO_NEW_PRIVS_FLAG));
    detach_host(&mut cmd, launcher.exe.as_os_str(), inherit, no_new_privs)?;
    let child = cmd
        .spawn()
        .map_err(|e| crate::agent::spawn_error(&format!("start {}", launcher.exe.display()), e))?;
    // The child has its copies.
    drop(high);
    // Until it answers, the host is ended with this start: a caller that
    // stops waiting leaves no host behind.
    let mut host = Bootstrapping::new(child)?;
    // The host moves into its own scope before the spec: it starts its
    // harness only once it has it, so the harness starts there too
    // (`scope.rs`).
    if let Some(pid) = host.pid() {
        super::scope::place(pid).await;
    }
    let bootstrap = async {
        let (stdin, stdout) = host.pipes();
        write_frame(stdin, spec).await?;
        read_frame::<_, BootstrapReply>(stdout).await
    }
    .await;
    let reply = match bootstrap {
        Ok(Some(reply)) => reply,
        // The pipe ended without an answer: only the host's exit closes it
        // before it answers. Say how it ended.
        Ok(None) => {
            let status = host.exited().await;
            return Err(match status {
                Some(status) => anyhow!("agent host exited before it was ready ({status})"),
                None => anyhow!("agent host exited before it was ready"),
            });
        }
        // A broken pipe or an unreadable answer: end the host with it.
        Err(e) => return Err(e.context("agent host start")),
    };
    // The host is not this process's child for long: reap it in the
    // background so it never lingers as a zombie of the controller.
    if let Some(mut host) = host.answered() {
        tokio::spawn(async move {
            let _ = host.wait().await;
        });
    }
    match reply {
        BootstrapReply::Ready { record } => Ok(record),
        BootstrapReply::SpawnFailed { message } => Err(anyhow!(message)),
    }
}
/// Set up `cmd` to start as an agent host: it leads its own session, so it outlives the controller and its
/// group, with `inherit` as its descriptors 3, 4, ... and, on Linux with the flag on, no_new_privs.
///
/// On macOS it is also responsible for itself: a force quit of the app the daemon was started from (cmux, a
/// terminal) signals every process that app is responsible for, and a host started by a plain fork and exec
/// inherits the daemon's responsible app, so the quit ended every agent session with it. The host is exec'd
/// by `posix_spawn(POSIX_SPAWN_SETEXEC)` with responsibility disclaimed ([`disclaimed::Exec`]). `cmd` must be
/// `env_clear`ed (every host start is): its environment is read from what `cmd` sets, and `argv0` is its argv0.
#[cfg(unix)]
pub(crate) fn detach_host(
    cmd: &mut tokio::process::Command,
    argv0: &std::ffi::OsStr,
    inherit: Vec<std::os::fd::RawFd>,
    no_new_privs: bool,
) -> Result<()> {
    #[cfg(target_os = "macos")]
    let exec =
        disclaimed::Exec::new(cmd.as_std(), argv0).context("prepare the disclaimed host exec")?;
    #[cfg(not(target_os = "macos"))]
    let _ = argv0;
    // SAFETY: setsid and dup2 are async-signal-safe and touch no Rust state. On macOS the closure ends in
    // posix_spawn(SETEXEC) with arguments, environment and attributes built before the fork: it allocates
    // nothing in the child, and on success it is the exec.
    unsafe {
        cmd.pre_exec(move || {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            for (i, fd) in inherit.iter().enumerate() {
                // dup2 leaves the copy open across exec.
                if libc::dup2(*fd, 3 + i as libc::c_int) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            #[cfg(target_os = "linux")]
            if no_new_privs {
                set_no_new_privs()?;
            }
            #[cfg(not(target_os = "linux"))]
            let _ = no_new_privs;
            let done: std::io::Result<()> = Ok(());
            // On success this is the exec, and it does not return.
            #[cfg(target_os = "macos")]
            let done = Err(exec.run());
            done
        });
    }
    Ok(())
}

/// The host's exec on macOS with responsibility disclaimed: `posix_spawn` with `POSIX_SPAWN_SETEXEC`
/// replaces the calling (forked) process as `execve` does, and `responsibility_spawnattrs_setdisclaim`
/// makes the new image responsible for itself.
#[cfg(target_os = "macos")]
pub(crate) mod disclaimed {
    use std::ffi::{CString, OsStr};
    use std::os::unix::ffi::OsStrExt;

    /// `<spawn.h>`: posix_spawn behaves as execve.
    const POSIX_SPAWN_SETEXEC: libc::c_short = 0x0040;

    unsafe extern "C" {
        // libSystem (macOS 10.14+), as Chromium and WebKit call it for their helpers.
        fn responsibility_spawnattrs_setdisclaim(
            attrs: *mut libc::posix_spawnattr_t,
            disclaim: libc::c_int,
        ) -> libc::c_int;
    }

    /// Everything the exec needs, built in the parent so the child only calls `posix_spawn`.
    pub(crate) struct Exec {
        _program: CString,
        _strings: Vec<CString>,
        program: *const libc::c_char,
        argv: Vec<*mut libc::c_char>,
        envp: Vec<*mut libc::c_char>,
        attr: libc::posix_spawnattr_t,
    }

    // SAFETY: the pointers point into the CStrings this value owns, which never move or change; the
    // attributes are read only by posix_spawn in the forked child.
    unsafe impl Send for Exec {}
    // SAFETY: as Send: nothing is written after `new`.
    unsafe impl Sync for Exec {}

    fn c(s: &OsStr) -> std::io::Result<CString> {
        CString::new(s.as_bytes())
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidInput, e))
    }

    impl Exec {
        /// `cmd`'s program, `argv0` then its arguments, and the variables it sets (it is `env_clear`ed).
        pub(crate) fn new(cmd: &std::process::Command, argv0: &OsStr) -> std::io::Result<Self> {
            let program = c(cmd.get_program())?;
            let mut strings = vec![c(argv0)?];
            for arg in cmd.get_args() {
                strings.push(c(arg)?);
            }
            let argc = strings.len();
            for (key, value) in cmd.get_envs() {
                if let Some(value) = value {
                    let mut pair = key.as_bytes().to_vec();
                    pair.push(b'=');
                    pair.extend_from_slice(value.as_bytes());
                    strings.push(
                        CString::new(pair).map_err(|e| {
                            std::io::Error::new(std::io::ErrorKind::InvalidInput, e)
                        })?,
                    );
                }
            }
            let ptrs: Vec<*mut libc::c_char> =
                strings.iter().map(|s| s.as_ptr().cast_mut()).collect();
            let mut argv = ptrs[..argc].to_vec();
            argv.push(std::ptr::null_mut());
            let mut envp = ptrs[argc..].to_vec();
            envp.push(std::ptr::null_mut());
            let mut attr: libc::posix_spawnattr_t = std::ptr::null_mut();
            // SAFETY: attr is initialised here; from then on the value owns it and Drop destroys it.
            let rc = unsafe { libc::posix_spawnattr_init(&mut attr) };
            if rc != 0 {
                return Err(std::io::Error::from_raw_os_error(rc));
            }
            let mut exec = Self {
                program: program.as_ptr(),
                _program: program,
                _strings: strings,
                argv,
                envp,
                attr,
            };
            // SAFETY: an initialised attribute set this value owns.
            let rcs = unsafe {
                [
                    libc::posix_spawnattr_setflags(&mut exec.attr, POSIX_SPAWN_SETEXEC),
                    responsibility_spawnattrs_setdisclaim(&mut exec.attr, 1),
                ]
            };
            if let Some(rc) = rcs.into_iter().find(|rc| *rc != 0) {
                return Err(std::io::Error::from_raw_os_error(rc));
            }
            Ok(exec)
        }

        /// In the forked child: become the host. Returns only on failure, with its error.
        pub(crate) fn run(&self) -> std::io::Error {
            // SAFETY: every pointer is into this value's CStrings, null-terminated arrays, and an
            // initialised attribute set; a null pid is allowed with SETEXEC.
            let rc = unsafe {
                libc::posix_spawnp(
                    std::ptr::null_mut(),
                    self.program,
                    std::ptr::null(),
                    &self.attr,
                    self.argv.as_ptr(),
                    self.envp.as_ptr(),
                )
            };
            std::io::Error::from_raw_os_error(if rc == 0 { libc::EINVAL } else { rc })
        }
    }

    impl Drop for Exec {
        fn drop(&mut self) {
            // SAFETY: initialised in `new`.
            unsafe {
                libc::posix_spawnattr_destroy(&mut self.attr);
            }
        }
    }
}

/// Windows port: agent hosts start through CreateProcess there (a later
/// landing).
#[cfg(not(unix))]
pub async fn spawn(_launcher: &HostLauncher, _spec: &SpawnSpec) -> Result<HostRecord> {
    Err(crate::platform::unsupported("agent hosts"))
}

/// A host that has not answered its bootstrap yet, with its bootstrap pipes.
/// Dropped, it ends the host (SIGKILL; it is still this process's unreaped
/// child, so its pid is ours) before its pipes close, so the host never sees
/// its start given up and runs on; tokio reaps it in the background.
#[cfg(unix)]
struct Bootstrapping {
    child: Option<tokio::process::Child>,
    stdin: tokio::process::ChildStdin,
    stdout: tokio::process::ChildStdout,
}

#[cfg(unix)]
impl Bootstrapping {
    fn new(mut child: tokio::process::Child) -> Result<Self> {
        let pipes = child.stdin.take().zip(child.stdout.take());
        let Some((stdin, stdout)) = pipes else {
            let _ = child.start_kill();
            bail!("agent host started without its bootstrap pipes");
        };
        Ok(Self { child: Some(child), stdin, stdout })
    }

    fn pid(&self) -> Option<u32> {
        self.child.as_ref().and_then(tokio::process::Child::id)
    }

    fn pipes(&mut self) -> (&mut tokio::process::ChildStdin, &mut tokio::process::ChildStdout) {
        (&mut self.stdin, &mut self.stdout)
    }

    /// The host closed its pipe without an answer: its exit status, once it
    /// is reaped (it closes the pipe only by exiting).
    /// The guard keeps the host while it waits, so a caller drop meanwhile
    /// still ends it.
    async fn exited(mut self) -> Option<std::process::ExitStatus> {
        self.child.as_mut()?.wait().await.ok()
    }

    /// The host answered: it is no longer ended with this start.
    fn answered(mut self) -> Option<tokio::process::Child> {
        self.child.take()
    }
}

#[cfg(unix)]
impl Drop for Bootstrapping {
    fn drop(&mut self) {
        // Runs before the fields drop: the kill comes before the pipes close.
        if let Some(child) = self.child.as_mut() {
            let _ = child.start_kill();
        }
    }
}

/// What the host said when it was adopted.
#[derive(Debug, Clone, PartialEq)]
pub struct Adopted {
    pub version: u16,
    pub host_build: String,
    pub incarnation: String,
    pub harness_pid: Option<u32>,
    pub harness_start: Option<u64>,
    pub last_h: u64,
    pub acked_h: u64,
    pub max_out_id: i64,
    pub exited: Option<Option<i32>>,
    pub launch_credential: super::LaunchCredential,
}

pub enum Connect {
    Ready(Box<Link>, Adopted),
    /// No protocol version in common: the host keeps running.
    Incompatible {
        min: u16,
        max: u16,
        host_build: String,
    },
}

/// One owner connection to a host. Entries arrive on `entries`; the owner
/// acknowledges each with [`Link::ack`] once it is in the session log.
/// Translator state reported by [`Link::query`].
#[derive(Debug, Clone, Default, PartialEq)]
pub struct QueryReply {
    pub claude_session_id: Option<String>,
    pub modes: Option<Value>,
    pub config_options: Option<Value>,
}

type Queries = Arc<std::sync::Mutex<std::collections::HashMap<u64, oneshot::Sender<QueryReply>>>>;

/// The fences of the lines sent to a host (`ControllerFrame::Line`), with its start nonce (a
/// replacement host keeps its incarnation, `custody.rs`, but never its nonce),
/// until its receipt (`WRITTEN_METHOD`, `settle_receipt`) or its end (`settle_receipts_of`)
/// settles them. Shared by every connection this daemon makes, so a receipt a later connection
/// to the same host gets settles its line (review 82 of #23322). A protocol-1 host gives no
/// receipt: its lines wait here for its end, or for their request's answer (review 83).
type Receipts = std::sync::Mutex<std::collections::HashMap<u64, (String, crate::agent::Fence)>>;

// test-hook-allow: holds no hook; the daemon's runtime fences of sent lines, keyed by receipt, which no test replaces
static RECEIPTS: std::sync::LazyLock<Receipts> = std::sync::LazyLock::new(Default::default);

/// This daemon's next receipt: random high bits, so a receipt a previous daemon left in a
/// host's queue never names a line of this one.
static NEXT_RECEIPT: std::sync::LazyLock<std::sync::atomic::AtomicU64> =
    std::sync::LazyLock::new(|| {
        let mut high = [0u8; 4];
        let _ = getrandom::fill(&mut high);
        std::sync::atomic::AtomicU64::new(u64::from(u32::from_le_bytes(high)) << 32)
    });

/// The receipts that came while no fence waited for them (a previous daemon's, or one settled
/// another way), newest last, at most [`UNCLAIMED_CAP`]: a line held again at adoption
/// (`adopt_receipt`) whose receipt came between the log's read and its hold is settled by it.
/// Locked only under `RECEIPTS`.
static UNCLAIMED: std::sync::LazyLock<std::sync::Mutex<std::collections::VecDeque<(u64, bool)>>> =
    std::sync::LazyLock::new(Default::default);

const UNCLAIMED_CAP: usize = 4096;

/// A host's receipt (`WRITTEN_METHOD`) for the line it names: written, or never (`written`
/// false: its harness's stdin closed). An unknown one (a previous daemon's) is kept for an
/// adoption that holds its line again (`adopt_receipt`).
pub fn settle_receipt(receipt: u64, written: bool) {
    let mut receipts = RECEIPTS.lock_or_recover();
    let fence = receipts.remove(&receipt).map(|(_, f)| f);
    if fence.is_none() {
        let mut unclaimed = UNCLAIMED.lock_or_recover();
        if unclaimed.len() >= UNCLAIMED_CAP {
            unclaimed.pop_front();
        }
        unclaimed.push_back((receipt, written));
    }
    drop(receipts);
    match fence {
        Some(f) if written => f.written(),
        Some(f) => f.failed(),
        None => {}
    }
}

/// Keeps `fence`, its host's end watched, until a receipt or its host's end settles it: its
/// receipt.
fn await_receipt(host: &HostRecord, fence: &crate::agent::Fence) -> u64 {
    let receipt = NEXT_RECEIPT.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    hold_receipt(host, receipt, fence);
    receipt
}

/// `fence` waits in `RECEIPTS` for `receipt`, or for its host's end, which is watched.
fn hold_receipt(host: &HostRecord, receipt: u64, fence: &crate::agent::Fence) {
    let mut receipts = RECEIPTS.lock_or_recover();
    // Settled ones another way (an answered request) go.
    receipts.retain(|_, (_, f)| !f.is_settled());
    receipts.insert(receipt, (host.start_nonce.clone(), fence.clone()));
    drop(receipts);
    watch_end(host);
}

/// Watches `host`'s end once, from its first held line.
fn watch_end(host: &HostRecord) {
    if WATCHED.lock_or_recover().insert(host.start_nonce.clone()) {
        // task-owner: ends with the host, or when its lock can not be watched.
        tokio::spawn(watch_host_end(host.clone()));
    }
}

/// A fenced line a previous daemon sent `host` under `receipt` whose receipt its log does not
/// have (`QUEUED_METHOD` with no `WRITTEN_METHOD`): its harness may not have it yet, so it is
/// held again until that receipt or its host's end settles it, and a cut ends its host
/// (`Fence::held_by_host`). A receipt that came before this hold settles it at once; a line
/// this daemon sent itself (a later adoption of the same host) keeps the fence it has.
pub fn adopt_receipt(host: &HostRecord, receipt: u64) -> crate::agent::Fence {
    // One lock across the look and the hold: its receipt is either kept already or finds it.
    let mut receipts = RECEIPTS.lock_or_recover();
    if let Some((_, own)) = receipts.get(&receipt) {
        return own.clone();
    }
    let fence = crate::agent::Fence::held_by_host(host.clone());
    let came = {
        let mut unclaimed = UNCLAIMED.lock_or_recover();
        let at = unclaimed.iter().position(|(r, _)| *r == receipt);
        at.and_then(|at| unclaimed.remove(at)).map(|(_, written)| written)
    };
    if came.is_none() {
        receipts.insert(receipt, (host.start_nonce.clone(), fence.clone()));
    }
    drop(receipts);
    match came {
        Some(true) => fence.written(),
        Some(false) => fence.failed(),
        None => watch_end(host),
    }
    fence
}

/// What `host`'s log can not tell apart (a host older than protocol 3 logs no
/// `QUEUED_METHOD`): a line a previous daemon fenced that its harness may not have yet. Held
/// until `host` ends, as a line to a host that gives no receipt is (fail closed); a cut ends
/// `host`.
pub fn adopt_untold(host: &HostRecord) -> crate::agent::Fence {
    let fence = crate::agent::Fence::held_by_host(host.clone());
    // A receipt of this daemon's that `host` was never sent: only its end settles it.
    let receipt = NEXT_RECEIPT.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    hold_receipt(host, receipt, &fence);
    fence
}

/// The host processes (start nonces) whose end is watched (`watch_host_end`), one watch each.
static WATCHED: std::sync::LazyLock<std::sync::Mutex<std::collections::HashSet<String>>> =
    std::sync::LazyLock::new(Default::default);

/// Settles what host `record` had once its live lock proves it gone, whatever logs its entries
/// or holds its connection: a killed host leaves no `Exit` (review 87 of #23322). Ends with the
/// host, or at once when its lock can not be watched, which leaves its lines to their answer,
/// receipt or `Exit` (fail closed).
async fn watch_host_end(record: HostRecord) {
    let gone = host_ended(&record).await;
    WATCHED.lock_or_recover().remove(&record.start_nonce);
    if gone {
        settle_receipts_of(&record.start_nonce);
    }
}

/// Resolves once host `record` is proven gone (true: no lock directory holds its live lock) or
/// its lock can not be watched (false: a lock that can not be read proves nothing). No deadline
/// and no poll: it waits on the host's live lock, which its death frees.
pub async fn host_ended(record: &HostRecord) -> bool {
    let (sid, nonce) = (&record.session_id, &record.start_nonce);
    loop {
        let dirs = live_lock_dirs(record);
        let states: Vec<_> = dirs.iter().map(|d| (d, liveness(d, sid, nonce))).collect();
        if states.iter().any(|(_, l)| *l == Liveness::Unknown) {
            return false;
        }
        // Gone once no directory holds it live; a move from the pool wakes the watch, which
        // looks again.
        let Some((dir, _)) = states.into_iter().find(|(_, l)| *l == Liveness::Live) else {
            return true;
        };
        if !dead(dir, sid, nonce).await {
            return false;
        }
    }
}

/// The host process of start nonce `nonce` ended: what it had is never written now.
pub fn settle_receipts_of(nonce: &str) {
    let ended: Vec<_> = {
        let mut receipts = RECEIPTS.lock_or_recover();
        let ids: Vec<u64> =
            receipts.iter().filter(|(_, (n, _))| n == nonce).map(|(r, _)| *r).collect();
        ids.into_iter().filter_map(|r| receipts.remove(&r)).collect()
    };
    for (_, fence) in ended {
        fence.failed();
    }
}

/// A frame, a receipt once it is in the socket, and the fence of the message it carries.
type Outgoing = (ControllerFrame, Option<oneshot::Sender<()>>, Option<crate::agent::Fence>);

pub struct Link {
    tx: mpsc::Sender<Outgoing>,
    queries: Queries,
    next_query: std::sync::atomic::AtomicU64,
    pub record: HostRecord,
    pub entries: Mutex<mpsc::Receiver<(u64, Entry)>>,
    detach_ack: Mutex<Option<oneshot::Receiver<()>>>,
    /// Set when the host closed the connection or another owner took over.
    pub closed: Arc<std::sync::atomic::AtomicBool>,
    /// Set when this link's writer panicked (#54378): lines it took may never have reached the
    /// host, so their requests get no answer from it; the reader marks the link broken.
    pub writer_panicked: Arc<std::sync::atomic::AtomicBool>,
    /// The last entry the host sent on this link (`replay_end_within`).
    highest: Arc<std::sync::atomic::AtomicU64>,
    /// The ring offsets the host's entries carried (`HostFrame::Entry::o`, the agent holder),
    /// by entry, until the reader logs them (`take_offset_through`).
    offsets: Arc<std::sync::Mutex<std::collections::VecDeque<(u64, u64)>>>,
}

/// Connect as owner and resume after `resume_after` (the last entry already
/// in this session's log).
pub async fn connect(record: HostRecord, resume_after: u64) -> Result<Connect> {
    match hello_budget() {
        // Ordinary ownership and reattachment stay live for as long as the host's socket is
        // open. A busy host is slower, never a failed wake; a closed socket still makes the
        // handshake fail promptly through `connect_inner`.
        None => connect_inner(record, resume_after).await,
        // Adoption is deliberately scoped by the caller: daemon startup must not wait forever
        // for one already-running host while the rest of the fleet is adopted. Its retry pass
        // uses `ADOPT_HELLO_BUDGET`, a hazard bound for that startup fan-out rather than a wake
        // deadline.
        Some(budget) => {
            // No time at all: missed before any byte is sent. A zero `tokio::time::timeout` is not
            // a sure miss (its timer fires on the next millisecond tick, after a fast local hello).
            if budget.is_zero() {
                return Err(anyhow::Error::new(HelloUnanswered(budget)));
            }
            tokio::time::timeout(budget, connect_inner(record, resume_after))
                .await
                .map_err(|_| anyhow::Error::new(HelloUnanswered(budget)))?
        }
    }
}

/// The bound of a hello to a host that runs and was adopted before. Adoption at daemon startup is
/// a fan-out operation, so it gets a hazard bound and a retry; a normal wake or reattachment does
/// not use a wall-clock hello deadline. On a loaded Mac (load 118 on 15 cores, 85 hosts adopted at
/// once, 2026-10-31) a live host answered later than 5 s; ending it then, or leaving it unowned
/// with its whole agent and MCP servers, is worse than waiting.
// timeout: adoption fan-out must yield to its retry pass; normal wake/reattach uses socket liveness.
pub const ADOPT_HELLO_BUDGET: std::time::Duration = std::time::Duration::from_secs(30);

/// The bound of each hello in the daemon start's first adoption pass (`adopt_agent_hosts`). That
/// pass holds the start, and every new session waits for the start: a host that accepts the
/// connection and never answers (a wedged event loop) held both forever. A host that misses it is
/// retried with [`ADOPT_HELLO_BUDGET`] after the start, off its path.
// timeout: the start must not wait on one host; the missed host is retried, not ended.
pub const START_HELLO_BUDGET: std::time::Duration = std::time::Duration::from_secs(5);

tokio::task_local! {
    static HELLO_BUDGET_SCOPE: Option<std::time::Duration>;
}

/// Runs `work` with every [`connect`] in it bounded by `budget`.
pub async fn with_hello_budget<F: std::future::Future>(
    budget: std::time::Duration,
    work: F,
) -> F::Output {
    HELLO_BUDGET_SCOPE.scope(Some(budget), work).await
}

fn hello_budget() -> Option<std::time::Duration> {
    HELLO_BUDGET_SCOPE.try_with(|b| *b).unwrap_or(None)
}

/// A host that did not answer `Hello` within the connect's budget: it may be wedged, or only
/// slow on a loaded machine.
#[derive(Debug, Clone, Copy)]
pub struct HelloUnanswered(pub std::time::Duration);

impl std::fmt::Display for HelloUnanswered {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "agent host did not answer hello within {:?}", self.0)
    }
}

impl std::error::Error for HelloUnanswered {}

/// Whether `error` is (or wraps) a [`HelloUnanswered`].
pub fn missed_hello(error: &anyhow::Error) -> bool {
    error.chain().any(|c| c.downcast_ref::<HelloUnanswered>().is_some())
}

/// [`connect`], speaking at most protocol `max`, as a daemon of an older build does. For tests.
#[doc(hidden)]
pub async fn connect_with_max(record: HostRecord, resume_after: u64, max: u16) -> Result<Connect> {
    connect_inner_max(record, resume_after, max).await
}

#[cfg(unix)]
async fn connect_inner(record: HostRecord, resume_after: u64) -> Result<Connect> {
    // Debug builds only: `ACPMUX_TEST_CONTROLLER_PROTOCOL_MAX` makes this daemon speak at most that
    // protocol, so a host it finds can refuse it (`0`: every host does), as a host of a build it
    // cannot speak to does. Release builds have no seam.
    #[cfg(debug_assertions)]
    if let Some(max) = std::env::var("ACPMUX_TEST_CONTROLLER_PROTOCOL_MAX")
        .ok()
        .and_then(|v| v.parse::<u16>().ok())
    {
        return connect_inner_max(record, resume_after, max).await;
    }
    connect_inner_max(record, resume_after, PROTOCOL_MAX).await
}

#[cfg(not(unix))]
async fn connect_inner_max(record: HostRecord, resume_after: u64, _max: u16) -> Result<Connect> {
    connect_inner(record, resume_after).await
}

/// A live harness's start time, read here (Linux), when its host still runs it.
#[cfg(target_os = "linux")]
fn live_harness_start<E>(harness_pid: Option<u32>, exited: &Option<E>) -> Option<u64> {
    if exited.is_none() { harness_pid.and_then(crate::owner_exit::process_start) } else { None }
}

/// Elsewhere there is no process start time to read.
#[cfg(not(target_os = "linux"))]
fn live_harness_start<E>(_harness_pid: Option<u32>, _exited: &Option<E>) -> Option<u64> {
    None
}

#[cfg(unix)]
async fn connect_inner_max(record: HostRecord, resume_after: u64, max: u16) -> Result<Connect> {
    let stream = UnixStream::connect(&record.socket)
        .await
        .with_context(|| format!("connect {}", record.socket.display()))?;
    let (mut rd, mut wr) = stream.into_split();
    write_frame(
        &mut wr,
        &ControllerFrame::Hello {
            min: PROTOCOL_MIN,
            max,
            token: record.owner_token.clone(),
            controller_build: crate::build_info::build().to_owned(),
        },
    )
    .await?;
    let adopted = match read_frame::<_, HostFrame>(&mut rd).await? {
        Some(HostFrame::HostHello {
            version,
            host_build,
            incarnation,
            harness_pid,
            harness_start,
            last_h,
            acked_h,
            max_out_id,
            exited,
            launch_credential,
        }) => Adopted {
            version,
            host_build,
            incarnation,
            harness_pid,
            // Older hosts already stamp their harness with the session id. Capture the live
            // start time here, before the attach can yield, and still require that stamp.
            harness_start: harness_start.or_else(|| live_harness_start(harness_pid, &exited)),
            last_h,
            acked_h,
            max_out_id,
            exited,
            launch_credential,
        },
        Some(HostFrame::Incompatible { min, max, host_build }) => {
            return Ok(Connect::Incompatible { min, max, host_build });
        }
        Some(other) => bail!("agent host answered hello with {other:?}"),
        None => bail!("agent host closed the connection during hello"),
    };
    if adopted.incarnation != record.incarnation {
        bail!("agent host incarnation does not match its record");
    }
    // Debug builds only: when the file `ACPMUX_TEST_BEFORE_RESUME_FILE` names says "arm", it is
    // renamed to `<file>.fired` here, after the host's hello and before `Resume`, and the connect
    // waits 1 s, so a harness that waits for that name reports meanwhile: its host numbers an entry
    // after its hello. The first entry numbered after the hello then reaches this link 1.5 s late,
    // as from a busy host (review 3 of #26057). Release builds have no seam.
    #[cfg(debug_assertions)]
    let mut late = None;
    #[cfg(debug_assertions)]
    if let Some(file) = std::env::var_os("ACPMUX_TEST_BEFORE_RESUME_FILE")
        && std::fs::read_to_string(&file).is_ok_and(|s| s.trim() == "arm")
    {
        let mut fired = file.clone();
        fired.push(".fired");
        if std::fs::rename(&file, &fired).is_ok() {
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            late = Some(adopted.last_h);
        }
    }
    let (tx, mut rx) = mpsc::channel::<Outgoing>(1024);
    let (entries_tx, entries_rx) = mpsc::channel::<(u64, Entry)>(4096);
    let (detach_tx, detach_rx) = oneshot::channel();
    let closed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let queries: Queries = Arc::default();
    // A host from protocol 2 says when the harness has a fenced line (`WRITTEN_METHOD`); an
    // older one says nothing, and its line stays unsettled until its host ends or its request
    // is answered (review 83 of #23322).
    let receipted = adopted.version >= RECEIPT_VERSION;
    let host = record.clone();
    // Set by a writer that panicked: the reader ends the link too, as a lost one, so its agent
    // reaches the host again; the socket itself stays open and would never tell it (#54378).
    let writer_gone = Arc::new(tokio::sync::Notify::new());
    let gone = writer_gone.clone();
    let writer_panicked = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let panicked = writer_panicked.clone();
    tokio::spawn(async move {
        use futures_util::FutureExt as _;
        // The frame being written and its receipt, settled below if the writer panics on it.
        let mut in_flight: Option<(crate::agent::Fence, Option<u64>)> = None;
        let wrote = std::panic::AssertUnwindSafe(async {
            while let Some((mut frame, written, fence)) = rx.recv().await {
                if fence.as_ref().is_some_and(|f| !f.begin()) {
                    continue;
                }
                let mut receipt = None;
                if let (Some(f), ControllerFrame::Line { receipt: asked, .. }) =
                    (&fence, &mut frame)
                {
                    let r = await_receipt(&host, f);
                    if receipted {
                        *asked = Some(r);
                    }
                    receipt = Some(r);
                }
                in_flight = fence.clone().map(|f| (f, receipt));
                #[cfg(debug_assertions)]
                if let ControllerFrame::Line { msg, .. } = &frame {
                    crate::supervise::panic_point_with("link writer", || msg.to_string());
                }
                if write_frame(&mut wr, &frame).await.is_err() {
                    if let Some(r) = receipt {
                        RECEIPTS.lock_or_recover().remove(&r);
                    }
                    if let Some(f) = fence {
                        f.failed();
                    }
                    break;
                }
                in_flight = None;
                if let Some(f) = fence.filter(|_| receipt.is_none()) {
                    f.written();
                }
                // The frame is in the socket: a caller that must not outlive an
                // unsent frame (the Exit ack before the daemon exits) waits here.
                if let Some(written) = written {
                    let _ = written.send(());
                }
            }
        })
        .catch_unwind()
        .await;
        // A writer that panicked never writes the frame it had: its message fails, so its holder
        // never waits on it (#54378), and its link is cut below like a closed one.
        if wrote.is_err()
            && let Some((f, receipt)) = in_flight.take()
        {
            if let Some(r) = receipt {
                RECEIPTS.lock_or_recover().remove(&r);
            }
            f.failed();
        }
        if wrote.is_err() {
            // On stderr too (`daemon.log`): stdout may be gone with the process that read it.
            eprintln!("acpmux: agent host link writer panicked; its link ends");
            tracing::error!("agent host link writer panicked; its link ends");
            panicked.store(true, std::sync::atomic::Ordering::SeqCst);
            gone.notify_one();
        }
        // Never sent now: what it still queues is cut, so no holder waits on it.
        rx.close();
        while let Ok((_, _, fence)) = rx.try_recv() {
            if let Some(f) = fence {
                f.cut();
            }
        }
    });
    let highest = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let offsets: Arc<std::sync::Mutex<std::collections::VecDeque<(u64, u64)>>> = Arc::default();
    {
        let closed = closed.clone();
        let queries = queries.clone();
        let highest = highest.clone();
        let offsets = offsets.clone();
        tokio::spawn(async move {
            let mut detach_tx = Some(detach_tx);
            loop {
                let frame = tokio::select! {
                    frame = read_frame::<_, HostFrame>(&mut rd) => frame,
                    () = writer_gone.notified() => break,
                };
                match frame {
                    Ok(Some(HostFrame::Entry { h, e, o })) => {
                        if let Some(o) = o {
                            offsets.lock_or_recover().push_back((h, o));
                        }
                        #[cfg(debug_assertions)]
                        if late.is_some_and(|last_h| h > last_h) {
                            late = None;
                            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
                        }
                        // Before a query answer that comes behind it (`replay_end_within`).
                        highest.fetch_max(h, std::sync::atomic::Ordering::SeqCst);
                        // A line's receipt settles as it arrives: a fact of the host, true
                        // whether or not the entry is logged (review 85). Its harness's end
                        // does not: its host may still write a line to a descendant that kept
                        // the harness's stdin; its host's own end does (review 87).
                        if let Entry::Tap { dir: TapDir::Out, msg } = &e
                            && msg.get("method").and_then(serde_json::Value::as_str)
                                == Some(WRITTEN_METHOD)
                            && let Some(params) = msg.get("params")
                            && let Some(r) =
                                params.get("receipt").and_then(serde_json::Value::as_u64)
                        {
                            settle_receipt(
                                r,
                                params.get("written").and_then(serde_json::Value::as_bool)
                                    == Some(true),
                            );
                        }
                        if entries_tx.send((h, e)).await.is_err() {
                            break;
                        }
                    }
                    Ok(Some(HostFrame::DetachAck)) => {
                        if let Some(t) = detach_tx.take() {
                            let _ = t.send(());
                        }
                        break;
                    }
                    Ok(Some(HostFrame::TerminateAck)) => {}
                    Ok(Some(HostFrame::QueryReply {
                        id,
                        claude_session_id,
                        modes,
                        config_options,
                    })) => {
                        if let Some(reply) = queries.lock_or_recover().remove(&id) {
                            let _ =
                                reply.send(QueryReply { claude_session_id, modes, config_options });
                        }
                    }
                    Ok(Some(_)) | Ok(None) | Err(_) => break,
                }
            }
            closed.store(true, std::sync::atomic::Ordering::SeqCst);
            queries.lock_or_recover().clear();
        });
    }
    tx.send((ControllerFrame::Resume { after: resume_after }, None, None))
        .await
        .map_err(|_| anyhow!("agent host connection closed"))?;
    Ok(Connect::Ready(
        Box::new(Link {
            tx,
            queries,
            next_query: std::sync::atomic::AtomicU64::new(1),
            record,
            entries: Mutex::new(entries_rx),
            detach_ack: Mutex::new(Some(detach_rx)),
            closed,
            writer_panicked,
            highest,
            offsets,
        }),
        adopted,
    ))
}
/// Windows port: the host socket is `cmux::local_socket` there (a later
/// landing).
#[cfg(not(unix))]
async fn connect_inner(_record: HostRecord, _resume_after: u64) -> Result<Connect> {
    Err(crate::platform::unsupported("agent hosts"))
}

impl Link {
    async fn send(&self, frame: ControllerFrame) -> Result<()> {
        self.tx.send((frame, None, None)).await.map_err(|_| anyhow!("agent host connection closed"))
    }

    /// Hand one ACP message to the harness.
    pub async fn line(&self, msg: Value) -> Result<()> {
        self.line_fenced(msg, None).await
    }

    /// [`Link::line`], `fence` held to its frame.
    pub async fn line_fenced(&self, msg: Value, fence: Option<crate::agent::Fence>) -> Result<()> {
        let frame = ControllerFrame::Line { msg, receipt: None };
        self.tx
            .send((frame, None, fence))
            .await
            .map_err(|_| anyhow!("agent host connection closed"))
    }

    /// Entries through `h` are in the session log.
    pub async fn ack(&self, h: u64) -> Result<()> {
        self.send(ControllerFrame::Ack { h }).await
    }

    /// [`Link::ack`], returning once the frame is written to the host's
    /// socket (or the connection closed), at most `budget`.
    pub async fn ack_written(&self, h: u64, budget: std::time::Duration) -> Result<()> {
        let (written, done) = oneshot::channel();
        // The whole wait is bounded: a writer stuck on a full socket also
        // fills the queue, so the send itself can wait.
        within("ack", budget, async {
            self.tx
                .send((ControllerFrame::Ack { h }, Some(written), None))
                .await
                .map_err(|_| anyhow!("agent host connection closed"))?;
            done.await
                .map_err(|_| anyhow!("agent host connection closed before the ack was written"))
        })
        .await?
    }

    pub async fn terminate(&self, grace: std::time::Duration) -> Result<()> {
        // Debug builds only: `ACPMUX_TEST_STALL_HOST_TERMINATE` makes the terminate wait forever,
        // as one does on a host whose link stopped reading (its queue full), so the daemon's
        // integration tests can drive that path. Release builds have no seam.
        #[cfg(debug_assertions)]
        if std::env::var_os("ACPMUX_TEST_STALL_HOST_TERMINATE").is_some() {
            std::future::pending::<()>().await;
        }
        self.send(ControllerFrame::Terminate { grace_ms: grace.as_millis() as u64 }).await
    }

    /// Leave the harness running: returns once the host confirmed that no
    /// frame after this point goes to this connection.
    pub async fn detach(&self) -> Result<()> {
        self.send(ControllerFrame::Detach).await?;
        let rx = self.detach_ack.lock().await.take();
        if let Some(rx) = rx {
            rx.await.map_err(|_| anyhow!("agent host closed before it acknowledged detach"))?;
        }
        Ok(())
    }

    /// The translator's state inside the host, or [`HostTimeout`] after
    /// [`QUERY_BUDGET`].
    pub async fn query(&self) -> Result<QueryReply> {
        self.query_within(QUERY_BUDGET).await
    }

    /// [`Link::query`] with the deadline given by the caller.
    pub async fn query_within(&self, budget: std::time::Duration) -> Result<QueryReply> {
        let id = self.next_query.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        self.queries.lock_or_recover().insert(id, tx);
        self.send(ControllerFrame::Query { id }).await?;
        match within("query", budget, rx).await {
            Ok(reply) => reply.map_err(|_| anyhow!("agent host closed before it answered")),
            Err(timeout) => {
                self.queries.lock_or_recover().remove(&id);
                Err(timeout.into())
            }
        }
    }

    /// A query with no deadline: the receiver gets the host's answer, or an error once this link's
    /// reader ends (it drops every query still open). For a caller that stops waiting at its own
    /// budget but still takes the answer when it comes (`ChildAgent::host_kind`).
    pub async fn query_answer(&self) -> Result<oneshot::Receiver<QueryReply>> {
        let id = self.next_query.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        self.queries.lock_or_recover().insert(id, tx);
        // A reader that already ended cleared the map before this insert and drops no more.
        if self.is_closed() {
            self.queries.lock_or_recover().remove(&id);
            return Err(anyhow!("agent host connection closed"));
        }
        if let Err(e) = self.send(ControllerFrame::Query { id }).await {
            self.queries.lock_or_recover().remove(&id);
            return Err(e);
        }
        Ok(rx)
    }

    /// The last entry the host numbered before it answers a query sent now. The host handles this
    /// link's frames in order, the `Resume` sent at connect before this query, and sends its own in
    /// order: every entry it numbered before it handled that `Resume` (its hello's `last_h`, and
    /// any it numbered after the hello) reached this link before the answer. Once a reader logged
    /// through it, all the host kept as this link resumed is in the log (review 3 of #26057).
    pub async fn replay_end_within(&self, budget: std::time::Duration) -> Result<u64> {
        self.query_within(budget).await?;
        Ok(self.highest.load(std::sync::atomic::Ordering::SeqCst))
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// The last ring offset among the entries through `h` (they are in the log now), dropping
    /// them: where a replacement host reads the harness's output again (`custody.rs`).
    pub fn take_offset_through(&self, h: u64) -> Option<u64> {
        let mut offsets = self.offsets.lock_or_recover();
        let mut last = None;
        while offsets.front().is_some_and(|(at, _)| *at <= h) {
            last = offsets.pop_front().map(|(_, o)| o);
        }
        last
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "link_launcher_tests.rs"]
mod launcher_tests;
