//! The event loop: turns platform wakes into [`Input`]s, runs the
//! [`Machine`], and executes its [`Action`]s through the [`Platform`]
//! trait (Linux: `crate::linux::LinuxPlatform`; tests: a fake).
//!
//! One thread, one blocking wait. Every wake is a kernel event (clock set,
//! address change, file write, signal, process exit, one-shot timer) or the
//! pause watch's report of a resume. The agent thread has no tick; the
//! pause watch's thread sleeps [`PAUSE_TICK`] at a time and wakes it only
//! after a pause.

use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::time::Duration;

use cmux_server_core::layout::Layout;
use cmux_server_core::platform::InstallMode;
use cmux_server_core::role::Role;

use crate::machine::{Action, DaemonState, HostLook, Input, Machine, Observation};
use crate::roles::{Roles, event_name};
use crate::status::Status;

/// One kernel event the platform woke for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wake {
    /// An identity client accepted before this turn's metadata observation.
    Identity,
    /// The realtime clock was set (`TFD_TIMER_CANCEL_ON_SET`) and moved
    /// against the boot clock by at least [`RESUME_CLOCK_JUMP_NS`]: the
    /// machine was paused, restored or forked.
    ClockSet,
    /// The realtime clock was set but moved against the boot clock by less
    /// than [`RESUME_CLOCK_JUMP_NS`]: a provider's clock sync (Freestyle sets
    /// it on every exec and file operation), not a resume.
    ClockAdjusted,
    /// The pause watch woke more than [`PAUSE_GAP`] past its tick on the
    /// boot clock: the machine was stopped while its boot clock kept running
    /// (Freestyle), so no clock set moved realtime against it.
    Paused,
    /// The set of global addresses changed (rtnetlink, filtered).
    Address,
    /// The driver wrote `/run/cmux/instance-id`.
    DriverFile,
    /// The bake wrote `/etc/cmux/bake-instance-id`.
    BakeFile,
    /// `server.json` was written.
    ConfigFile,
    /// `/var/lib/cmux/carrier.json` was written.
    CarrierFile,
    /// The observation retry timer.
    Retry,
    /// The periodic announce timer.
    AnnounceTimer,
    /// SIGTERM or SIGINT.
    Terminate,
    /// SIGCHLD or the session host's pidfd: reap.
    ProcessExit,
    Rearm,
    Backoff,
    StopDeadline,
    /// The look timer of an old-build session host waiting to be replaced.
    HostLook,
}

/// How far the realtime clock must move against the boot clock for a clock
/// set to count as a resume. A snapshot restore (pause, fork) freezes the boot
/// clock, so the set that follows moves realtime by the whole time the machine
/// was stopped; a provider's sync on a running machine moves it by its drift.
pub const RESUME_CLOCK_JUMP_NS: i128 = 2_000_000_000;

/// The wake for a clock set that moved `realtime - boottime` from
/// `before_ns` to `after_ns`.
pub fn clock_set_wake(before_ns: i128, after_ns: i128) -> Wake {
    if (after_ns - before_ns).abs() >= RESUME_CLOCK_JUMP_NS {
        Wake::ClockSet
    } else {
        Wake::ClockAdjusted
    }
}

/// How long the pause watch sleeps (monotonic) between two looks at the
/// boot clock. A pause longer than `PAUSE_TICK + PAUSE_GAP` (4 s) is always
/// found as a resume; one longer than `PAUSE_TICK + STOP_GAP` (3 s) is
/// counted as a stop for the updater ([`stopped_for`]).
///
/// One second, not ten: Freestyle keeps the boot clock running through a
/// pause, so the watch is the only thing that sees one, and with a 10 s tick
/// a pause under about 30 s was never counted. wake-echo run 46000366770
/// (2026-11-27): pauses of 5.6 s and 7.9 s went uncounted, the updater took
/// no resume hold. The run showed the session host replaced at the wake
/// ("daemon restarted across the wake"); that a build flip did it is
/// inferred from the missing hold, not read from the updater's log.
pub const PAUSE_TICK: Duration = Duration::from_secs(1);

/// How far past [`PAUSE_TICK`] the boot clock must have moved during one
/// sleep for it to count as a pause. An NTP slew moves the boot clock by at
/// most 0.5 ms a second and a step never moves it, so 3 s is no clock sync,
/// and it stays past [`STOP_GAP`], so a scheduling delay that only holds an
/// update does not reset the roles' connections.
///
/// 3 s, not 20: a resume after a shorter pause reached no role, so the Cloud
/// role's wake timing (`cloud/wake_echo.rs`) never started for it and the
/// census missed every person's quick return. wake-echo runs 46179135080 and
/// 46183663043 (2026-11-28): pauses with 7-20 s of boot clock between looks,
/// 5 s holds, got no wake block; only the 27, 29 and 68 s gaps did. A false
/// resume costs one resume report and a fresh HTTPS connection.
pub const PAUSE_GAP: Duration = Duration::from_secs(3);

/// How far past [`PAUSE_TICK`] one sleep must end for the updater to count a
/// stop ([`stopped_for`]): a pause too short for the supervisor's resume
/// ([`PAUSE_GAP`]), but long enough that a flip right after it can land at
/// the wake. A long scheduling delay counts too; that only holds an update.
pub const STOP_GAP: Duration = Duration::from_secs(2);

/// How often, at most, the watch rewrites its record file when nothing was
/// counted ([`PauseWatch::persist_to`]): a count is written at once, a plain
/// look at most this often, so a 1 s tick is no 1 Hz write to disk. Another
/// process's copy takes the watch as waking only past this and a pause
/// ([`PauseSeen::waking`]).
pub const RECORD_EVERY: Duration = Duration::from_secs(10);

/// How long the machine was stopped, at least, during a pause-watch sleep
/// that read the boot clock at `before_ns` and again at `after_ns`; `None`
/// when the sleep ended within [`PAUSE_GAP`] of its tick.
pub fn paused_for(before_ns: i128, after_ns: i128) -> Option<Duration> {
    late_past(before_ns, after_ns, PAUSE_GAP)
}

/// [`paused_for`] with [`STOP_GAP`]: the stops the updater counts.
pub fn stopped_for(before_ns: i128, after_ns: i128) -> Option<Duration> {
    late_past(before_ns, after_ns, STOP_GAP)
}

fn late_past(before_ns: i128, after_ns: i128, gap: Duration) -> Option<Duration> {
    let late = after_ns - before_ns - i128::try_from(PAUSE_TICK.as_nanos()).ok()?;
    if late <= i128::try_from(gap.as_nanos()).ok()? {
        return None;
    }
    Some(Duration::from_nanos(u64::try_from(late).unwrap_or(u64::MAX)))
}

fn nanos(d: Duration) -> i128 {
    i128::try_from(d.as_nanos()).unwrap_or(i128::MAX)
}

/// What the pause watch has seen, for every thread of this process: the boot
/// clock at its last look (ns, 0 for never) and how many pauses it found. The
/// supervisor's `Wake::Paused` comes from the same looks; the updater holds a
/// flip on a pause counted after the last one it handled
/// ([`PauseWatch::pause_seq`]), or while the watch is still waking from one
/// ([`PauseWatch::waking`]). A restore that stops the boot clock moves
/// neither: the updater's own `realtime - boottime` look covers that.
#[derive(Debug, Default)]
pub struct PauseWatch {
    last_look_ns: std::sync::atomic::AtomicI64,
    pauses: std::sync::atomic::AtomicU64,
    /// The look the last counted pause came after (its `last_look_ns` then),
    /// or [`PAUSE_FROM_NONE`]: which wake a count is ([`PauseSeen::pause_from_ns`]).
    pause_from_ns: std::sync::atomic::AtomicI64,
    /// Odd while a look is being published: a reader that sees it odd, or
    /// changed across its reads, reads again ([`PauseWatch::seen`]).
    version: std::sync::atomic::AtomicU64,
    /// One publisher at a time (the watch's thread, the supervisor's clock-set
    /// wake, a reread of the record), and one write of the file.
    publish: std::sync::Mutex<()>,
    /// Where this watch writes its record ([`PauseWatch::persist_to`]).
    file: std::sync::OnceLock<std::path::PathBuf>,
    /// Where this watch reads its record from at every look ([`PauseWatch::load`]).
    source: std::sync::OnceLock<std::path::PathBuf>,
    /// The count and look last written to `file` ([`RECORD_EVERY`]); a look
    /// of `i64::MIN` for never.
    written: std::sync::Mutex<(u64, i64)>,
}

/// The pause watch of this process (the Linux platform's thread feeds it).
pub static PAUSES: PauseWatch = PauseWatch::new();

impl PauseWatch {
    pub const fn new() -> Self {
        Self {
            last_look_ns: std::sync::atomic::AtomicI64::new(0),
            pauses: std::sync::atomic::AtomicU64::new(0),
            pause_from_ns: std::sync::atomic::AtomicI64::new(PAUSE_FROM_NONE),
            version: std::sync::atomic::AtomicU64::new(0),
            publish: std::sync::Mutex::new(()),
            file: std::sync::OnceLock::new(),
            source: std::sync::OnceLock::new(),
            written: std::sync::Mutex::new((0, i64::MIN)),
        }
    }

    /// One look of the watch at boot time `now_ns`: whether it found a pause.
    pub fn looked(&self, now_ns: i128, paused: bool) {
        let look = i64::try_from(now_ns).unwrap_or(i64::MAX);
        self.publish_with(|pauses, last_look, from| {
            if paused { (pauses + 1, look, last_look) } else { (pauses, look, from) }
        });
    }

    /// A resume another way found (a clock set that moved realtime against
    /// the boot clock, where the boot clock stops).
    pub fn found(&self) {
        self.publish_with(|pauses, last_look, _| (pauses + 1, last_look, PAUSE_FROM_NONE));
    }

    /// Publishes the count and the last look `next` makes of the current
    /// ones as one look: the version is odd while the fields change, so a
    /// reader never takes one field old and the other new. Then the file,
    /// both fields in one rename.
    fn publish_with(&self, next: impl FnOnce(u64, i64, i64) -> (u64, i64, i64)) {
        use std::sync::atomic::Ordering;
        let _one = self.publish.lock().unwrap_or_else(|e| e.into_inner());
        let (pauses, last_look, from) = next(
            self.pauses.load(Ordering::SeqCst),
            self.last_look_ns.load(Ordering::SeqCst),
            self.pause_from_ns.load(Ordering::SeqCst),
        );
        self.version.fetch_add(1, Ordering::SeqCst);
        self.pauses.store(pauses, Ordering::SeqCst);
        self.last_look_ns.store(last_look, Ordering::SeqCst);
        self.pause_from_ns.store(from, Ordering::SeqCst);
        self.version.fetch_add(1, Ordering::SeqCst);
        self.write(pauses, last_look, from);
    }

    /// The count and the last look together, as one look of the watch saw
    /// them: a reader that took the old count with the new look would miss
    /// the pause that look just found.
    pub fn seen(&self) -> PauseSeen {
        use std::sync::atomic::Ordering;
        self.refresh();
        loop {
            let version = self.version.load(Ordering::SeqCst);
            if version % 2 == 1 {
                std::hint::spin_loop();
                continue;
            }
            let pauses = self.pauses.load(Ordering::SeqCst);
            #[cfg(test)]
            between_reads();
            let last_look_ns = i128::from(self.last_look_ns.load(Ordering::SeqCst));
            let pause_from_ns = i128::from(self.pause_from_ns.load(Ordering::SeqCst));
            if self.version.load(Ordering::SeqCst) == version {
                let waking_after_ns = if self.source.get().is_some() {
                    // Another process's record: written at most every RECORD_EVERY.
                    nanos(RECORD_EVERY + PAUSE_TICK + PAUSE_GAP)
                } else {
                    nanos(PAUSE_TICK + STOP_GAP)
                };
                return PauseSeen { pauses, last_look_ns, pause_from_ns, waking_after_ns };
            }
        }
    }

    /// How many pauses were found so far: a reader that keeps the count it
    /// last handled sees every newer one, whenever it was found.
    pub fn pause_seq(&self) -> u64 {
        self.seen().pauses
    }

    /// Whether the watch has not looked for longer than a pause takes to find
    /// ([`paused_for`] from its last look) at boot time `now_ns`: it is still
    /// waking from one. False while no watch runs.
    pub fn waking(&self, now_ns: i128) -> bool {
        self.seen().waking(now_ns)
    }

    /// From now on, every look and pause found is also written to `path`, so
    /// the processes that flip outside this one (the operator's `cmux host
    /// update check`) read the same record ([`PauseWatch::load`]).
    pub fn persist_to(&self, path: std::path::PathBuf) {
        let _ = self.file.set(path);
        *self.written.lock().unwrap_or_else(|e| e.into_inner()) = (0, i64::MIN);
        self.publish_with(|pauses, last_look, from| (pauses, last_look, from));
    }

    /// The record another process wrote at `path`, read again at every look
    /// (an empty one, which never counts a stop, while there is none or it is
    /// unreadable).
    pub fn load(path: &Path) -> PauseWatch {
        let watch = PauseWatch::new();
        let _ = watch.source.set(path.to_path_buf());
        watch.refresh();
        watch
    }

    /// Whether the watch has looked at all (a watch runs, here or in the
    /// process that writes the record this one reads).
    pub fn has_looked(&self) -> bool {
        self.seen().last_look_ns != 0
    }

    /// The record as `{"last_look_ns", "pauses", "pause_from_ns"}`, written
    /// beside and renamed so a reader never sees half of it. Errors are
    /// dropped: a record that can't be written leaves the other processes
    /// reading none.
    fn write(&self, pauses: u64, last_look_ns: i64, pause_from_ns: i64) {
        let Some(path) = self.file.get() else { return };
        {
            let mut written = self.written.lock().unwrap_or_else(|e| e.into_inner());
            let every = i64::try_from(RECORD_EVERY.as_nanos()).unwrap_or(i64::MAX);
            let fresh = written.1 != i64::MIN
                && written.0 == pauses
                && last_look_ns >= written.1
                && last_look_ns - written.1 < every;
            if fresh {
                return;
            }
            *written = (pauses, last_look_ns);
        }
        let body = serde_json::json!({
            "last_look_ns": last_look_ns,
            "pauses": pauses,
            "pause_from_ns": pause_from_ns,
        });
        let part = path.with_extension("json.part");
        if std::fs::write(&part, body.to_string()).is_ok() {
            #[cfg(test)]
            before_rename();
            let _ = std::fs::rename(&part, path);
        }
    }

    /// Reads the record again when this watch is another process's copy.
    fn refresh(&self) {
        let Some(path) = self.source.get() else { return };
        let read = std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok());
        let field = |name: &str| read.as_ref().and_then(|v| v.get(name));
        let look = field("last_look_ns").and_then(serde_json::Value::as_i64).unwrap_or(0);
        let pauses = field("pauses").and_then(serde_json::Value::as_u64).unwrap_or(0);
        // A record from before the field names no wake: its counts are never the refresh's own.
        let from =
            field("pause_from_ns").and_then(serde_json::Value::as_i64).unwrap_or(PAUSE_FROM_NONE);
        self.publish_with(|_, _, _| (pauses, look, from));
    }
}

/// One consistent look at a [`PauseWatch`] ([`PauseWatch::seen`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PauseSeen {
    /// How many pauses were found so far.
    pub pauses: u64,
    /// The boot clock at the watch's last look (ns, 0 for never).
    pub last_look_ns: i128,
    /// The look the last counted pause came after ([`PAUSE_FROM_NONE`] when
    /// none, or when it was found another way): a count is the wake from a
    /// given look only when this names that look.
    pub pause_from_ns: i128,
    /// How long since the last look the watch is still waking ([`PauseSeen::waking`]):
    /// a tick and [`STOP_GAP`] in the watch's own process, a record write
    /// ([`RECORD_EVERY`]), a tick and [`PAUSE_GAP`] in a copy read from its file.
    pub waking_after_ns: i128,
}

/// [`PauseSeen::pause_from_ns`] for no pause counted after a look: a clock
/// set's [`PauseWatch::found`], a record without the field, or none yet.
pub const PAUSE_FROM_NONE: i64 = -1;

impl PauseSeen {
    /// Whether the watch, as seen, has not looked for longer than a pause
    /// takes to find at boot time `now_ns`: it is still waking from one.
    pub fn waking(&self, now_ns: i128) -> bool {
        self.last_look_ns != 0 && now_ns - self.last_look_ns > self.waking_after_ns
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once inside the next [`PauseWatch::seen`] on this thread, between
    /// its reads: a test's publish interleaved with the read.
    pub static BETWEEN_READS: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn between_reads() {
    if let Some(publish) = BETWEEN_READS.with(|hook| hook.borrow_mut().take()) {
        publish();
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once after a pause record's temporary file is written and before
    /// the atomic rename publishes it. Tests use this to hold the publication
    /// open while the updater reads the target path.
    pub static BEFORE_RENAME: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn before_rename() {
    if let Some(publish) = BEFORE_RENAME.with(|hook| hook.borrow_mut().take()) {
        publish();
    }
}

/// Wall time within which a clock set and a pause-watch gap are the same
/// resume. Each fires within about a second of the resume, and on a provider
/// that has one of them the other never fires.
pub const SAME_RESUME_NS: i128 = 10_000_000_000;

/// The detector a resume signal came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResumeSource {
    /// A clock set that moved realtime against the boot clock.
    ClockSet,
    /// The pause watch's gap on the boot clock.
    PauseWatch,
}

/// One resume can reach the agent both as a clock set and as a pause-watch
/// gap (a provider whose boot clock runs through a pause and whose realtime
/// is set late). A signal within [`SAME_RESUME_NS`] of the last resume from
/// the other detector is that resume, seen again: a clock sync. Each detector
/// fires once per resume, so a second signal from the same detector is
/// always a new resume, and a resume absorbs at most one signal from the
/// other.
#[derive(Debug, Default)]
pub struct ResumeOnce {
    /// The last resume that has not yet absorbed the other detector's signal.
    last: Option<(ResumeSource, i128)>,
}

impl ResumeOnce {
    /// Whether a resume signal from `source` at wall time `wall_ns` is a new
    /// resume.
    pub fn first(&mut self, source: ResumeSource, wall_ns: i128) -> bool {
        let same = self.last.is_some_and(|(last_source, last_ns)| {
            last_source != source && (wall_ns - last_ns).abs() < SAME_RESUME_NS
        });
        self.last = if same { None } else { Some((source, wall_ns)) };
        !same
    }
}

/// A reaped process the machine cares about.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Exit {
    Daemon {
        lived_ms: u64,
    },
    /// The last announce helper exited.
    Announce,
}

/// The syscall boundary of the agent.
pub trait Platform {
    /// End remote authority before a potentially blocking clone/metadata read.
    fn invalidate_remote_authority(&self) {}
    /// A resume: read the agent harnesses' executables back into the page cache the pause dropped
    /// (`cloud/page_in.rs`), off the poll loop.
    fn page_in_harnesses(&self) {}
    /// Blocks until at least one wake.
    fn wait(&mut self) -> io::Result<Vec<Wake>>;
    /// Collects exits after a [`Wake::ProcessExit`].
    fn reap(&mut self) -> Vec<Exit>;
    /// One metadata read (single reader, bounded attempts) plus the bound
    /// and bake files.
    fn observe(&mut self) -> Observation;
    /// Supervises a session host left by a previous agent run; returns its
    /// pid.
    fn adopt_daemon(&mut self) -> Option<u32>;
    /// Runs one effect. `Ok(Some(input))` is a follow-up the effect
    /// produced at once (a failed spawn is an immediate exit; an announce
    /// with nothing to send is done).
    fn run(&mut self, action: &Action) -> io::Result<Option<Input>>;
    /// The supervised session host's pid.
    fn daemon_pid(&self) -> Option<u32>;
    /// Whether the supervised session host runs with another relay carrier
    /// route than `carrier.json` names now (`carrier_entry.rs`).
    fn carrier_changed(&mut self) -> bool {
        false
    }
    /// Whether the adopted session host runs another executable than the
    /// installed build's (`/proc/<pid>/exe` against the canonical session
    /// host binary): an update flipped the build under it.
    fn build_changed(&mut self) -> bool {
        false
    }
    /// One look at the adopted old-build host's carrier sessions.
    fn look_host(&mut self) -> HostLook {
        HostLook { attached: Some(0), ..HostLook::default() }
    }
    /// Publishes the status file.
    fn write_status(&mut self, status: &Status) -> io::Result<()>;

    /// Count one session host stop, with its cause, in the persisted per-day budget of the
    /// supervisor contract (`cmux-supervise-core`); where the budget stands after it. `None`
    /// where nothing is kept.
    fn record_stop(
        &mut self,
        _cause: cmux_supervise_core::StopCause,
    ) -> Option<cmux_supervise_core::BudgetState> {
        None
    }

    /// Where the session host's restart budget stands, for the status.
    fn restart_budget(&self) -> Option<cmux_supervise_core::BudgetState> {
        None
    }
    /// Answers accepted identity clients only after the fresh observation's actions.
    fn reply_identity(&mut self, _settled_instance: Option<&str>) {}
}

/// Lines for the journal (stderr) and, optionally, an action log file.
pub struct ActionLog {
    file: Option<File>,
    seq: u64,
}

impl ActionLog {
    pub fn new(path: Option<&Path>) -> io::Result<Self> {
        let file = match path {
            Some(path) => Some(OpenOptions::new().create(true).append(true).open(path)?),
            None => None,
        };
        Ok(Self { file, seq: 0 })
    }

    pub fn line(&mut self, text: &str) {
        self.seq += 1;
        eprintln!("cmux-host: {text}");
        if let Some(file) = self.file.as_mut() {
            let _ = writeln!(file, "{} {text}", self.seq);
        }
    }
}

fn describe(action: &Action) -> String {
    match action {
        Action::Reseed(id)
        | Action::WriteBound(id)
        | Action::Rekey(id)
        | Action::CommitBind(id) => {
            format!("{} id={id}", action.name())
        }
        Action::ArmBackoff(ms) | Action::ArmRetry(ms) | Action::ArmHostLook(ms) => {
            format!("{} ms={ms}", action.name())
        }
        Action::ReplaceOldHost(why) => format!("{} why={}", action.name(), why.name()),
        Action::Notify(event) => format!("{} event={}", action.name(), event_name(event)),
        Action::StartRoles(id) => format!("{} id={}", action.name(), id.as_deref().unwrap_or("-")),
        other => other.name().to_owned(),
    }
}

/// The agent: machine, roles and log over one platform.
pub struct Agent<P: Platform> {
    platform: P,
    machine: Machine,
    roles: Roles,
    log: ActionLog,
    last_wake: &'static str,
    wakes: u64,
    /// (first agent start on this VM disk, an earlier agent already ran): the marker read once at start.
    first_start: (u64, bool),
}

impl<P: Platform> Agent<P> {
    /// `install`: the layout and mode roles receive in their context, or
    /// why it could not be resolved.
    pub fn new(
        platform: P,
        roles: Vec<Box<dyn Role>>,
        install: Result<(Layout, InstallMode), String>,
        log: ActionLog,
    ) -> Self {
        let roles = Roles::new(roles, install);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let first_start =
            crate::status::MachineFacts::mark(Path::new(crate::config::MACHINE_MARKER), now);
        Self {
            platform,
            machine: Machine::new(),
            roles,
            log,
            last_wake: "start",
            wakes: 0,
            first_start,
        }
    }

    pub fn machine(&self) -> &Machine {
        &self.machine
    }

    pub fn platform(&self) -> &P {
        &self.platform
    }

    /// Runs until SIGTERM or SIGINT. The session host keeps running.
    pub fn run(&mut self) -> io::Result<()> {
        let adopted = self.platform.adopt_daemon();
        if let Some(pid) = adopted {
            self.log.line(&format!("adopt-daemon pid={pid}"));
        }
        let first = self.platform.observe();
        let mut boot =
            vec![Input::Boot { adopted_daemon: adopted.is_some() }, Input::Observed(first)];
        // A session host kept from before an agent restart may run with an
        // older carrier route.
        if adopted.is_some() && self.platform.carrier_changed() {
            boot.push(Input::CarrierChanged);
        }
        // Or from before an update's flip (`KillMode=process`: the restart
        // kept it): replaced once no person's session is in the way.
        if adopted.is_some() && self.platform.build_changed() {
            boot.push(Input::BuildChanged);
        }
        if self.dispatch(boot) {
            return Ok(());
        }
        loop {
            let wakes = self.platform.wait()?;
            self.wakes += 1;
            let inputs = self.translate(&wakes);
            let exiting = self.dispatch(inputs);
            let settled = (!exiting && self.machine.identity_settled())
                .then(|| self.machine.current_id())
                .flatten();
            self.platform.reply_identity(settled);
            if exiting {
                self.publish();
                return Ok(());
            }
        }
    }

    /// Inputs in a safe order: the retry flag first, then the observation
    /// (so nothing restarts on stale state, P2-2), then everything else,
    /// shutdown last.
    fn translate(&mut self, wakes: &[Wake]) -> Vec<Input> {
        let mut first = Vec::new();
        let mut rest = Vec::new();
        let mut observe = false;
        // A wake a clone gives (P2-1): a failed read then retries even
        // while the session host runs.
        let mut clone_signal = false;
        let mut resumed = false;
        let mut terminate = false;
        for wake in wakes {
            match wake {
                Wake::Identity => {
                    observe = true;
                    // Failure must fence an inherited identity, just like a clone signal.
                    clone_signal = true;
                }
                Wake::ClockSet | Wake::Paused => {
                    self.platform.invalidate_remote_authority();
                    self.platform.page_in_harnesses();
                    resumed = true;
                    observe = true;
                    clone_signal = true;
                }
                // A clock sync on a running machine: the metadata is read
                // again with the clone signal (a failed read still fences
                // the identity), but remote authority, the roles and their
                // receivers stay up and no `Resumed` is sent. Ending them
                // here dropped the Native receiver on every provider exec.
                Wake::ClockAdjusted => {
                    observe = true;
                    clone_signal = true;
                }
                // A change of the global address set: roles rebind and the
                // metadata is read again with a fresh retry budget. Not a
                // resume: no Resumed event, no announce.
                Wake::Address => {
                    first.push(Input::AddressesChanged);
                    observe = true;
                }
                Wake::ConfigFile => rest.push(Input::ConfigChanged),
                Wake::CarrierFile => {
                    if self.platform.carrier_changed() {
                        rest.push(Input::CarrierChanged);
                    }
                }
                Wake::DriverFile => {
                    self.platform.invalidate_remote_authority();
                    observe = true;
                    clone_signal = true;
                }
                Wake::BakeFile => observe = true,
                Wake::Retry => {
                    first.push(Input::RetryElapsed);
                    observe = true;
                }
                Wake::AnnounceTimer => rest.push(Input::AnnounceTick),
                Wake::Terminate => terminate = true,
                Wake::ProcessExit => {
                    for exit in self.platform.reap() {
                        match exit {
                            Exit::Daemon { lived_ms } => rest.extend(self.daemon_exit(lived_ms)),
                            Exit::Announce => rest.push(Input::AnnounceDone),
                        }
                    }
                }
                Wake::Rearm => rest.push(Input::RearmElapsed),
                Wake::Backoff => rest.push(Input::BackoffElapsed),
                Wake::StopDeadline => rest.push(Input::StopDeadline),
                Wake::HostLook => rest.push(Input::HostLookElapsed),
            }
        }
        if let Some(wake) = wakes.first() {
            self.last_wake = wake_name(*wake);
        }
        if observe {
            let mut obs = self.platform.observe();
            obs.clone_signal = clone_signal;
            first.push(Input::Observed(obs));
        }
        if resumed {
            first.push(Input::ResumeSignal);
        }
        first.extend(rest);
        if terminate {
            first.push(Input::Shutdown);
        }
        first
    }

    /// Runs inputs and their follow-ups; `true` when the loop must exit.
    /// A step's follow-ups run before the next queued input.
    fn dispatch(&mut self, inputs: impl IntoIterator<Item = Input>) -> bool {
        let mut queue: VecDeque<Input> = inputs.into_iter().collect();
        let mut exit = false;
        while let Some(input) = queue.pop_front() {
            let actions = self.machine.step(input);
            let follow = self.run_step(&actions, &mut exit);
            for input in follow.into_iter().rev() {
                queue.push_front(input);
            }
        }
        if !exit {
            self.publish();
        }
        exit
    }

    /// Runs one step's actions. The identity group (reseed, drop, write)
    /// is guarded: its first failure skips the rest of the group (up to
    /// and including `CommitBind`) and answers `BindFailed`, so nothing
    /// spawns on inherited identity. Actions after the group (`Ready`)
    /// still run.
    fn run_step(&mut self, actions: &[Action], exit: &mut bool) -> Vec<Input> {
        let mut follow = Vec::new();
        let binding = actions.iter().find_map(|a| match a {
            Action::CommitBind(id) => Some(id.clone()),
            _ => None,
        });
        let mut skipping = false;
        for action in actions {
            if skipping {
                if matches!(action, Action::CommitBind(_)) {
                    skipping = false;
                }
                continue;
            }
            self.log.line(&describe(action));
            match action {
                Action::Exit => *exit = true,
                Action::CommitBind(id) => follow.push(Input::BindCommitted(id.clone())),
                Action::Recheck => follow.push(Input::Observed(self.platform.observe())),
                Action::LookHost => {
                    let look = self.platform.look_host();
                    self.log.line(&format!(
                        "old-build host: {} attached, input idle {}, {} s since the build changed",
                        look.attached.map_or("unknown".to_owned(), |n| n.to_string()),
                        look.input_idle_ms
                            .map_or("unknown".to_owned(), |ms| format!("{} s", ms / 1000)),
                        look.since_changed_ms / 1000
                    ));
                    follow.push(Input::HostLooked(look));
                }
                Action::StartRoles(id) => {
                    let errors = self.roles.start(id.clone());
                    self.log_all(errors);
                }
                Action::StopRoles => {
                    let errors = self.roles.stop_all();
                    self.log_all(errors);
                }
                Action::Notify(event) => {
                    let errors = self.roles.notify(event);
                    self.log_all(errors);
                }
                Action::ParkRoles => {
                    let ok = match self.roles.park() {
                        Ok(()) => true,
                        Err(errors) => {
                            self.log_all(errors);
                            self.log.line("park refused by a role");
                            false
                        }
                    };
                    follow.push(Input::RolesParked { ok });
                }
                Action::ShutdownRoles => {
                    let errors = self.roles.shutdown();
                    self.log_all(errors);
                }
                _ => match self.platform.run(action) {
                    Ok(Some(input)) => follow.push(input),
                    Ok(None) => {}
                    Err(err) => {
                        self.log.line(&format!("{} failed: {err}", action.name()));
                        let guarded = matches!(
                            action,
                            Action::Reseed(_) | Action::DropRemoteIdentity | Action::WriteBound(_)
                        );
                        if guarded && let Some(id) = binding.clone() {
                            self.log.line(&format!("bind-failed id={id}"));
                            follow.push(Input::BindFailed(id));
                            skipping = true;
                            continue;
                        }
                        if *action == Action::SpawnDaemon {
                            follow.extend(self.daemon_exit(0));
                        }
                    }
                },
            }
        }
        follow
    }

    /// A session host exit, counted on the supervisor contract before the machine sees it: an
    /// exit while it was meant to run (a crash, a kill, a failed spawn) is a fault against the
    /// day's budget; one the agent asked for (a bind, a park, a respawn for a new route or
    /// build) is counted, never as a fault.
    fn daemon_exit(&mut self, lived_ms: u64) -> Vec<Input> {
        use cmux_supervise_core::StopCause;
        let cause = match self.machine.daemon() {
            DaemonState::Running if !self.machine.is_parked() => StopCause::Died(format!(
                "the session host exited after {lived_ms} ms while it was meant to run"
            )),
            DaemonState::Stopping(crate::machine::StopReason::Respawn) => {
                StopCause::Update("respawned for a new carrier route or build".into())
            }
            DaemonState::Stopping(reason) => StopCause::Intentional(format!("{reason:?}")),
            _ => return vec![Input::DaemonExited { lived_ms }],
        };
        let fault = cause.counts();
        let budget = self.platform.record_stop(cause);
        let exceeded = budget.as_ref().is_some_and(|b| b.exceeded());
        if fault && exceeded {
            self.log.line(&format!("restart-budget-exceeded: {budget:?}"));
        }
        vec![Input::RestartBudget { exceeded }, Input::DaemonExited { lived_ms }]
    }

    fn log_all(&mut self, lines: Vec<String>) {
        for line in lines {
            self.log.line(&line);
        }
    }

    fn publish(&mut self) {
        let status = Status {
            agent_pid: std::process::id(),
            agent_running: true,
            instance_id: self.machine.current_id().map(str::to_owned),
            parked: self.machine.is_parked(),
            daemon: daemon_name(self.machine.daemon()).to_owned(),
            daemon_pid: self.platform.daemon_pid(),
            fast_exits: self.machine.fast_exits(),
            roles: self.roles.statuses(),
            last_wake: self.last_wake.to_owned(),
            wakes: self.wakes,
            restart_budget: self.platform.restart_budget(),
            machine: Some(crate::status::MachineFacts::live(
                self.first_start.0,
                self.first_start.1,
            )),
            // The reader fills it (`cmux host status`): the marker is the package drain's.
            update_pending: None,
        };
        if let Err(err) = self.platform.write_status(&status) {
            self.log.line(&format!("status write failed: {err}"));
        }
    }
}

fn wake_name(wake: Wake) -> &'static str {
    match wake {
        Wake::Identity => "identity",
        Wake::ClockSet => "clock",
        Wake::ClockAdjusted => "clock-adjusted",
        Wake::Paused => "paused",
        Wake::Address => "net",
        Wake::DriverFile => "driver-file",
        Wake::BakeFile => "bake-file",
        Wake::ConfigFile => "config-file",
        Wake::CarrierFile => "carrier-file",
        Wake::Retry => "retry",
        Wake::AnnounceTimer => "announce-timer",
        Wake::Terminate => "terminate",
        Wake::ProcessExit => "exit",
        Wake::Rearm => "rearm",
        Wake::Backoff => "backoff",
        Wake::StopDeadline => "stop-deadline",
        Wake::HostLook => "host-look",
    }
}

pub fn daemon_name(state: &DaemonState) -> &'static str {
    match state {
        DaemonState::Down => "down",
        DaemonState::Running => "running",
        DaemonState::Stopping(_) => "stopping",
        DaemonState::Backoff => "backoff",
    }
}

#[cfg(test)]
#[path = "agent_tests.rs"]
mod identity_tests;
