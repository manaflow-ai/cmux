//! `cmux carrier supervise --machine <vm_id> --socket <path>`: one Cloud
//! session's `cmux carrier serve` lifecycle, for the app. The app starts one
//! per session and talks to it in JSON lines; this process runs the serve
//! child through [`ServeMachine`]: launch, token refresh, stop, park and the
//! account fence, so a late result never acts on a child or a session that
//! has moved on.
//!
//! Contract:
//! - stdin, one JSON object per line, from the app:
//!   `{"connect":W,"keep_refusal":bool}` asks for the serving socket (waiter
//!   `W`, unique per process); `{"park":true}` ends the child while the
//!   machine is paused (the next connect starts another); `{"stop":true}`
//!   and `{"account_ended":true}` end the serve for good (later connects
//!   resume `closed`); `{"token":R,"env":{…}}` answers `read_token` `R` with
//!   the child's environment (the access token under
//!   `CMUX_CLOUD_ACCESS_TOKEN`), `{"token":R,"error":E}` with why it has
//!   none, `{"token":R,"fenced":true}` with the account having ended;
//!   `{"ahead":D,"keep_ms":K}` dials the machine ahead of its session (ask
//!   `D`, unique per process; see below). Any other line is skipped. The end
//!   of stdin is a stop.
//! - stderr, one JSON object per line, to the app: `{"read_token":R}`;
//!   `{"resume":[W…],"socket":PATH}` or `{"resume":[W…],"error":E}`;
//!   `{"publish":"owner"|"team"|"unknown"}` for each connection's grant
//!   answer; and `{"state":{"refusal":E|null,"answer":…|null}}` whenever
//!   either changes, before the lines of the same step. `E` is
//!   `{"kind":…}` with the app's link error fields ([`supervise_wire`]).
//!   `{"log":TEXT}` names each link step (a connect, park or stop, a child's
//!   start and exit, the socket ready or a connect's failure, a refusal, an
//!   unanswered token read) in one bounded line with no credential
//!   ([`supervise_wire::log_line`]); the app writes it to its unified log,
//!   category `cloud.carrier`, at a level release builds keep.
//! - Dial ahead: while a child serves, `ahead` makes this process open one
//!   connection on the serving socket, which the serve answers by dialing
//!   the machine (its first accepted connection), so the session's own first
//!   connection only opens a stream on the session held. The connection
//!   carries nothing (what the serve sends on it is read and dropped) and is
//!   held, so the serve keeps that session, until the first of: the next
//!   `connect` line, a park, a stop or the account's end, its child's exit,
//!   the serve closing its end (a refused dial), or `K` ms (at most an hour).
//!   At most one is held. Its dial's outcome comes as every connection's
//!   does (a `publish` line, or a refusal in `state`). An ask that holds no
//!   connection (no child serves yet, one is held already, or the socket took
//!   none), or whose child exits under its connection, is answered
//!   `{"ahead":D,"held":false}`.
//! - The serve child is this executable's `carrier serve --machine --socket`,
//!   spawned with this process's environment plus the app's `env`. Its stdin
//!   gets the token lines; its stderr lines become the machine's events; its
//!   ready line's socket passes [`serve_policy`] first.
//! - Two supervisors of one socket (a session replaced while its child
//!   still exits) take turns: a launch holds `<socket>.supervise` (a file
//!   lock) from its claim to its child's exit, and waits for it at most
//!   [`LEASE_WAIT`], after which it launches anyway and serve's own refusal
//!   says why.
//! - A child whose stdin closed gets SIGTERM after [`STOP_GRACE`], SIGKILL
//!   [`KILL_AFTER`] later. It exits 0 once the serve stopped and every child
//!   it started exited.
//! - In-process ([`Config::in_process`], what `carrier supervise-hub` runs):
//!   the "child" is the serve as a task of this process
//!   ([`super::serve::in_hub`]), with the same argv and environment. Its
//!   stdin is a channel of lines (closing it is stdin's end), its stderr lines
//!   are read as a child's, SIGTERM is its stop signal and SIGKILL aborts the
//!   task (code 137). Every line above is the same either way.

use crate::block_on::BlockOnErased as _;
use std::collections::{HashMap, VecDeque};
use std::fs::OpenOptions;
use std::os::fd::OwnedFd;
use std::os::unix::fs::OpenOptionsExt as _;
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_file_lock::{FileLock, Kind};
use cmux_scope::Scope;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _};
use tokio::net::UnixStream;
use tokio::net::unix::pipe;
use tokio::sync::{mpsc, oneshot, watch};

use super::serve::{Reply, ServeIo};
use super::serve_machine::{
    Caller, ChildId, Effect, Env, Epoch, Event, LinkError, ReadId, ServeMachine, State, TokenRead,
};
use super::supervise_wire::{self as wire, AppLine};
use super::{contract, serve_policy};

/// `carrier serve` binds at once and dials only per connection, so its
/// ready line comes fast.
pub(super) const READY_DEADLINE: Duration = Duration::from_secs(15);
/// How long a child has, after its stdin closed, before SIGTERM.
pub(super) const STOP_GRACE: Duration = Duration::from_secs(5);
/// How long a child has after SIGTERM before SIGKILL.
pub(super) const KILL_AFTER: Duration = Duration::from_secs(5);
/// The longest a launch waits for another supervisor's child to give up
/// the socket: its stop grace and SIGTERM.
pub(super) const LEASE_WAIT: Duration = Duration::from_secs(10);
/// How long the app has to answer a `read_token` line. The launch waits
/// for that answer with the socket's lease held and every connect joins it,
/// so an answer that never comes (lost, or an app read that never returns)
/// would wedge the session's link for good (2026-11-15: every Cloud chat
/// start waited 180 s on such a read). Past it the read fails, the connects
/// resume with that error and the next connect reads again. The app answers
/// within its own 75 s.
pub(super) const TOKEN_READ_DEADLINE: Duration = Duration::from_secs(90);
/// How long a token line may take to go out.
const WRITE_LIMIT: Duration = Duration::from_secs(5);
/// How long stderr is still read after the child exited (a process it
/// started may hold the pipe).
const STDERR_DRAIN: Duration = Duration::from_secs(1);
/// The stderr lines kept for a child that never wrote a line we read.
const TAIL_LINES: usize = 20;
const USAGE: &str = "usage: cmux carrier supervise --machine vm_… --socket /absolute/path";

/// What one supervisor runs: the serve child's argv, its socket, and the
/// waits (tests shorten them and pass a stand-in child).
pub(super) struct Config {
    pub socket: String,
    pub program: PathBuf,
    pub args: Vec<String>,
    /// The file whose lock is the socket's lease.
    pub lease: PathBuf,
    pub ready_deadline: Duration,
    pub stop_grace: Duration,
    pub kill_after: Duration,
    pub lease_wait: Duration,
    /// How long a `read_token` line waits for the app's answer.
    pub token_read_deadline: Duration,
    pub refresh_delay: fn(&str) -> Duration,
    pub check: fn(&str) -> Result<(), LinkError>,
    /// Runs the serve as a task of this process instead of spawning
    /// `program`: [`super::serve::in_hub`] (tests pass a stand-in). `None`
    /// spawns the child.
    pub in_process: Option<InProcess>,
}

/// A serve run in-process: its exit code, as the child's.
pub(super) type InProcess = Arc<dyn Fn(ServeIo) -> ServeTask + Send + Sync>;

/// An in-process serve's run.
pub(super) type ServeTask = std::pin::Pin<Box<dyn Future<Output = i32> + Send>>;

/// The production in-process serve: [`super::serve::in_hub`].
pub(super) fn serve_in_process() -> InProcess {
    Arc::new(|io| -> ServeTask { Box::pin(super::serve::in_hub(io)) })
}

impl Config {
    /// `exe carrier serve --machine machine --socket socket`, with the
    /// production waits and checks.
    pub(super) fn serve(exe: PathBuf, machine: &str, socket: &str) -> Self {
        Self {
            socket: socket.to_owned(),
            program: exe,
            args: ["carrier", "serve", "--machine", machine, "--socket", socket]
                .map(str::to_owned)
                .to_vec(),
            lease: PathBuf::from(format!("{socket}.supervise")),
            ready_deadline: READY_DEADLINE,
            stop_grace: STOP_GRACE,
            kill_after: KILL_AFTER,
            lease_wait: LEASE_WAIT,
            token_read_deadline: TOKEN_READ_DEADLINE,
            refresh_delay: wire::refresh_delay,
            check: serve_policy::check,
            in_process: None,
        }
    }

    /// [`Config::serve`], run in-process ([`Config::in_process`]).
    pub(super) fn serve_here(exe: PathBuf, machine: &str, socket: &str) -> Self {
        Self { in_process: Some(serve_in_process()), ..Self::serve(exe, machine, socket) }
    }
}

/// Where the supervisor's lines go.
pub(super) type Out = Arc<dyn Fn(String) + Send + Sync>;

/// `supervise --machine vm_… --socket PATH`, each once.
pub(super) fn parse(args: &[String]) -> Option<(String, String)> {
    let (verb, rest) = args.split_first()?;
    if verb != "supervise" {
        return None;
    }
    let (mut machine, mut socket) = (None, None);
    let mut words = rest.iter();
    while let Some(flag) = words.next() {
        let value = words.next()?.clone();
        let slot = match flag.as_str() {
            "--machine" => &mut machine,
            "--socket" => &mut socket,
            _ => return None,
        };
        if slot.replace(value).is_some() {
            return None;
        }
    }
    let machine = machine.filter(|id| contract::valid_machine(id))?;
    let socket = socket.filter(|path| {
        let path = Path::new(path);
        path.is_absolute() && cmux_unix_socket::fits(path)
    })?;
    Some((machine, socket))
}

/// `cmux carrier supervise …`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    let Some((machine, socket)) = parse(args) else {
        return super::usage(USAGE);
    };
    let Ok(exe) = std::env::current_exe() else {
        return super::usage("cmux carrier supervise: this executable's path is unknown");
    };
    let runtime = match super::runtime() {
        Ok(runtime) => runtime,
        Err(code) => return code,
    };
    let config = Config::serve(exe, &machine, &socket);
    let code = runtime.block_on_erased(async move {
        let (lines, app) = mpsc::unbounded_channel();
        let stdin = Scope::new("carrier supervise stdin");
        stdin.spawn_until_cancelled("app lines", async move {
            let mut input = tokio::io::BufReader::new(tokio::io::stdin()).lines();
            while let Ok(Some(line)) = input.next_line().await {
                if lines.send(line).is_err() {
                    return;
                }
            }
        });
        let out: Out = Arc::new(|line: String| super::reply(&format!("{line}\n")));
        let code = supervise(config, app, out).await;
        let _ = stdin.close(Duration::from_millis(100)).await;
        code
    });
    runtime.shutdown_timeout(super::STDIO_SHUTDOWN_TIMEOUT);
    code
}

/// Runs the serve for the app's lines on `app` (its end is a stop) until
/// the serve stopped and every child exited; 0.
pub(super) async fn supervise(
    config: Config,
    mut app: mpsc::UnboundedReceiver<String>,
    out: Out,
) -> i32 {
    let scope = Scope::new("carrier supervise");
    let (tx, mut rx) = mpsc::unbounded_channel();
    let lines = tx.clone();
    scope.spawn_until_cancelled("app lines", async move {
        while let Some(line) = app.recv().await {
            if lines.send(Msg::App(line)).is_err() {
                return;
            }
        }
        let _ = lines.send(Msg::AppEnded);
    });
    let mut supervisor = Supervisor::new(config, out, tx, scope);
    while let Some(msg) = rx.recv().await {
        supervisor.on(msg);
        if supervisor.done() {
            break;
        }
    }
    let Supervisor { scope, .. } = supervisor;
    let _ = scope.close(Duration::from_secs(2)).await;
    0
}

/// What the supervisor's loop reads.
enum Msg {
    App(String),
    AppEnded,
    Event(Event),
    /// A claim's lease: None when the wait ran out (the launch goes ahead).
    Claimed {
        epoch: Epoch,
        lease: Option<FileLock>,
    },
    ReadyTimer {
        generation: u64,
        epoch: Epoch,
    },
    RefreshTimer {
        generation: u64,
        epoch: Epoch,
    },
    /// A `read_token` line's deadline: the read fails when it is still unanswered.
    TokenReadDeadline(ReadId),
    Signal(ChildId, i32),
    /// The connection of `ahead` ask `dial` is gone (its keep ended or the
    /// serve closed its end), or was never made (`connected` false).
    AheadEnded {
        generation: u64,
        dial: u64,
        connected: bool,
    },
}

/// A child's pid, signalled only while it is unreaped: its waiter marks it
/// reaped under the same lock before the reap.
struct Reap {
    pid: libc::pid_t,
    reaped: Mutex<bool>,
}

/// What a child's signals reach: its process, or an in-process serve's
/// stop signal (SIGTERM) and task (SIGKILL aborts it).
enum Signals {
    Process(Arc<Reap>),
    Task { stop: watch::Sender<bool>, task: tokio::task::AbortHandle },
}

impl Signals {
    fn signal(&self, signal: i32) {
        match self {
            Self::Process(reap) => reap.signal(signal),
            Self::Task { task, .. } if signal == libc::SIGKILL => task.abort(),
            Self::Task { stop, .. } => {
                let _ = stop.send(true);
            }
        }
    }
}

/// A child's stdin: its pipe, or an in-process serve's line channel.
#[derive(Clone)]
enum Stdin {
    Pipe(Arc<pipe::Sender>),
    Lines(mpsc::UnboundedSender<String>),
}

/// A child's stderr: its pipe's lines, or an in-process serve's.
enum Stderr {
    Pipe(tokio::io::Lines<tokio::io::BufReader<pipe::Receiver>>),
    Lines(mpsc::UnboundedReceiver<String>),
}

impl Stderr {
    async fn next_line(&mut self) -> std::io::Result<Option<String>> {
        match self {
            Self::Pipe(lines) => lines.next_line().await,
            Self::Lines(lines) => Ok(lines.recv().await),
        }
    }
}

impl Reap {
    fn signal(&self, signal: i32) {
        let reaped = self.reaped.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !*reaped && self.pid > 0 {
            // SAFETY: the child is unreaped (its waiter sets `reaped` under
            // this lock before it reaps), so `pid` is still this child's.
            unsafe { libc::kill(self.pid, signal) };
        }
    }
}

struct ChildSlot {
    stdin: Mutex<Option<Stdin>>,
    reap: Signals,
    /// Its stop deadline and signal timers; dropped (cancelled) at its exit.
    timers: Vec<oneshot::Sender<()>>,
}

struct Supervisor {
    config: Arc<Config>,
    machine: ServeMachine,
    out: Out,
    tx: mpsc::UnboundedSender<Msg>,
    scope: Scope,
    children: HashMap<ChildId, ChildSlot>,
    /// Each unanswered `read_token` line: its launch's epoch, and its deadline (dropping it cancels the deadline).
    reads: HashMap<ReadId, (Epoch, oneshot::Sender<()>)>,
    /// The socket lease and the child that took it over (None: the launch
    /// that claimed it has not spawned yet).
    lease: Option<(FileLock, Option<ChildId>)>,
    ready: (u64, Option<oneshot::Sender<()>>),
    refresh: (u64, Option<oneshot::Sender<()>>),
    /// The refusal and answer the app last got.
    shown: (Option<LinkError>, Option<Caller>),
    queue: VecDeque<Event>,
    /// The connection that dialed the machine ahead of its session, held by
    /// its task for the ask it names: dropping the sender closes it. The
    /// generation tells a current task's end from an older one's.
    ahead: (u64, Option<(u64, oneshot::Sender<()>)>),
}

impl Supervisor {
    fn new(config: Config, out: Out, tx: mpsc::UnboundedSender<Msg>, scope: Scope) -> Self {
        let machine = ServeMachine::new(&config.socket);
        let shown = (machine.refusal(), machine.answer());
        Self {
            config: Arc::new(config),
            machine,
            out,
            tx,
            scope,
            children: HashMap::new(),
            reads: HashMap::new(),
            lease: None,
            ready: (0, None),
            refresh: (0, None),
            shown,
            queue: VecDeque::new(),
            ahead: (0, None),
        }
    }

    /// The serve stopped and no child it started still runs.
    fn done(&self) -> bool {
        matches!(self.machine.state(), State::Stopped(_)) && self.children.is_empty()
    }

    fn on(&mut self, msg: Msg) {
        match msg {
            Msg::App(text) => match wire::app_line(&text) {
                Some(AppLine::Connect { waiter, keep_refusal }) => {
                    // A client connects: the connection that dialed ahead
                    // goes. A dial still running for it goes on in the serve
                    // (which reads no connection before its stream is open),
                    // and the client's connection joins it.
                    self.drop_ahead();
                    self.note(&format!("connect {waiter}"));
                    self.dispatch(Event::Connect { waiter, keep_refusal });
                }
                Some(AppLine::Park) => {
                    self.drop_ahead();
                    self.note("park");
                    self.dispatch(Event::Park);
                }
                Some(AppLine::Stop) => {
                    self.drop_ahead();
                    self.note("stop");
                    self.dispatch(Event::Stop);
                }
                Some(AppLine::AccountEnded) => {
                    self.drop_ahead();
                    self.note("account ended: stop");
                    self.dispatch(Event::AccountEnded);
                }
                Some(AppLine::Token { read, result }) => {
                    if let Some((epoch, _deadline)) = self.reads.remove(&read) {
                        self.dispatch(Event::TokenRead { epoch, read, result });
                    }
                }
                Some(AppLine::Ahead { dial, keep }) => self.dial_ahead(dial, keep),
                None => {}
            },
            Msg::AppEnded => {
                self.drop_ahead();
                self.note("the app's input ended: stop");
                self.dispatch(Event::Stop);
            }
            Msg::Event(event) => self.dispatch(event),
            Msg::Claimed { epoch, lease } => {
                // A claim the machine left behind gives its lease back here.
                if self.machine.is_claiming(epoch) {
                    if lease.is_none() {
                        let waited = self.config.lease_wait.as_secs();
                        self.note(&format!(
                            "another supervisor kept the socket past {waited} s: launching anyway"
                        ));
                    }
                    self.lease = lease.map(|lease| (lease, None));
                    self.dispatch(Event::SocketClaimed(epoch));
                }
            }
            Msg::ReadyTimer { generation, epoch } => {
                if generation == self.ready.0 {
                    self.dispatch(Event::ReadyDeadline(epoch));
                }
            }
            Msg::TokenReadDeadline(read) => {
                if let Some((epoch, _deadline)) = self.reads.remove(&read) {
                    let waited = self.config.token_read_deadline.as_secs();
                    self.note(&format!("token read {read} unanswered after {waited} s"));
                    let reason = "the app did not answer its access token read".to_owned();
                    let result = TokenRead::Failed(LinkError::HelperNotRunning { reason });
                    self.dispatch(Event::TokenRead { epoch, read, result });
                }
            }
            Msg::RefreshTimer { generation, epoch } => {
                if generation == self.refresh.0 {
                    self.dispatch(Event::RefreshDue(epoch));
                }
            }
            Msg::Signal(child, signal) => {
                if let Some(slot) = self.children.get(&child) {
                    slot.reap.signal(signal);
                }
            }
            Msg::AheadEnded { generation, dial, connected } => {
                // An older ask's task, or one already dropped, says nothing.
                if generation == self.ahead.0 && self.ahead.1.take().is_some() {
                    if connected {
                        self.note(&format!("ahead {dial}: its connection ended"));
                    } else {
                        self.note(&format!("ahead {dial}: the serving socket took no connection"));
                        (self.out)(wire::ahead_not_held_line(dial));
                    }
                }
            }
        }
    }

    /// One connection on the serving socket, held for at most `keep`: the
    /// serve dials the machine for it (the contract's "Dial ahead").
    fn dial_ahead(&mut self, dial: u64, keep: Duration) {
        if !matches!(self.machine.state(), State::Ready(..)) || self.ahead.1.is_some() {
            self.note(&format!("ahead {dial}: not held (no serve is ready, or one is held)"));
            (self.out)(wire::ahead_not_held_line(dial));
            return;
        }
        let generation = self.ahead.0.wrapping_add(1);
        let (cancel, cancelled) = oneshot::channel::<()>();
        let (socket, tx) = (self.config.socket.clone(), self.tx.clone());
        self.scope.spawn_until_cancelled("carrier supervise ahead", async move {
            let connected = hold_ahead(&socket, keep, cancelled).await;
            let _ = tx.send(Msg::AheadEnded { generation, dial, connected });
        });
        self.ahead = (generation, Some((dial, cancel)));
        self.note(&format!("ahead {dial}: dialing"));
    }

    /// Closes the connection held ahead, if one is; its ask.
    fn drop_ahead(&mut self) -> Option<u64> {
        let (dial, _cancel) = self.ahead.1.take()?;
        self.ahead.0 = self.ahead.0.wrapping_add(1);
        self.note(&format!("ahead {dial}: its connection is dropped"));
        Some(dial)
    }

    /// Reduces `event`, and every event its effects queue, in order.
    fn dispatch(&mut self, event: Event) {
        self.queue.push_back(event);
        while let Some(event) = self.queue.pop_front() {
            let exited = match &event {
                Event::ChildExit { child, code } => {
                    self.note(&format!("serve child {child} exited with code {code}"));
                    Some(*child)
                }
                _ => None,
            };
            let effects = self.machine.reduce(event);
            self.show_state();
            for effect in effects {
                self.run(effect);
            }
            // A claim no child took over (the launch failed or stopped
            // before its spawn) goes back.
            if matches!(self.lease, Some((_, None))) && !self.machine.launching() {
                self.lease = None;
            }
            if let Some(child) = exited {
                // Its socket is gone with it: an ask still waiting for the
                // serve's answer is told now, not left to its limit.
                if let Some(dial) = self.drop_ahead() {
                    (self.out)(wire::ahead_not_held_line(dial));
                }
                self.children.remove(&child);
                if matches!(self.lease, Some((_, Some(owner))) if owner == child) {
                    self.lease = None;
                }
            }
        }
    }

    fn show_state(&mut self) {
        let now = (self.machine.refusal(), self.machine.answer());
        if now != self.shown {
            if now.0 != self.shown.0 {
                match &now.0 {
                    Some(refusal) => self.note(&format!("refused: {}", wire::error_json(refusal))),
                    None => self.note("refusal cleared"),
                }
            }
            if let Some(answer) = now.1
                && now.1 != self.shown.1
            {
                self.note(&format!("answer {}", answer.word()));
            }
            (self.out)(wire::state_line(now.0.as_ref(), now.1));
            self.shown = now;
        }
    }

    /// One link step's `log` line ([`wire::log_line`]).
    fn note(&self, text: &str) {
        (self.out)(wire::log_line(text));
    }

    fn run(&mut self, effect: Effect) {
        match effect {
            Effect::ClaimSocket(epoch) => self.claim(epoch),
            Effect::ReadToken(epoch, read) => {
                let deadline =
                    self.timer(self.config.token_read_deadline, Msg::TokenReadDeadline(read));
                self.reads.insert(read, (epoch, deadline));
                (self.out)(wire::read_token_line(read));
            }
            Effect::Spawn { child, env } => self.spawn(child, &env),
            // The app's fence comes as `account_ended`; nothing holds here.
            Effect::Hold(child) => self.queue.push_back(Event::HeldResult { child, held: true }),
            Effect::Release(_) => {}
            Effect::ArmReadyDeadline(epoch) => {
                let generation = self.ready.0.wrapping_add(1);
                let cancel =
                    self.timer(self.config.ready_deadline, Msg::ReadyTimer { generation, epoch });
                self.ready = (generation, Some(cancel));
            }
            Effect::CancelReadyDeadline => self.ready = (self.ready.0.wrapping_add(1), None),
            Effect::ArmRefresh(epoch, token) => {
                let generation = self.refresh.0.wrapping_add(1);
                let delay = (self.config.refresh_delay)(token.as_deref().unwrap_or_default());
                let cancel = self.timer(delay, Msg::RefreshTimer { generation, epoch });
                self.refresh = (generation, Some(cancel));
            }
            Effect::CancelRefresh => self.refresh = (self.refresh.0.wrapping_add(1), None),
            Effect::WriteToken { child, token } => self.write_token(child, token),
            Effect::CloseStdin(child) => {
                if let Some(slot) = self.children.get(&child) {
                    let mut stdin =
                        slot.stdin.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    *stdin = None;
                }
            }
            Effect::ArmStopDeadline(child) => {
                let after = self.config.stop_grace;
                self.child_timer(child, after, Msg::Event(Event::StopDeadline(child)));
            }
            Effect::Terminate(child) => self.terminate(child, Duration::ZERO),
            Effect::TerminateAfterGrace(child) => self.terminate(child, self.config.stop_grace),
            Effect::Resume(waiters, result) => {
                let connects =
                    waiters.iter().map(ToString::to_string).collect::<Vec<_>>().join(",");
                match &result {
                    _ if waiters.is_empty() => {}
                    Ok(_) => self.note(&format!("socket ready for connect {connects}")),
                    Err(error) => self
                        .note(&format!("connect {connects} failed: {}", wire::error_json(error))),
                }
                (self.out)(wire::resume_line(&waiters, &result));
            }
            Effect::Publish(caller) => (self.out)(wire::publish_line(caller)),
        }
    }

    /// Sends `msg` after `after` unless the returned sender drops first.
    fn timer(&self, after: Duration, msg: Msg) -> oneshot::Sender<()> {
        let (cancel, cancelled) = oneshot::channel::<()>();
        let tx = self.tx.clone();
        self.scope.spawn_until_cancelled("carrier supervise timer", async move {
            tokio::select! {
                () = tokio::time::sleep(after) => {
                    let _ = tx.send(msg);
                }
                _ = cancelled => {}
            }
        });
        cancel
    }

    fn child_timer(&mut self, child: ChildId, after: Duration, msg: Msg) {
        let cancel = self.timer(after, msg);
        if let Some(slot) = self.children.get_mut(&child) {
            slot.timers.push(cancel);
        }
    }

    /// SIGTERM after `after`, then SIGKILL [`Config::kill_after`] later.
    fn terminate(&mut self, child: ChildId, after: Duration) {
        let kill = after.saturating_add(self.config.kill_after);
        self.child_timer(child, after, Msg::Signal(child, libc::SIGTERM));
        self.child_timer(child, kill, Msg::Signal(child, libc::SIGKILL));
    }

    /// The socket lease: at once when no other supervisor holds it, else
    /// once it is given up, or at [`Config::lease_wait`] without it.
    fn claim(&self, epoch: Epoch) {
        let (path, wait, tx) = (self.config.lease.clone(), self.config.lease_wait, self.tx.clone());
        self.scope.spawn_until_cancelled("carrier supervise lease", async move {
            let lease =
                tokio::task::spawn_blocking(move || take_lease(&path, wait)).await.ok().flatten();
            let _ = tx.send(Msg::Claimed { epoch, lease });
        });
    }

    fn write_token(&mut self, child: ChildId, token: String) {
        let sender = self.children.get(&child).and_then(|slot| {
            slot.stdin.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
        });
        let tx = self.tx.clone();
        self.scope.spawn_until_cancelled("carrier serve token line", async move {
            let line = wire::token_line(&token);
            let ok = match sender {
                Some(Stdin::Pipe(sender)) => write_all(&sender, line.as_bytes()).await,
                Some(Stdin::Lines(sender)) => {
                    sender.send(line.trim_end_matches('\n').to_owned()).is_ok()
                }
                None => false,
            };
            let _ = tx.send(Msg::Event(Event::TokenWritten { child, token, ok }));
        });
    }

    fn spawn(&mut self, child: ChildId, env: &Env) {
        if let Some(serve) = self.config.in_process.clone() {
            self.spawn_here(child, env, &serve);
            return;
        }
        let mut command = cmux_process::Command::new(&self.config.program);
        command
            .args(&self.config.args)
            .envs(env.iter())
            .stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::piped());
        let mut process = match command.spawn() {
            Ok(process) => process,
            Err(error) => {
                self.note(&format!("serve child {child} did not start: {error}"));
                let failure =
                    LinkError::disconnected(&format!("cmux carrier serve did not start: {error}"));
                self.queue.push_back(Event::Spawned { child, failure: Some(failure) });
                return;
            }
        };
        let stdin = process
            .stdin
            .take()
            .and_then(|stdin| pipe::Sender::from_owned_fd(OwnedFd::from(stdin)).ok())
            .map(|sender| Stdin::Pipe(Arc::new(sender)));
        let stderr = process
            .stderr
            .take()
            .and_then(|stderr| pipe::Receiver::from_owned_fd(OwnedFd::from(stderr)).ok())
            .map(|stderr| Stderr::Pipe(tokio::io::BufReader::new(stderr).lines()));
        let reap = Arc::new(Reap {
            pid: libc::pid_t::try_from(process.id()).unwrap_or(0),
            reaped: Mutex::new(false),
        });
        let (exited, exit) = oneshot::channel();
        let waiter = reap.clone();
        self.scope.spawn_named("carrier serve exit", async move {
            let code = tokio::task::spawn_blocking(move || wait_child(process, &waiter))
                .await
                .unwrap_or(-1);
            let _ = exited.send(code);
        });
        let (tx, check) = (self.tx.clone(), self.config.check);
        self.scope.spawn_named("carrier serve stderr", read_stderr(child, stderr, exit, check, tx));
        self.started(child, stdin, Signals::Process(reap));
    }

    /// [`Self::spawn`] in-process: the serve as a task of this process, with
    /// a child's argv and environment (this process's under `env`), its
    /// stdin a channel, its stderr lines read as a child's.
    fn spawn_here(&mut self, child: ChildId, env: &Env, serve: &InProcess) {
        let (stdin, lines) = mpsc::unbounded_channel();
        let (stderr, err_lines) = mpsc::unbounded_channel::<String>();
        let (stop, stopped) = watch::channel(false);
        let out: Reply = Arc::new(move |text: &str| {
            for line in text.lines() {
                let _ = stderr.send(line.to_owned());
            }
        });
        let io = ServeIo { args: self.config.args.clone(), env: env.clone(), lines, stopped, out };
        let task = self.scope.spawn_named("carrier serve in-process", serve(io));
        let abort = task.abort_handle();
        let (exited, exit) = oneshot::channel();
        self.scope.spawn_named("carrier serve exit", async move {
            let code = match task.await {
                Ok(code) => code,
                Err(error) if error.is_cancelled() => 128 + libc::SIGKILL,
                Err(_) => -1,
            };
            let _ = exited.send(code);
        });
        let (tx, check) = (self.tx.clone(), self.config.check);
        let reader = read_stderr(child, Some(Stderr::Lines(err_lines)), exit, check, tx);
        self.scope.spawn_named("carrier serve stderr", reader);
        self.started(child, Some(Stdin::Lines(stdin)), Signals::Task { stop, task: abort });
    }

    /// A child that started: its slot, the lease it took over, its line.
    fn started(&mut self, child: ChildId, stdin: Option<Stdin>, reap: Signals) {
        self.children
            .insert(child, ChildSlot { stdin: Mutex::new(stdin), reap, timers: Vec::new() });
        if let Some((_, owner)) = &mut self.lease
            && owner.is_none()
        {
            *owner = Some(child);
        }
        self.note(&format!("serve child {child} started"));
        self.queue.push_back(Event::Spawned { child, failure: None });
    }
}

/// One connection on the serving socket at `socket`, held until `keep`
/// passed (counted from the ask), the serve closed its end, or `cancelled`
/// (its sender dropped), which also ends a connect still under way. What
/// the serve sends on it is read and dropped. False when no connection was
/// made: the socket took none, or `keep` passed first.
async fn hold_ahead(socket: &str, keep: Duration, mut cancelled: oneshot::Receiver<()>) -> bool {
    let kept = tokio::time::sleep(keep);
    tokio::pin!(kept);
    let mut stream = tokio::select! {
        stream = UnixStream::connect(socket) => match stream {
            Ok(stream) => stream,
            Err(_) => return false,
        },
        () = &mut kept => return false,
        _ = &mut cancelled => return true,
    };
    let ended = async {
        let mut dropped = [0_u8; 1024];
        while matches!(stream.read(&mut dropped).await, Ok(read) if read > 0) {}
    };
    tokio::select! {
        () = ended => {}
        () = &mut kept => {}
        _ = &mut cancelled => {}
    }
    true
}

/// Takes the lease at `path` within `wait`; None when another holder kept
/// it (or it cannot be opened).
fn take_lease(path: &Path, wait: Duration) -> Option<FileLock> {
    let file =
        OpenOptions::new().create(true).truncate(false).write(true).mode(0o600).open(path).ok()?;
    // short-gate: 50 ms is the retry interval between lock attempts; `wait` is the deadline.
    FileLock::take_within(file, Kind::Exclusive, wait, Duration::from_millis(50)).ok()
}

/// Writes all of `bytes` within [`WRITE_LIMIT`].
async fn write_all(sender: &pipe::Sender, bytes: &[u8]) -> bool {
    let write = async {
        let mut sent = 0;
        while sent < bytes.len() {
            if sender.writable().await.is_err() {
                return false;
            }
            match sender.try_write(bytes.get(sent..).unwrap_or_default()) {
                Ok(n) => sent += n,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(_) => return false,
            }
        }
        true
    };
    tokio::time::timeout(WRITE_LIMIT, write).await.unwrap_or(false)
}

/// Waits for the child's exit (an event, not a poll), marks it reaped under
/// `reap`'s lock and reaps it: its exit code, 128 + the signal that ended it,
/// or -1.
fn wait_child(mut process: cmux_process::Child, reap: &Reap) -> i32 {
    loop {
        match process.exited_within(Duration::from_secs(3600)) {
            Ok(true) => break,
            Ok(false) => {}
            Err(_) => {
                reap.signal(libc::SIGKILL);
                break;
            }
        }
    }
    let mut reaped = reap.reaped.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    *reaped = true;
    match process.wait() {
        Ok(status) => status.code().unwrap_or_else(|| 128 + status.signal().unwrap_or(0)),
        Err(_) => -1,
    }
}

/// The child's stderr lines as its events, in order, then the end of
/// stderr with its tail, then its exit.
async fn read_stderr(
    child: ChildId,
    stderr: Option<Stderr>,
    mut exit: oneshot::Receiver<i32>,
    check: fn(&str) -> Result<(), LinkError>,
    tx: mpsc::UnboundedSender<Msg>,
) {
    let mut tail: VecDeque<String> = VecDeque::new();
    let mut code = None;
    if let Some(mut lines) = stderr {
        loop {
            let next = if code.is_some() {
                match tokio::time::timeout(STDERR_DRAIN, lines.next_line()).await {
                    Ok(next) => next,
                    Err(_) => break,
                }
            } else {
                tokio::select! {
                    next = lines.next_line() => next,
                    exited = &mut exit => {
                        code = Some(exited.unwrap_or(-1));
                        continue;
                    }
                }
            };
            let Ok(Some(text)) = next else { break };
            match wire::serve_event(child, &text, check) {
                Some(event) => {
                    let _ = tx.send(Msg::Event(event));
                }
                None => {
                    if tail.len() == TAIL_LINES {
                        tail.pop_front();
                    }
                    tail.push_back(text);
                }
            }
        }
    }
    let stderr = Vec::from(tail).join("\n").trim().to_owned();
    let _ = tx.send(Msg::Event(Event::StderrEnded { child, stderr }));
    let code = match code {
        Some(code) => code,
        None => exit.await.unwrap_or(-1),
    };
    let _ = tx.send(Msg::Event(Event::ChildExit { child, code }));
}

#[cfg(test)]
#[path = "supervise_tests.rs"]
mod tests;
