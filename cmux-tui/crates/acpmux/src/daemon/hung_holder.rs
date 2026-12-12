//! A daemon that holds its home's lock but whose socket stopped accepting is replaced, never waited
//! on forever. A Mac at load 48-75, 2026-11-27: launchd's daemon held `daemon.lock` for 29 min while
//! its socket refused every connect; four more `daemon run` starts queued behind it, each logging
//! "another daemon holds the lock; waiting for its socket or exit", and `acpmux daemon restart`
//! could not reach it. A manual SIGTERM of the holder brought everything back.
//!
//! Three parts:
//! - Progress: the holder writes `daemon.beat` (its pid, its phase, the wall time) when it takes the
//!   lock, when its socket is bound and at each start step ([`Phase::Starting`], [`step`]), then
//!   from its own accept loop ([`Phase::Serving`]) as it accepts, at most every [`BEAT_EVERY`]
//!   ([`AcceptBeat`]). A waiter's own dial is an accept, so a loop that is polled beats while a
//!   waiter looks; a wedged runtime, an accept loop that never started, or one stuck on a failing
//!   `accept` (EMFILE) writes none; a busy daemon still does. An idle daemon with no dial sets no
//!   timer for it (it beat on a 2 s timer until 2026-11-28: with the home watch's wake for each
//!   write, about 1.5 of an idle daemon's wakeups a second).
//! - Replace: the one standing waiter ([`stand`]) replaces the holder only when both its own probes
//!   of the socket have failed and the holder's beat is stale, for longer than the phase's bound
//!   ([`stalled`]): [`SERVING_STALL`] once it served, [`STARTING_STALL`] before. A slow holder that
//!   answers one probe, or keeps beating, is never touched. The replace is SIGTERM, up to
//!   [`TERM_WAIT`] for the lock to go, then SIGKILL; each signal only after [`verify`] proves the
//!   pid is this home's acpmux daemon: the lock is held, the lock's pid is the owner record's,
//!   the owner record's start time and boot match the live process (no reused pid), its executable
//!   is acpmux and its cwd is this home (a daemon `chdir`s into its home, `daemon::run`).
//! - One waiter: a start that loses the lock takes `daemon.wait.lock`; a second start finding it
//!   held answers its launcher (`waiterStands`) and exits 0. The launcher of that start waits for
//!   the standing one instead of starting another (`connect::start_and_connect`). launchd's own
//!   standby and job waits are not waiters here: a launchd job that exits is restarted after its
//!   ThrottleInterval (a respawn loop, hq#22842), so those keep waiting as before.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// How long a holder that served may neither answer a probe nor beat before it is replaced: about
/// 15 s, seven missed beats in a row. Progress is the accept loop's beat: the loop's own interval
/// ([`BEAT_EVERY`]) fired, so the runtime polls it, and it accepted or did not fail. A busy daemon
/// still beats (handling runs on other tasks); at load 60 a runnable tokio worker waits tens to
/// hundreds of milliseconds for a core, not seconds, so 15 s with no beat and no answer is a hang.
/// Past one runnable thread per core it stretches with the load ([`Bounds::for_load`]).
// timeout: hazard is a holder whose accept loop stopped; fallback is the SIGTERM-then-SIGKILL replace.
pub(crate) const SERVING_STALL: Duration = Duration::from_secs(15);

/// The same for a holder that has not served yet (or an older build that writes no beat): its
/// start beats at each step between the lock and the accept loop ([`step`]), so this bounds one
/// step. The longest is the journal open (`store::open`), seconds on a large home; two minutes
/// leaves a loaded Mac a wide margin and still ends an 8- or 29-minute silent holder.
// timeout: hazard is a start hung between its bind and its accept loop; fallback is the replace.
pub(crate) const STARTING_STALL: Duration = Duration::from_secs(120);

/// How often at most a serving daemon's accept loop writes its beat, as it accepts ([`AcceptBeat`]:
/// one write of a few bytes in place, unsynced).
pub(crate) const BEAT_EVERY: Duration = Duration::from_secs(2);

/// One probe of the holder's socket: connect, hello and `_acpmux/status`. A connect into a queue
/// nobody accepts from waits forever without it (the client's hello has no limit).
// timeout: hazard is a socket whose queue is never accepted; fallback is the next probe.
pub(crate) const PROBE_BOUND: Duration = Duration::from_secs(5);

/// How long a SIGTERM'd holder has to let go of its lock before SIGKILL. Its own stop is bounded
/// at a few seconds (`stop_watchdog.rs`); this leaves room for a loaded machine.
// timeout: hazard is a holder that ignores SIGTERM; fallback is SIGKILL.
pub(crate) const TERM_WAIT: Duration = Duration::from_secs(15);

/// How long a holder that is stopped (SIGSTOP, state `T`) has to let go after SIGTERM before
/// SIGKILL. A stopped process cannot run its SIGTERM handler, so the full [`TERM_WAIT`] only
/// delays the kill; this is one scheduler pass for a process continued meanwhile (SIGCONT runs
/// the pending SIGTERM at once). Applied only on Linux, only to a holder already past the stall rule.
// timeout: hazard is a stopped holder that cannot handle SIGTERM; fallback is SIGKILL.
pub(crate) const STOPPED_TERM_WAIT: Duration = Duration::from_secs(2);

/// Whether `pid` is stopped (`T`/`t` in `/proc/PID/stat`): it runs no code, so it cannot answer
/// or handle SIGTERM. Linux only; elsewhere false, so the full [`TERM_WAIT`] applies.
pub(crate) fn is_stopped(pid: u32) -> bool {
    #[cfg(target_os = "linux")]
    {
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { return false };
        // `pid (comm) S ...`: comm may hold spaces and parens, so the state follows the last ')'.
        stat.rsplit_once(')')
            .is_some_and(|(_, rest)| matches!(rest.trim_start().chars().next(), Some('T' | 't')))
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = pid;
        false
    }
}

/// How long the kernel gets to release a SIGKILL'd holder's lock before the waiter looks again.
// timeout: hazard is a killed holder not reaped yet; fallback is the waiter's next look.
const KILL_WAIT: Duration = Duration::from_secs(5);

/// How often the standing waiter says it still waits: the app's launch ends a start whose log saw
/// no write for 20 s (`AcpmuxDaemonLauncher`), which is how the waiters piled up.
pub(crate) const WAITER_SAYS_EVERY: Duration = Duration::from_secs(10);

/// The stall bounds in use.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Bounds {
    pub serving: Duration,
    pub starting: Duration,
    pub probe: Duration,
    /// How long a holder that uses CPU without answering is taken as busy ([`BUSY_CAP`]).
    pub busy_cap: Duration,
}

impl Bounds {
    pub(crate) const DEFAULT: Bounds = Bounds {
        serving: SERVING_STALL,
        starting: STARTING_STALL,
        probe: PROBE_BOUND,
        busy_cap: BUSY_CAP,
    };

    /// The bounds on a host whose 1-minute load is `load` over `cores` cores: [`Bounds::DEFAULT`]
    /// stretched by [`load_stretch`]. A starved daemon is not a hung one: a 15-core Mac, 2026-12-02
    /// to 12-06, at load 110-330 on 15 cores, logged 62 runtime stalls of its own (p50 18 s,
    /// max 45 s, 44 of them at or over the 15 s serving bound), each a window in which any CLI's
    /// connect judged it hung and replaced it; each replace re-adopts every agent host and
    /// replays the journal, more load on the host that starved it. The probe keeps its bound:
    /// it bounds one dial, not the judgment.
    pub(crate) fn for_load(load: Option<f64>, cores: usize) -> Bounds {
        let stretch = load_stretch(load, cores);
        let Bounds { serving, starting, probe, busy_cap } = Bounds::DEFAULT;
        Bounds {
            serving: serving.mul_f64(stretch),
            starting: starting.mul_f64(stretch).min(MAX_STARTING_STALL),
            probe,
            // A starved host stretches a busy holder's restore as much as its answers.
            busy_cap: busy_cap.mul_f64(stretch),
        }
    }

    /// The bounds for this host now ([`Bounds::for_load`] at its load); debug builds read
    /// `ACPMUX_TEST_STALL_MS` (both stall bounds, the probe a quarter of it) so a test sees a
    /// replace within seconds.
    pub(crate) fn current() -> Bounds {
        #[cfg(debug_assertions)]
        if let Some(ms) =
            std::env::var("ACPMUX_TEST_STALL_MS").ok().and_then(|v| v.trim().parse::<u64>().ok())
        {
            let stall = Duration::from_millis(ms.max(1));
            return Bounds {
                serving: stall,
                starting: stall,
                probe: (stall / 4).max(Duration::from_millis(50)),
                busy_cap: stall * 4,
            };
        }
        Bounds::for_load(host_load(), host_cores())
    }
}

/// How far a stall bound stretches on a loaded host: the runnable threads per core (1-minute load
/// over cores), from 1 (at or under one per core, or an unreadable load) up to [`MAX_STRETCH`].
pub(crate) fn load_stretch(load: Option<f64>, cores: usize) -> f64 {
    let Some(load) = load.filter(|l| l.is_finite()) else { return 1.0 };
    (load / cores.max(1) as f64).clamp(1.0, MAX_STRETCH)
}

/// The most a stall bound stretches: 15 s serving becomes 2 min, still well under the 29-minute
/// silent holder this module exists for.
pub(crate) const MAX_STRETCH: f64 = 8.0;

/// The longest the starting bound stretches to: a start silent for 8 min is replaced at any load.
// timeout: hazard is a start hung between its bind and its accept loop on a loaded host; fallback is the replace.
pub(crate) const MAX_STARTING_STALL: Duration = Duration::from_secs(8 * 60);

/// [`load_stretch`] on this host now: one `getloadavg`, no process spawned.
pub(crate) fn current_stretch() -> f64 {
    load_stretch(host_load(), host_cores())
}

/// `base` stretched by [`load_stretch`] at `load` over `cores`: a bound on work a loaded host only
/// slows (a `ps`, a config read), never one that ends a hung holder.
#[cfg(test)]
pub(crate) fn stretched(base: Duration, load: Option<f64>, cores: usize) -> Duration {
    base.mul_f64(load_stretch(load, cores))
}

/// This host's 1-minute load average (`getloadavg`, one sysctl), or None when unreadable.
fn host_load() -> Option<f64> {
    #[cfg(unix)]
    {
        let mut load = [0f64; 1];
        // SAFETY: `load` holds the one sample asked for.
        (unsafe { libc::getloadavg(load.as_mut_ptr(), 1) } == 1).then_some(load[0])
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// This host's cores, read once.
fn host_cores() -> usize {
    static CORES: OnceLock<usize> = OnceLock::new();
    *CORES
        .get_or_init(|| std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get))
}

/// Where the holder is, as its beat says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Phase {
    /// Holds the lock; its accept loop has not run yet.
    Starting,
    /// Its accept loop runs and accepts.
    Serving,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Phase::Starting => "starting",
            Phase::Serving => "serving",
        }
    }
}

static BEAT_FILE: OnceLock<PathBuf> = OnceLock::new();

pub(crate) fn beat_path(home: &Path) -> PathBuf {
    home.join("daemon.beat")
}

/// This daemon holds `home`'s lock: its beats go to `home`, starting with this one.
pub(crate) fn arm(home: &Path) {
    let _ = BEAT_FILE.set(beat_path(home));
    beat(Phase::Starting);
}

/// One startup step between the lock and the accept loop is done: a starting beat and a log line,
/// so a holder is never silent while it starts. Also a startup mark (`gauges.rs`): a restart that
/// spent 1 s between "socket ready" and "requests ready" said nothing of which step held it
/// (lab daemon-x0.02-idle, 2026-11-29).
pub(crate) fn step(name: &'static str) {
    beat(Phase::Starting);
    crate::gauges::global().mark(name);
    tracing::debug!("daemon start: {name} done");
}

/// Writes this daemon's beat; nothing in a process that holds no home ([`arm`]).
pub(crate) fn beat(phase: Phase) {
    let Some(path) = BEAT_FILE.get() else { return };
    // Debug builds only: a holder as an older build, which writes no beat.
    #[cfg(debug_assertions)]
    if std::env::var_os("ACPMUX_TEST_NO_BEAT").is_some() {
        return;
    }
    if let Err(e) = write_beat(path, phase) {
        tracing::debug!("daemon beat: {e}");
    }
}

/// The accept loop's beat: [`Phase::Serving`] when the loop starts, then at an accept at most
/// every [`BEAT_EVERY`] (a waiter dials each probe; a busy daemon's accepts write no more).
pub(crate) struct AcceptBeat {
    last: Instant,
}

impl AcceptBeat {
    /// The loop starts serving: its first beat.
    pub(crate) fn start() -> Self {
        beat(Phase::Serving);
        Self { last: Instant::now() }
    }

    /// The loop accepted a connection.
    pub(crate) fn accepted(&mut self) {
        if self.due(Instant::now()) {
            beat(Phase::Serving);
        }
    }

    /// Whether an accept at `now` writes a beat (and counts it as written).
    pub(crate) fn due(&mut self, now: Instant) -> bool {
        let due = now.saturating_duration_since(self.last) >= BEAT_EVERY;
        if due {
            self.last = now;
        }
        due
    }

    #[cfg(test)]
    pub(crate) fn at(last: Instant) -> Self {
        Self { last }
    }
}

/// The width every beat is padded to, so each write covers the whole of the one before.
const BEAT_WIDTH: usize = 127;

/// Writes one beat to `path`, in place: one fixed-width write over the file's bytes, no
/// temporary file and no rename. A rename changes the home folder's entries, and the home watch
/// (`agent_host/record_watch.rs`) wakes on each change of that folder: an idle daemon woke for
/// its own beat about once a second (cmux20-bench, 2026-11-28). A reader sees a whole beat
/// ([`beat_of`] reads until two reads agree).
pub(crate) fn write_beat(path: &Path, phase: Phase) -> anyhow::Result<()> {
    let line = json!({"pid": std::process::id(), "phase": phase.name(), "atMs": now_ms()});
    let line = format!("{:<BEAT_WIDTH$}\n", line.to_string());
    #[cfg(unix)]
    {
        use anyhow::Context as _;
        use std::os::unix::fs::FileExt as _;
        crate::config::refuse_lost_home(path)?;
        // Owner-only from creation, through the folder this daemon holds (`home_fs`).
        let file = crate::home_fs::OpenOptions::new()
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)
            .with_context(|| format!("open {}", path.display()))?;
        file.write_all_at(line.as_bytes(), 0)
            .with_context(|| format!("write {}", path.display()))?;
        // A longer beat of an older build (a renamed file of its own width) ends where this one does.
        if file.metadata().map(|m| m.len() != line.len() as u64).unwrap_or(false) {
            file.set_len(line.len() as u64)?;
        }
        Ok(())
    }
    #[cfg(not(unix))]
    crate::config::write_atomic_unsynced(path, line.as_bytes())
}

/// The beat in `home` when `pid` wrote it, with its age: a beat of another pid is a previous
/// daemon's, no beat of this one. A beat from the future (a clock set back) is fresh.
pub(crate) fn beat_of(home: &Path, pid: u32) -> Option<(Phase, Duration)> {
    // The beat is rewritten in place ([`write_beat`]): a read across a write is not taken.
    let path = beat_path(home);
    let mut text = std::fs::read_to_string(&path).ok()?;
    for _ in 0..3 {
        let again = std::fs::read_to_string(&path).ok()?;
        if again == text {
            break;
        }
        text = again;
    }
    let v: Value = serde_json::from_str(text.trim()).ok()?;
    if v.get("pid").and_then(Value::as_u64) != Some(u64::from(pid)) {
        return None;
    }
    let phase = match v.get("phase").and_then(Value::as_str)? {
        "serving" => Phase::Serving,
        _ => Phase::Starting,
    };
    let at = v.get("atMs").and_then(Value::as_u64)?;
    Some((phase, Duration::from_millis(now_ms().saturating_sub(at))))
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// Whether a holder is hung: every probe this waiter made failed for `unanswered`, and its beat
/// (phase and age; `None`: it wrote none, so it is taken as starting since the waiter began) is
/// as old, both at least the phase's bound. Progress on either side keeps it.
pub(crate) fn stalled(
    unanswered: Duration,
    beat: Option<(Phase, Duration)>,
    bounds: Bounds,
) -> bool {
    let (phase, age) = beat.unwrap_or((Phase::Starting, unanswered));
    let bound = match phase {
        Phase::Serving => bounds.serving,
        Phase::Starting => bounds.starting,
    };
    unanswered >= bound && age >= bound
}

/// How much later than planned a waiter's look may come before the waiter itself is taken as not
/// having run: its own probe bound and retry sleep, plus this. On a host at load 100-370 a tokio
/// sleep of 250 ms overruns by a second or two; a gap past this is the process not scheduled.
// timeout: not a deadline; the slack before a late look counts as the waiter's own stall.
pub(crate) const SELF_GAP: Duration = Duration::from_secs(5);

/// The share of one core a holder must have used since the waiter's last look to count as busy,
/// not hung: 1/5. A deadlocked or wedged runtime uses next to none (a timer thread, a sampler);
/// a runtime busy restoring or contended on a lock uses whole cores.
pub(crate) const BUSY_CPU_DIVISOR: u32 = 5;

/// How long a holder that keeps using CPU but never answers is left to finish before the stall
/// rule applies anyway: a holder spinning without serving is still replaced.
// timeout: hazard is a holder that spins on CPU and never answers; fallback is the replace.
pub(crate) const BUSY_CAP: Duration = Duration::from_secs(120);

/// Why a [`Watch`] started its unanswered window again.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Restarted {
    /// The waiter itself did not run for this long past its plan: no probe it skipped is evidence.
    WaiterStalled(Duration),
    /// The holder used this much CPU since the last look: it runs, it is busy, not hung.
    HolderBusy(Duration),
}

/// The standing waiter's judgment of one holder across its looks. An unanswered probe counts
/// toward the stall bound only while both sides were seen to run: a look that came late (the
/// waiter was not scheduled: the host stalled, 2026-12-07 05:09:08Z, "this machine did not run
/// for 17s" and a SIGTERM from a `gh-read` waiter 90 ms later) starts the window again, and so
/// does a holder whose CPU time grew since the last look (busy, not hung; a restart costs every
/// session a re-adoption and cuts the turns in flight, far more than waiting), up to [`BUSY_CAP`].
#[derive(Debug)]
pub(crate) struct Watch {
    pid: u32,
    busy_cap: Duration,
    since: std::time::Instant,
    first: std::time::Instant,
    last_look: std::time::Instant,
    last_cpu_ns: Option<u64>,
}

impl Watch {
    /// A watch of `pid` whose unanswered time began at `since` (the caller's own first dial).
    pub(crate) fn new(pid: u32, since: std::time::Instant, now: std::time::Instant) -> Watch {
        Watch::with_cap(pid, since, now, Bounds::current().busy_cap)
    }

    /// [`Watch::new`] with the busy cap given.
    pub(crate) fn with_cap(
        pid: u32,
        since: std::time::Instant,
        now: std::time::Instant,
        busy_cap: Duration,
    ) -> Watch {
        Watch { pid, busy_cap, since, first: since, last_look: now, last_cpu_ns: None }
    }

    pub(crate) fn pid(&self) -> u32 {
        self.pid
    }

    /// Starts the unanswered window again at `now` (a refusal to replace).
    pub(crate) fn restart(&mut self, now: std::time::Instant) {
        self.since = now;
    }

    /// One look after an unanswered probe. `planned` is the longest a loop turn takes when the
    /// waiter runs (probe bound plus retry sleep); `cpu_ns` the holder's cumulative CPU time now.
    /// Returns how long the holder counts as unanswered and why the window restarted, if it did.
    pub(crate) fn look(
        &mut self,
        now: std::time::Instant,
        planned: Duration,
        cpu_ns: Option<u64>,
    ) -> (Duration, Option<Restarted>) {
        let turn = now.saturating_duration_since(self.last_look);
        let cpu_was = self.last_cpu_ns;
        self.last_cpu_ns = cpu_ns.or(cpu_was);
        self.last_look = now;
        let mut restarted = None;
        if turn > planned + SELF_GAP {
            restarted = Some(Restarted::WaiterStalled(turn - planned));
        } else if let (Some(was), Some(is)) = (cpu_was, cpu_ns) {
            let used = Duration::from_nanos(is.saturating_sub(was));
            if used >= turn / BUSY_CPU_DIVISOR
                && !used.is_zero()
                && now.saturating_duration_since(self.first) < self.busy_cap
            {
                restarted = Some(Restarted::HolderBusy(used));
            }
        }
        if restarted.is_some() {
            self.since = now;
        }
        (now.saturating_duration_since(self.since), restarted)
    }
}

/// The holder's cumulative CPU time, one `proc_pid_rusage` (macOS) or `/proc/PID/stat` read.
pub(crate) fn holder_cpu_ns(pid: u32) -> Option<u64> {
    cmux_tui_platform::process_resources::sample_process(pid).map(|s| s.cpu_ns)
}

/// One log line for a restarted window: the waiter's own stall at info, a busy holder at debug.
pub(crate) fn say_restarted(pid: u32, why: Restarted) {
    match why {
        Restarted::WaiterStalled(gap) => tracing::info!(
            pid,
            gap_ms = u64::try_from(gap.as_millis()).unwrap_or(u64::MAX),
            "this waiter did not run for {}s: the lock holder's unanswered time starts again \
             (a starved host is not a hung daemon)",
            gap.as_secs()
        ),
        Restarted::HolderBusy(used) => tracing::debug!(
            pid,
            cpu_ms = u64::try_from(used.as_millis()).unwrap_or(u64::MAX),
            "the lock holder runs (CPU used since the last look): busy, not hung"
        ),
    }
}

/// Why a pid is not signalled.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// No live process holds the lock.
    NoHolder,
    /// No owner record to prove the holder's identity with.
    NoOwner,
    /// The lock names one pid, the owner record another.
    OwnerMismatch { lock: u32, owner: u32 },
    /// The owner record is this process's.
    Itself,
    /// The pid's start time or boot is not the owner record's (a reused pid), or unreadable.
    NotTheOwner(u32),
    /// Its executable is not acpmux (or unreadable).
    NotAcpmux(u32, Option<PathBuf>),
    /// It runs in another folder than this home (or one unreadable): another home's daemon.
    OtherHome(u32, Option<PathBuf>),
    /// It answers at a socket of its own (another `ACPMUX_SOCKET`, or an older build that writes
    /// no beat): it is not hung, only not at the socket the waiter dials.
    AnswersAt(u32, PathBuf),
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Refusal::NoHolder => write!(f, "no live process holds the lock"),
            Refusal::NoOwner => write!(f, "no owner record names the holder"),
            Refusal::OwnerMismatch { lock, owner } => {
                write!(f, "the lock names pid {lock}, the owner record pid {owner}")
            }
            Refusal::Itself => write!(f, "the holder is this process"),
            Refusal::NotTheOwner(pid) => {
                write!(f, "pid {pid} is not the process the owner record names (reused pid?)")
            }
            Refusal::NotAcpmux(pid, exe) => write!(f, "pid {pid} runs {exe:?}, not acpmux"),
            Refusal::OtherHome(pid, cwd) => write!(f, "pid {pid} runs in {cwd:?}, not this home"),
            Refusal::AnswersAt(pid, socket) => {
                write!(f, "pid {pid} answers at {}; it is not hung", socket.display())
            }
        }
    }
}

/// The pid of `home`'s live lock holder, once proven to be this home's acpmux daemon.
pub(crate) fn verify(home: &Path) -> Result<u32, Refusal> {
    let pid = super::lock::live_holder_pid(&home.join("daemon.lock")).ok_or(Refusal::NoHolder)?;
    let owner = super::supervision::owner(home).ok_or(Refusal::NoOwner)?;
    if owner.pid != pid {
        return Err(Refusal::OwnerMismatch { lock: pid, owner: owner.pid });
    }
    if owner.is_current() || pid == std::process::id() {
        return Err(Refusal::Itself);
    }
    if owner.liveness() != cmux_supervise_core::Liveness::Alive {
        return Err(Refusal::NotTheOwner(pid));
    }
    check_identity(pid, home)
}

/// Whether `pid` runs acpmux in `home`. Unreadable is a refusal: a pid this cannot read is
/// never signalled.
pub(crate) fn check_identity(pid: u32, home: &Path) -> Result<u32, Refusal> {
    let exe = crate::agent_host::tree::exe(pid);
    if !exe.as_deref().is_some_and(is_acpmux_exe) {
        return Err(Refusal::NotAcpmux(pid, exe));
    }
    let cwd = crate::agent_host::tree::cwd(pid);
    if !cwd.as_deref().is_some_and(|cwd| super::lock::same_path(cwd, home)) {
        return Err(Refusal::OtherHome(pid, cwd));
    }
    Ok(pid)
}

fn is_acpmux_exe(exe: &Path) -> bool {
    let me = std::env::current_exe().ok();
    let canonical = me.as_deref().and_then(|me| std::fs::canonicalize(me).ok());
    is_acpmux_exe_of(exe, [me.as_deref(), canonical.as_deref()].into_iter().flatten())
}

/// Whether `exe` (the kernel's path of the holder, symlinks resolved) is acpmux: named `acpmux*`,
/// or named as this binary is, by the path it was started as or by that path resolved. The app
/// bundle's `bin/acpmux` is a symlink to its multicall `bin/cmux`: the kernel names a bundle
/// daemon `cmux` while this start's own path says `acpmux`, so without the resolved name no
/// bundle daemon was ever replaced (a NIGHTLY daemon wedged 14 h, 2026-11-28, every chat stuck).
fn is_acpmux_exe_of<'a>(exe: &Path, me: impl IntoIterator<Item = &'a Path>) -> bool {
    let name = |p: &Path| p.file_name().map(|n| n.to_string_lossy().into_owned());
    let Some(file) = name(exe) else { return false };
    file.starts_with("acpmux") || me.into_iter().filter_map(name).any(|me| me == file)
}

fn signal(pid: u32, sig: libc::c_int) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
    if pid <= 1 {
        return false;
    }
    // SAFETY: a signal to one verified pid; no memory is shared.
    unsafe { libc::kill(pid, sig) == 0 }
}

/// Replaces `home`'s lock holder: SIGTERM, up to [`TERM_WAIT`] for its lock, then SIGKILL, each
/// only to a pid [`verify`] proves. `Ok(pid)`: the pid it stopped (or that stopped meanwhile);
/// the lock is free or another daemon took it. `Err`: nothing was signalled.
pub(crate) async fn replace(home: &Path, why: &str) -> Result<u32, Refusal> {
    let lock = home.join("daemon.lock");
    let pid = verify(home)?;
    if let Some(socket) = answers_somewhere(home, pid).await {
        return Err(Refusal::AnswersAt(pid, socket));
    }
    tracing::warn!(
        pid,
        "{why}: replacing the lock holder (SIGTERM, SIGKILL after {}s)",
        TERM_WAIT.as_secs()
    );
    if !signal(pid, libc::SIGTERM) {
        tracing::warn!(pid, "SIGTERM failed: {}", std::io::Error::last_os_error());
    }
    let term_wait = if is_stopped(pid) { STOPPED_TERM_WAIT } else { TERM_WAIT };
    if super::lock::wait_for_lock_release_with_budget(lock.clone(), Some(term_wait)).await {
        tracing::info!(pid, "the lock holder let go after SIGTERM");
        return Ok(pid);
    }
    // Proven again: in the wait it may have exited and its pid been reused, or a successor taken over.
    match verify(home) {
        Ok(again) if again == pid => {}
        Ok(other) => {
            tracing::info!(pid, "daemon {other} took the lock after SIGTERM; not killing it");
            return Ok(pid);
        }
        Err(refusal) => {
            tracing::info!(pid, "after SIGTERM: {refusal}; no SIGKILL");
            return Ok(pid);
        }
    }
    tracing::warn!(pid, "the lock holder ignored SIGTERM for {}s: SIGKILL", term_wait.as_secs());
    if !signal(pid, libc::SIGKILL) {
        tracing::warn!(pid, "SIGKILL failed: {}", std::io::Error::last_os_error());
    }
    super::lock::wait_for_lock_release_with_budget(lock, Some(KILL_WAIT)).await;
    Ok(pid)
}

/// The socket at which `pid` answers as `home`'s daemon, if any: the socket its lock records,
/// this home's own and this process's `ACPMUX_SOCKET`, each probed within the probe bound. A
/// waiter dials only its own socket, so a holder serving another one (an older build with no
/// beat, or a start with another `ACPMUX_SOCKET`) would look hung to it; this is the check that
/// it is not.
pub(crate) async fn answers_somewhere(home: &Path, pid: u32) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    for socket in super::lock::holder_socket(&home.join("daemon.lock"))
        .into_iter()
        .chain([crate::config::socket_path_for(home, None), crate::config::socket_path()])
    {
        if !candidates.contains(&socket) {
            candidates.push(socket);
        }
    }
    // Concurrently under one probe bound: each candidate's probe is bounded, so the sum of them
    // in turn (three candidates, 15 s) was the replace's slowest step.
    let probe = Bounds::current().probe;
    let probes = candidates.into_iter().map(|socket| async move {
        let status = async {
            let client = crate::client::Client::connect(&socket).await.ok()?;
            client.request(crate::rpc::method::MUX_STATUS, json!({})).await.ok()
        };
        let Ok(Some(status)) = tokio::time::timeout(probe, status).await else { return None };
        let ours = status.get("pid").and_then(Value::as_u64) == Some(u64::from(pid))
            || status
                .get("home")
                .and_then(Value::as_str)
                .is_some_and(|h| super::lock::same_path(Path::new(h), home));
        ours.then_some(socket)
    });
    futures::future::join_all(probes).await.into_iter().flatten().next()
}

fn wait_lock_path(home: &Path) -> PathBuf {
    home.join("daemon.wait.lock")
}

/// The one waiter of a home, while it stands.
pub(crate) struct Standing(#[allow(dead_code)] Option<cmux_file_lock::FileLock>);

/// Takes `home`'s waiter lock; `Err(pid)` when another start holds it (0: its pid unread). A
/// lock file that cannot be opened leaves this start a waiter as before: the gate never stops
/// the only waiter.
pub(crate) fn stand(home: &Path) -> Result<Standing, u32> {
    use std::os::unix::fs::FileExt;
    let Ok(file) = crate::config::private_state_rw(&wait_lock_path(home)) else {
        return Ok(Standing(None));
    };
    match cmux_file_lock::FileLock::try_take(file, cmux_file_lock::Kind::Exclusive) {
        Ok(lock) => {
            let me = format!("{}\n", std::process::id());
            if lock.file().set_len(0).is_ok() {
                let _ = lock.file().write_at(me.as_bytes(), 0);
            }
            Ok(Standing(Some(lock)))
        }
        Err(cmux_file_lock::LockError::Busy(file)) => {
            let mut buf = [0u8; 16];
            let n = file.read_at(&mut buf, 0).unwrap_or(0);
            let read = buf.get(..n).unwrap_or(&[]);
            let pid = std::str::from_utf8(read).ok().and_then(|t| t.trim().parse().ok());
            Err(pid.unwrap_or(0))
        }
        Err(cmux_file_lock::LockError::Io(_)) => Ok(Standing(None)),
    }
}

/// Whether a start stands as `home`'s waiter now.
pub(crate) fn waiter_stands(home: &Path) -> bool {
    std::fs::File::open(wait_lock_path(home)).is_ok_and(|file| {
        cmux_file_lock::FileLock::held_elsewhere(&file, cmux_file_lock::Kind::Exclusive)
            .unwrap_or(false)
    })
}

/// A readiness line saying another start stands as the waiter ([`stand`]).
pub(crate) fn says_waiter_stands(ready: &str) -> bool {
    serde_json::from_str::<Value>(ready.trim())
        .ok()
        .and_then(|v| v.get("waiterStands").and_then(Value::as_bool))
        == Some(true)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hung_holder_tests.rs"]
mod tests;
