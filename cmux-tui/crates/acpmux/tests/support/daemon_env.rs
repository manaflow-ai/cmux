//! The hermetic test environment of the acpmux tests (cx-s8wux, cx-s8wux.1).
//!
//! A test process has the host's whole environment. On a fleet host its PATH
//! holds real agent CLIs (codex, claude, gemini, opencode) with real
//! accounts: a daemon started with that environment, or a hub run in the
//! test process, discovers them and runs live model probes, prewarms,
//! sign-in checks and CLI auto-updates (cx-w014j: a host codex ran a test's
//! fake login shell; cx-fylng). So:
//!
//! 1. Every test process runs hermetic. A test file includes this module and
//!    names its process in the crate root:
//!    `const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();`
//!    (or `Process::deny()`); without that constant the file does not build.
//!    Before `main`, the process starts itself again with the environment
//!    below and its own arguments ([`enter`]), so a hub, a store or an agent
//!    it starts in process never sees the host's PATH or HOME.
//! 2. Every `acpmux` process a test starts gets the same environment from
//!    [`acpmux`], [`command`] or [`apply`], on its own scratch directory.
//!
//! The environment:
//!
//! - nothing from the host (`env_clear`), except the test-runner variables
//!   in [`PASS`] and what a process lists with [`Process::keep`];
//! - `PATH`: a private directory with links to the named host tools
//!   (`python3` always, for the stand-in agents and fake shells), then the
//!   system directories. No real agent CLI can be found on it;
//! - `HOME`: `<scratch>/home`, under the scratch directory of the process
//!   (in Cargo's target tmp, never under the temp directory, which tests use
//!   as a Web root) or the test. Never the scratch directory itself: tests use that as the
//!   daemon's home or a chat's folder, and the daemon refuses to start an
//!   agent in the user's home folder unless a person picks it;
//! - `TMPDIR`: the test process's temp directory (macOS: the per-user one);
//! - `ACPMUX_SESSION_CPU_CLASS=normal`: a stand-in harness keeps its normal CPU class (see
//!   [`vars`]);
//! - `ACPMUX_AGENT_LAUNCH=deny`: no agent starts at all (cx-9ettq). A test
//!   that drives a stand-in agent (fake_agent.py, fake_claude.py) opts out
//!   with [`Agents::StandIn`]; it keeps the bare PATH, so only its stand-in
//!   can start.
//!
//! A test sets anything else it needs with `.env(...)` after this.
//! `tests/hermetic_daemon_guard.rs` refuses a test file that does not
//! include this module, or that names the binary (`CARGO_BIN_EXE_acpmux`)
//! anywhere but here.
#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::process::Command;

/// How a test process runs: see the module text. The crate root of every
/// test file defines `const HERMETIC: daemon_env::Process`.
#[derive(Clone, Copy, Debug)]
pub struct Process {
    agents: Agents,
    keep: &'static [&'static str],
    inject: &'static [(&'static str, &'static str)],
    tools: &'static [&'static str],
}

impl Process {
    /// No agent starts in this process or in a daemon it starts without a
    /// choice of its own.
    pub const fn deny() -> Self {
        Self { agents: Agents::Deny, keep: &[], inject: &[], tools: &[] }
    }

    /// The process starts its own stand-in agents (a hub run in process).
    pub const fn stand_in() -> Self {
        Self { agents: Agents::StandIn, keep: &[], inject: &[], tools: &[] }
    }

    /// Host variables this process truly needs, kept as they are (each one
    /// named with its reason where the constant is defined).
    pub const fn keep(self, keep: &'static [&'static str]) -> Self {
        Self { keep, ..self }
    }

    /// Synthetic, non-secret variables the hermetic process starts with.
    /// Tests use these instead of copying credential-bearing host values.
    pub const fn with_env(self, inject: &'static [(&'static str, &'static str)]) -> Self {
        Self { inject, ..self }
    }

    /// Host tools (by name) this process runs itself, found on the host's
    /// PATH before the process goes hermetic, so [`tool_dir`] and
    /// [`bare_path`] can link them later (the hermetic PATH no longer
    /// holds them). The host's PATH itself is never kept.
    pub const fn tools(self, tools: &'static [&'static str]) -> Self {
        Self { tools, ..self }
    }
}

/// The variable that carries a [`Process::tools`] tool's host path into the
/// hermetic process.
#[cfg(unix)]
fn tool_var(name: &str) -> String {
    format!("ACPMUX_TEST_TOOL_{name}")
}

/// Test-runner variables every hermetic process keeps: they hold no
/// credential and no PATH, and the harness or a test reads them.
pub const PASS: &[&str] = &[
    "RUST_BACKTRACE",
    "RUST_LIB_BACKTRACE",
    "RUST_LOG",
    "RUST_MIN_STACK",
    "RUST_TEST_THREADS",
    "RUST_TEST_NOCAPTURE",
    "RUST_TEST_TIME_UNIT",
    "RUST_TEST_TIME_INTEGRATION",
    "RUST_TEST_SHUFFLE",
    "RUST_TEST_SHUFFLE_SEED",
    "TERM",
    "NO_COLOR",
    "ASAN_OPTIONS",
    "LSAN_OPTIONS",
    "TSAN_OPTIONS",
    "MSAN_OPTIONS",
    "LD_LIBRARY_PATH",
    "DYLD_FALLBACK_LIBRARY_PATH",
    "LLVM_PROFILE_FILE",
    "CARGO_MANIFEST_DIR",
    "CARGO_TARGET_TMPDIR",
    // `peer_transport` asks for a non-loopback address only on CI.
    "CI",
    KEEP_SCRATCH,
];

/// Set in the hermetic process, so it does not start itself again.
const ENTERED: &str = "ACPMUX_TEST_HERMETIC";
/// The python3 interpreter the process found before it went hermetic.
const PYTHON: &str = "ACPMUX_TEST_PYTHON";

/// Runs before `main` in every test binary that includes this module, with
/// the crate root's `HERMETIC`. `argv` comes from the loader (glibc and
/// macOS pass it to initializers), because std may not have read it yet.
/// Other unix targets (musl passes no arguments) get no initializer and run
/// with the host environment; no CI job runs these tests there.
#[cfg(unix)]
#[used]
#[cfg_attr(all(target_os = "linux", target_env = "gnu"), unsafe(link_section = ".init_array"))]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func"))]
static ENTER_HERMETIC: extern "C" fn(i32, *const *const std::ffi::c_char) = {
    extern "C" fn init(argc: i32, argv: *const *const std::ffi::c_char) {
        let args = if argv.is_null() {
            std::env::args_os().collect()
        } else {
            (0..argc.max(0) as usize)
                .map(|i| {
                    // SAFETY: the loader's argv holds argc valid C strings.
                    let arg = unsafe { std::ffi::CStr::from_ptr(*argv.add(i)) };
                    arg.to_bytes().to_vec()
                })
                .map(std::os::unix::ffi::OsStringExt::from_vec)
                .collect()
        };
        enter(super::HERMETIC, args);
    }
    init
};

/// Windows runs no re-start before `main`: Windows CI runs only
/// `windows_daemon`, which starts every daemon through [`apply`]. Other test
/// files that run a hub in process compile there but run with the host
/// environment. The constant is still required.
#[cfg(windows)]
const _: Process = super::HERMETIC;

/// Starts this process again (same pid, same arguments) with the hermetic
/// environment, unless it already runs with it.
#[cfg(unix)]
pub fn enter(process: Process, args: Vec<std::ffi::OsString>) {
    use std::os::unix::process::CommandExt;
    // The daemon refuses a state folder that group or others may write (`config.rs`), so a test's
    // folders are private whatever umask its caller has (a lane VM's shell has 002). Before the
    // check below: a test this process starts again inherits the mark, and its caller's umask.
    // SAFETY: `umask` only swaps this process's file mode mask; no thread has started yet.
    unsafe { libc::umask(0o077) };
    if std::env::var_os(ENTERED).is_some() {
        remove_own_scratch_at_exit();
        return;
    }
    // A folder an earlier process with this pid left is not this one's, and a folder of a process
    // that is gone (killed or aborted before its exit could remove it) is no one's.
    let base = scratch_base();
    sweep_dead(&base, "amx-proc-");
    let scratch = base.join(format!("amx-proc-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&scratch);
    std::fs::create_dir_all(home(&scratch)).unwrap();
    let mut env = vars(&scratch, process.agents, &[]);
    for key in PASS.iter().chain(process.keep) {
        if let Ok(value) = std::env::var(key) {
            env.retain(|(k, _)| k != key);
            env.push(((*key).to_owned(), value));
        }
    }
    // Threads at the daemon's worker stack (`cli/entry.rs`), not std's 2 MiB: a hub this process
    // runs polls the same request futures the daemon polls on its workers, and they need more than
    // 2 MiB in places (a `/btw` side session's start, 2.0-2.3 MiB on Linux CI, 2026-10-31). A test
    // on a smaller thread than the daemon's would fail on a stack the daemon never has, and one on
    // a larger thread would pass where the daemon aborts. A host's own RUST_MIN_STACK, kept above,
    // wins.
    if !env.iter().any(|(key, _)| key == "RUST_MIN_STACK") {
        env.push(("RUST_MIN_STACK".into(), acpmux::cli::entry::WORKER_STACK_BYTES.to_string()));
    }
    for (key, value) in process.inject {
        env.retain(|(k, _)| k != key);
        env.push(((*key).to_owned(), (*value).to_owned()));
    }
    env.push((ENTERED.into(), "1".into()));
    // The interpreter found now, so the hermetic process does not look again.
    env.push((PYTHON.into(), host_tool("python3").display().to_string()));
    for tool in process.tools {
        env.push((tool_var(tool), host_tool(tool).display().to_string()));
    }
    let exe = std::env::current_exe().expect("the test binary's path");
    let mut args = args.into_iter();
    let mut cmd = Command::new(&exe);
    if let Some(arg0) = args.next() {
        cmd.arg0(arg0);
    }
    let err = cmd.args(args).env_clear().envs(env).exec();
    panic!("start {} again with the hermetic environment: {err}", exe.display());
}

/// Where a test process keeps its scratch folder (and so its HOME): Cargo's target tmp, not the
/// temp directory, because tests use the temp directory as a Web root and a root that holds HOME
/// is dropped. But in a folder the daemon guards (`protected_folders.rs`: another volume, as a
/// fleet Mac's `/Volumes/ephemeral0` build disk, or a checkout in ~/Documents), every test chat
/// under HOME would be one whose restored queue waits for a person. The daemon also takes no state
/// folder below one another user owns or can write to, as a CI slot's work folder can be. In both
/// cases the scratch goes to [`moved_scratch_base`] on the boot volume and is removed when the process exits.
#[cfg(unix)]
fn scratch_base() -> PathBuf {
    let target = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    // With the host's HOME still: a checkout in ~/Documents is guarded too.
    if acpmux::protected_folders::unasked_refusal(&target).is_none() && below_own_folders(&target) {
        return target;
    }
    let base = moved_scratch_base();
    own_private_dir(&base);
    base
}

/// Whether every folder above `dir` is this user's or root's, and no one else's to write in
/// unless it is sticky (`config.rs` `validate_private_state_ancestors`).
#[cfg(unix)]
fn below_own_folders(dir: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    // SAFETY: getuid has no preconditions and cannot fail.
    let own = unsafe { libc::getuid() };
    let dir = dir.canonicalize().unwrap_or_else(|_| dir.to_owned());
    dir.ancestors().skip(1).all(|above| {
        std::fs::metadata(above).is_ok_and(|meta| {
            let shared = meta.mode() & 0o022 != 0 && meta.mode() & 0o1000 == 0;
            (meta.uid() == own || meta.uid() == 0) && !shared
        })
    })
}

/// `amx-<uid>` in a boot-volume folder outside the temp directory, the tests' Web root:
/// `/private/tmp` on macOS (the temp directory there is the per-user folder or a fleet step's
/// own; `/tmp` links to `/private/tmp`, so the path is the same spelled and resolved), and
/// `/var/tmp` elsewhere (where the temp directory is often `/tmp`).
#[cfg(unix)]
fn moved_scratch_base() -> PathBuf {
    let tmp = if cfg!(target_vendor = "apple") { "/private/tmp" } else { "/var/tmp" };
    // SAFETY: getuid has no preconditions and cannot fail.
    let uid = unsafe { libc::getuid() };
    PathBuf::from(format!("{tmp}/amx-{uid}"))
}

/// Makes `dir` owner-only (0700) if missing and refuses one another user owns, so no other
/// account can read or replace a test's HOME in a shared folder.
#[cfg(unix)]
fn own_private_dir(dir: &Path) {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    let _ = std::fs::DirBuilder::new().mode(0o700).create(dir);
    let meta = std::fs::symlink_metadata(dir).expect("the moved scratch folder");
    // SAFETY: getuid has no preconditions and cannot fail.
    let uid = unsafe { libc::getuid() };
    assert!(meta.is_dir() && meta.uid() == uid, "{} is not a folder of this user", dir.display());
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
}

/// In the hermetic process: removes its scratch folder at exit, in Cargo's target tmp
/// ([`scratch_base`]) or moved out of it, so a fleet host's disk does not fill with one folder per
/// test process (a target dir that persists kept every one). Only this process's own folder,
/// `amx-proc-<its pid>` (the start again keeps the pid): a process the test starts from this
/// binary has the same HOME and another pid, and its exit must not remove its parent's HOME. A
/// process that aborts leaves its folder; the next test process removes it ([`sweep_dead`]).
/// [`KEEP_SCRATCH`]`=1` keeps it.
#[cfg(unix)]
fn remove_own_scratch_at_exit() {
    fn own_scratch() -> Option<PathBuf> {
        let home = PathBuf::from(std::env::var_os("HOME")?);
        let parent = home.parent()?;
        let name = format!("amx-proc-{}", std::process::id());
        [PathBuf::from(env!("CARGO_TARGET_TMPDIR")), moved_scratch_base()]
            .into_iter()
            .map(|base| base.join(&name))
            .find(|own| parent == own)
    }
    extern "C" fn remove() {
        if let Some(scratch) = own_scratch() {
            let _ = std::fs::remove_dir_all(scratch);
        }
    }
    if !keep_requested() && own_scratch().is_some() {
        // SAFETY: `remove` takes no arguments and only reads the environment and removes files.
        unsafe { libc::atexit(remove) };
    }
}

/// Set to `1` to keep every [`Scratch`] (and the process's own scratch folder) after its test, to
/// look at a failed run's home and logs; each kept [`Scratch`] prints its path.
pub const KEEP_SCRATCH: &str = "ACPMUX_KEEP_SCRATCH";

fn keep_requested() -> bool {
    std::env::var(KEEP_SCRATCH).is_ok_and(|v| v == "1")
}

/// A test's own scratch folder, `<temp dir>/<tag>-p<pid>-<n>`, removed when it drops: when the test
/// returns, fails or panics (unwinding drops it). A harness that removed its folder only at its
/// start left one behind on every run, because each run has another pid: the god bench left 2 GB
/// (a 1 GB daemon log) per run and filled pool VMs to their disk guard (2026-11-17). At its start
/// it removes `<tag>-p<pid>…` folders whose process is gone (one killed before its drop ran); the
/// `p` keeps a tag that ends in digits from reading as another tag's pid. [`KEEP_SCRATCH`]`=1`
/// keeps it and prints its path. `tests/scratch_guard.rs` holds the test files to this: one more
/// hand-made `temp_dir().join(` there fails it.
pub struct Scratch {
    path: PathBuf,
    keep: bool,
}

impl Scratch {
    pub fn new(tag: &str) -> Self {
        Self::under(&std::env::temp_dir(), tag, keep_requested())
    }

    /// In `parent`, kept on drop when `keep` (this guard's own tests).
    pub fn under(parent: &Path, tag: &str, keep: bool) -> Self {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        sweep_dead(parent, &format!("{tag}-p"));
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let path = parent.join(format!("{tag}-p{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)
            .unwrap_or_else(|e| panic!("scratch {}: {e}", path.display()));
        Self { path, keep }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl std::ops::Deref for Scratch {
    type Target = Path;
    fn deref(&self) -> &Path {
        &self.path
    }
}

impl AsRef<Path> for Scratch {
    fn as_ref(&self) -> &Path {
        &self.path
    }
}

/// The keyring of kept credentials of the daemons whose scratch folder is `scratch` ([`vars`]).
pub fn test_keyring(scratch: &Path) -> String {
    scratch.display().to_string()
}

impl Drop for Scratch {
    fn drop(&mut self) {
        acpmux::forget_test_keyring(&test_keyring(&self.path));
        if self.keep {
            eprintln!("{KEEP_SCRATCH}: kept scratch {}", self.path.display());
        } else {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }
}

/// Removes the folders in `parent` named `<prefix><pid>` or `<prefix><pid>-…` whose process is no
/// longer running: left by a test killed before it could remove its own. A live process's folder,
/// and this process's, stay.
pub fn sweep_dead(parent: &Path, prefix: &str) {
    let Ok(entries) = std::fs::read_dir(parent) else { return };
    let own = std::process::id();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(rest) = name.to_str().and_then(|n| n.strip_prefix(prefix)) else { continue };
        let Ok(pid) = rest.split('-').next().unwrap_or("").parse::<u32>() else { continue };
        if pid != own && !alive(pid) && entry.file_type().is_ok_and(|t| t.is_dir()) {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}

/// Whether a process with this pid is running (another user's too: `EPERM` means it is).
#[cfg(unix)]
pub fn alive(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else { return false };
    // SAFETY: signal 0 only checks that the process exists and may be signalled.
    let signalled = unsafe { libc::kill(pid, 0) } == 0;
    signalled || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// No sweep where the check is not written: every folder counts as live.
#[cfg(not(unix))]
pub fn alive(_pid: u32) -> bool {
    true
}

/// The readiness line a `daemon run --ready-fd 1` writes on `stdout`. The daemon's log shares
/// stdout, so a line it logs first (a startup warning) comes before it; each such line goes on
/// to this test's stderr.
pub fn ready_line(stdout: impl std::io::Read) -> String {
    use std::io::BufRead;
    let mut stdout = std::io::BufReader::new(stdout);
    loop {
        let mut line = String::new();
        let read = stdout.read_line(&mut line).expect("read the daemon's stdout");
        assert!(read > 0, "the daemon exited before it was ready");
        if line.contains("\"ready\":true") {
            return line;
        }
        eprint!("daemon before ready: {line}");
    }
}

/// A daemon `daemon run --ready-fd 1` started on `scratch` (its home and socket), with the time
/// from `spawn()` to its readiness line. Dropping it stops the daemon (SIGTERM, then a kill
/// after 30 s); [`ReadyDaemon::stop`] says whether the kill was needed.
pub struct ReadyDaemon {
    pub child: std::process::Child,
    pub socket: PathBuf,
    pub startup: std::time::Duration,
}

impl ReadyDaemon {
    pub fn start(scratch: &Path, env: &[(&str, &str)]) -> Self {
        use std::time::{Duration, Instant};
        let socket = scratch.join("acpmux.sock");
        let mut command = acpmux(scratch);
        command
            .args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
            .env("ACPMUX_HOME", scratch)
            .env("ACPMUX_SOCKET", &socket)
            .env("ACPMUX_CATALOG_FETCH", "0")
            .envs(env.iter().copied())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped());
        let started = Instant::now();
        let mut child = command.spawn().expect("start daemon");
        let stdout = child.stdout.take().expect("daemon stdout");
        let (send, ready) = std::sync::mpsc::sync_channel(1);
        std::thread::spawn(move || {
            let _ = send.send(
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| ready_line(stdout)))
                    .is_ok(),
            );
        });
        let ready = ready.recv_timeout(Duration::from_secs(30));
        let startup = started.elapsed();
        let daemon = Self { child, socket, startup };
        assert_eq!(ready, Ok(true), "the daemon was not ready within 30 s");
        daemon
    }

    /// SIGTERM, then a kill after 30 s; true when the kill was needed.
    pub fn stop(mut self) -> bool {
        self.stop_child()
    }

    fn stop_child(&mut self) -> bool {
        if !matches!(self.child.try_wait(), Ok(None)) {
            return false;
        }
        #[cfg(unix)]
        {
            // SAFETY: the pid of the child this test spawned and has not reaped.
            unsafe { libc::kill(self.child.id() as i32, libc::SIGTERM) };
        }
        #[cfg(not(unix))]
        {
            let _ = self.child.kill();
        }
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        while std::time::Instant::now() < deadline {
            if !matches!(self.child.try_wait(), Ok(None)) {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        true
    }
}

impl Drop for ReadyDaemon {
    fn drop(&mut self) {
        self.stop_child();
    }
}

/// The binary under test. Only for values (a path a daemon passes on, an
/// agent host launcher); start a process with [`acpmux`] or [`command`].
pub fn bin() -> &'static Path {
    // Other workspace test targets reuse the process environment without
    // owning an acpmux executable. They must use their own native runner.
    match option_env!("CARGO_BIN_EXE_acpmux") {
        Some(binary) => Path::new(binary),
        None => panic!("this test target has no acpmux binary"),
    }
}

/// The background-task runner an in-process hub starts (`Hub::set_bg_runner`): the binary under
/// test. The runner child inherits this test process's hermetic environment, which [`enter`]
/// set before `main` (`HERMETIC`), so it never sees the host's PATH or HOME.
pub fn bg_runner() -> PathBuf {
    bin().to_path_buf()
}

/// Whether the daemon may start agent processes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Agents {
    /// `ACPMUX_AGENT_LAUNCH=deny`: no agent, probe, prewarm or sign-in check.
    Deny,
    /// Launches allowed, for a test's own stand-in agent. PATH stays bare.
    StandIn,
}

/// `acpmux` with the hermetic environment, agent launches denied.
pub fn acpmux(scratch: &Path) -> Command {
    command(scratch, Agents::Deny, &[])
}

/// `acpmux` with the hermetic environment; `tools` are host tools (by name,
/// found on the test's PATH) to put on the daemon's PATH besides `python3`.
pub fn command(scratch: &Path, agents: Agents, tools: &[&str]) -> Command {
    command_at(bin(), scratch, agents, tools)
}

/// A specific acpmux build with the same hermetic environment. Differential benchmarks
/// can run one unchanged test harness against base and head without exposing host agents.
pub fn command_at(binary: &Path, scratch: &Path, agents: Agents, tools: &[&str]) -> Command {
    let mut cmd = Command::new(binary);
    apply(&mut cmd, scratch, agents, tools);
    cmd
}

/// The same environment for an async command.
pub fn tokio_command(scratch: &Path, agents: Agents) -> tokio::process::Command {
    let mut cmd = tokio::process::Command::new(bin());
    cmd.env_clear().envs(vars(scratch, agents, &[]));
    cmd
}

/// Clears `cmd`'s environment and sets the hermetic one.
pub fn apply<'c>(
    cmd: &'c mut Command,
    scratch: &Path,
    agents: Agents,
    tools: &[&str],
) -> &'c mut Command {
    cmd.env_clear().envs(vars(scratch, agents, tools))
}

/// This test process as `ACPMUX_TEST_OWNER_PID` names it: `<pid>:<start>`, or the bare pid
/// where its start time cannot be read.
#[cfg(unix)]
pub fn test_owner() -> String {
    let pid = std::process::id();
    match acpmux::daemon::process_start(pid) {
        Some(start) => format!("{pid}:{start}"),
        None => pid.to_string(),
    }
}

/// The hermetic environment as pairs (for an agent host's `SpawnSpec.env`).
pub fn vars(scratch: &Path, agents: Agents, tools: &[&str]) -> Vec<(String, String)> {
    let mut env = platform_vars(&home(scratch), tools);
    // The sessions' own temporary folders (`agent/session_tmp.rs`): in the
    // scratch directory, never the user's `/tmp/acpmux-<uid>` (a debug build reads it).
    #[cfg(unix)]
    env.push((
        "ACPMUX_TEST_SESSION_TMP_BASE".into(),
        scratch.join("session-tmp").display().to_string(),
    ));
    // Every daemon and agent host a process started from here starts ends once this test process
    // exits, even mid-turn, on a panic or a SIGKILL that skips the test's own teardown
    // (`daemon/owner_exit.rs`, debug builds): hosts outlive their daemon on purpose, and 34 test
    // hosts and 8 test daemons ran for days on one lane VM.
    #[cfg(unix)]
    // With its start time, so a reused pid never stands in for this process.
    env.push(("ACPMUX_TEST_OWNER_PID".into(), test_owner()));
    if agents == Agents::Deny {
        env.push(("ACPMUX_AGENT_LAUNCH".into(), "deny".into()));
    }
    // Stand-in harnesses at normal CPU class once their start is over, not the product's
    // background default (`cpu_class.rs`): they time their turns with short sleeps, and at
    // background class on a loaded fleet Mac (load 13 to 21 on 10 performance cores) a Codex-steer
    // turn did not end in 18 to 30 s. `tests/cpu_class.rs` sets background itself.
    env.push((acpmux::cpu_class::ENV.into(), "normal".into()));
    // No spare per harness used (`hub/pool/spare.rs`): a test counts the agents it started.
    // `tests/session_pool.rs` turns it on for the spare's own tests.
    env.push(("ACPMUX_SPARE_HARNESS".into(), "0".into()));
    // Saved peers dial at start, as before they waited to be used (`peer_demand.rs`): a test
    // that writes a peer into config.json reads it linked.
    env.push((acpmux::peer::DIAL_AT_START_ENV.into(), "1".into()));
    // Kept launch credentials in this test's own keyring (`kept_credential.rs`), dropped with its
    // scratch folder, never in the user's keyring: left there for 7 days, they filled the CI
    // user's key quota and a later test's keep was refused on one host and not another.
    env.push((acpmux::TEST_KEYRING_ENV.into(), test_keyring(scratch)));
    env
}

/// `text` as one shell word in single quotes, for a path put into a test's
/// shell script. A Mac mini's checkout path has a space ("Application
/// Support"): unquoted, `python3` got "/Library/Application" (cx-fylng).
pub fn sh_quote(text: impl std::fmt::Display) -> String {
    format!("'{}'", text.to_string().replace('\'', r"'\''"))
}

/// The `HOME` the hermetic environment gives: `<scratch>/home`.
pub fn home(scratch: &Path) -> PathBuf {
    scratch.join("home")
}

/// The folder a test's chats run in when its scratch folder is also its daemon's `ACPMUX_HOME`:
/// `<scratch>-chat`, beside that home and never in it. `acpmux new` refuses a current folder in
/// acpmux's own state folder (`cli/session_folder.rs` `implicit_cwd`, #68193), so a chat folder
/// under the scratch (`<scratch>/p`, `<scratch>/work`) failed each such test's first `new`. Only
/// the path; [`make_chat_folder`] makes it.
pub fn chat_folder(scratch: impl AsRef<Path>) -> PathBuf {
    let scratch = scratch.as_ref();
    let name = scratch.file_name().expect("a scratch folder has a name").to_string_lossy();
    scratch.with_file_name(format!("{name}-chat"))
}

/// Makes `scratch` and its [`chat_folder`], as `create_dir_all(<scratch>/p)` made both.
pub fn make_chat_folder(scratch: impl AsRef<Path>) {
    let scratch = scratch.as_ref();
    std::fs::create_dir_all(scratch).unwrap_or_else(|e| panic!("{}: {e}", scratch.display()));
    let chat = chat_folder(scratch);
    std::fs::create_dir_all(&chat).unwrap_or_else(|e| panic!("{}: {e}", chat.display()));
}

#[cfg(unix)]
fn platform_vars(home: &Path, tools: &[&str]) -> Vec<(String, String)> {
    vec![
        ("PATH".into(), bare_path(tools)),
        ("HOME".into(), home.display().to_string()),
        ("TMPDIR".into(), std::env::temp_dir().display().to_string()),
    ]
}

/// Windows: only what a process needs to start (the system directories and
/// the temp directory), the scratch profile as home. No tool links: the
/// Windows stand-in agents are cmd.exe and the test binary itself.
#[cfg(windows)]
fn platform_vars(home: &Path, tools: &[&str]) -> Vec<(String, String)> {
    assert!(tools.is_empty(), "no host tools on Windows");
    let mut env = Vec::new();
    // What cmd.exe (a Windows stand-in agent) needs to start and find ping.
    for key in ["SystemRoot", "SystemDrive", "windir", "TEMP", "TMP", "ComSpec", "PATHEXT"] {
        if let Ok(value) = std::env::var(key) {
            env.push((key.to_owned(), value));
        }
    }
    let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
    env.push(("PATH".into(), format!(r"{root}\System32;{root}")));
    env.push(("USERPROFILE".into(), home.display().to_string()));
    env.push(("HOME".into(), home.display().to_string()));
    env
}

/// `<dir>:/usr/bin:/bin:/usr/sbin:/sbin`, where `<dir>` (one per process and
/// tool set) links `python3` and `tools` from the test's PATH.
#[cfg(unix)]
pub fn bare_path(tools: &[&str]) -> String {
    format!("{}:/usr/bin:/bin:/usr/sbin:/sbin", tool_dir(tools).display())
}

/// The directory of tool links that [`bare_path`] puts first. A link left by
/// an earlier run (same pid) that points elsewhere is replaced; tests of one
/// process make the links one at a time.
#[cfg(unix)]
pub fn tool_dir(tools: &[&str]) -> PathBuf {
    static LINKS: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _held = LINKS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // A process's links stay until it exits (its daemons run from them); a gone process's go.
    static SWEPT: std::sync::Once = std::sync::Once::new();
    SWEPT.call_once(|| sweep_dead(&std::env::temp_dir(), "amx-bin-"));
    let mut names = vec!["python3"];
    names.extend(tools.iter().copied().filter(|t| *t != "python3"));
    let dir =
        std::env::temp_dir().join(format!("amx-bin-{}-{}", std::process::id(), names.join("-")));
    std::fs::create_dir_all(&dir).unwrap();
    for name in &names {
        let link = dir.join(name);
        let target = host_tool(name);
        if std::fs::read_link(&link).is_ok_and(|t| t == target) {
            continue;
        }
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(&target, &link)
            .unwrap_or_else(|e| panic!("link {} to {}: {e}", target.display(), link.display()));
    }
    dir
}

/// `name` on the test process's own PATH (absolute entries only). For
/// `python3`, the interpreter itself, not a version manager's shim: a shim
/// picks its version from files under HOME, and the daemon's HOME is a
/// scratch folder.
#[cfg(unix)]
fn host_tool(name: &str) -> PathBuf {
    if name == "python3"
        && let Some(python) = std::env::var_os(PYTHON)
    {
        return PathBuf::from(python);
    }
    if let Some(tool) = std::env::var_os(tool_var(name)) {
        return PathBuf::from(tool);
    }
    let found = std::env::var_os("PATH")
        .iter()
        .flat_map(std::env::split_paths)
        .filter(|d| d.is_absolute())
        .map(|d| d.join(name))
        .find(|p| p.is_file())
        .unwrap_or_else(|| panic!("{name} on the test's PATH"));
    if name != "python3" {
        return found;
    }
    static INTERPRETER: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    INTERPRETER
        .get_or_init(|| {
            let out = Command::new(&found)
                .args(["-c", "import sys; print(sys.executable)"])
                .output()
                .unwrap_or_else(|e| panic!("run {}: {e}", found.display()));
            let exe = String::from_utf8(out.stdout).unwrap();
            let exe = PathBuf::from(exe.trim());
            assert!(out.status.success() && exe.is_absolute(), "python3 names no interpreter");
            // `sys.executable` is the path python was started by, which can be
            // a link (ours, too): the file itself.
            std::fs::canonicalize(&exe).unwrap_or(exe)
        })
        .clone()
}

/// The acpmux home of this test process: the hermetic HOME's `.acpmux`, the same for every file.
/// `acpmux::config::set_home_override` is process-wide and only its first call counts, so in a
/// test binary that runs many files (`stand_in_tests/main.rs`) a file that named its own home
/// read and wrote a folder the process did not use. Every file asks here instead.
pub fn process_home() -> PathBuf {
    let account = PathBuf::from(std::env::var_os("HOME").expect("the hermetic HOME"));
    acpmux::config::set_home_override(acpmux::config::default_home_in(&account));
    acpmux::config::home()
}
