//! The one client of the Computer Use worker: the agent bridge
//! (`acpmux computer-use-mcp`) and the `cmux computer-use` CLI both call
//! through [`Caller`].
//!
//! It never reads a file to find the worker. It asks the cmux-tui daemon
//! (`computer-use-endpoint`, which starts the host when needed) for the
//! socket and the per-launch secret, connects, and sends the call with its
//! `call_id`. On any connection failure (the worker restarted, the secret
//! changed, the socket is gone) it asks the daemon again and resends the
//! SAME `call_id`, with backoff, for up to [`RETRY_BUDGET`]: the worker runs a
//! call id once, so a retried call never acts twice. Only a worker that stays
//! away for the whole budget reaches the agent, as a tool error that says so.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use cmux_computer_use::ToolOutput;
use cmux_computer_use::wire::{self, CallRequest};
use serde_json::{Value, json};

/// How long a call keeps retrying a worker that is restarting.
pub const RETRY_BUDGET: Duration = Duration::from_secs(30);
const FIRST_BACKOFF: Duration = Duration::from_millis(100);
const MAX_BACKOFF: Duration = Duration::from_secs(2);
/// The code of a call that found no daemon running (the app is not open).
pub const DAEMON_NOT_RUNNING: &str = "daemon_not_running";
/// How long a call waits for a daemon whose socket is missing (no app runs it) before it says
/// so: enough for an app restart to bring the socket back, far less than [`RETRY_BUDGET`].
pub const NOT_RUNNING_GRACE: Duration = Duration::from_secs(3);
/// One daemon request (the endpoint, the machine list).
const DAEMON_WAIT: Duration = Duration::from_secs(10);
/// The worker's hello after the secret.
const HELLO_WAIT: Duration = Duration::from_secs(10);
/// The longest daemon reply line.
const MAX_DAEMON_REPLY: u64 = 1 << 20;

/// The daemon command that names the worker (lane `worker` serves it).
pub const ENDPOINT_CMD: &str = "computer-use-endpoint";

/// What an agent does when Computer Use is off: open the guided setup for the person.
const OFF_NEXT: &str = "Open its setup for the person with `cmux action run palette.computerUse.setup` (it opens without taking their focus; there the person turns Computer Use on and grants the two macOS permissions), tell them it is open, and try again once they finish.";

/// Where the worker serves, from the daemon.
#[derive(Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub socket: String,
    pub secret: String,
    pub pid: Option<u32>,
}

impl std::fmt::Debug for Endpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Never print the secret.
        f.debug_struct("Endpoint").field("socket", &self.socket).field("pid", &self.pid).finish()
    }
}

/// The daemon's `computer-use-endpoint` answer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EndpointState {
    Ready(Endpoint),
    /// The host is starting the worker: ask again shortly.
    Starting(String),
    /// `computerUse.mode` is off on this machine.
    Off(String),
    /// No worker can run here now (no display, no permission, an old host).
    Unavailable(String),
}

impl EndpointState {
    pub fn parse(data: &Value) -> Self {
        let reason = data["reason"].as_str().unwrap_or_default().to_owned();
        match data["state"].as_str() {
            Some("ready") => match (data["socket"].as_str(), data["secret"].as_str()) {
                (Some(socket), Some(secret)) if !socket.is_empty() && !secret.is_empty() => {
                    EndpointState::Ready(Endpoint {
                        socket: socket.to_owned(),
                        secret: secret.to_owned(),
                        pid: data["pid"].as_u64().and_then(|p| u32::try_from(p).ok()),
                    })
                }
                _ => EndpointState::Unavailable("the daemon named no worker socket".into()),
            },
            Some("starting") => EndpointState::Starting(reason),
            Some("off") => EndpointState::Off(reason),
            Some("unavailable") => EndpointState::Unavailable(reason),
            other => EndpointState::Unavailable(format!("unknown endpoint state {other:?}")),
        }
    }
}

/// The daemons a call needs. A trait so tests put fakes behind it.
pub trait Daemon: Send + Sync {
    /// The cmux-tui daemon's `computer-use-endpoint` answer (it starts the
    /// host when needed).
    fn endpoint(&self) -> Result<Value, DaemonError>;
    /// One call on another of the person's machines, through this machine's
    /// acpmux daemon and its authenticated peer link
    /// (`_acpmux/computer_use_call`, `server/computer_use_relay.rs`).
    fn remote_call(&self, params: Value) -> Result<Value, DaemonError>;
    /// The person's other machines (`_acpmux/computer_use_machines`).
    fn machines(&self) -> Result<Value, DaemonError>;
    /// The name of the cmux workspace `id` (the daemon's `list-workspaces`), the agent cursor's
    /// default tag; None when the daemon does not know it.
    fn workspace_name(&self, _id: &str) -> Option<String> {
        None
    }
    /// Why no daemon runs at all (no socket file at any place it may listen: the app is not
    /// running), naming the app and the paths; None when one may be up or restarting. A missing
    /// socket is no restart in progress, so calls stop waiting for it after [`NOT_RUNNING_GRACE`].
    fn not_running(&self) -> Option<String> {
        None
    }
    /// The person's latest prompt in agent session `session` (a chat's id, or a terminal
    /// agent's `terminal:<id>:<pid>`), for the ask check ([`super::person_ask`]).
    fn person_prompt(&self, _session: &str) -> super::person_ask::PersonPrompt {
        super::person_ask::PersonPrompt::Unknown
    }
}

/// Where a workspace named `id` sits in a `list-workspaces` answer: its `name`.
pub fn workspace_name_in(tree: &Value, id: &str) -> Option<String> {
    tree.get("workspaces")?
        .as_array()?
        .iter()
        .find(|w| {
            ["id", "uuid", "workspace_id"].iter().any(|key| {
                w.get(*key).and_then(Value::as_str).is_some_and(|v| v.eq_ignore_ascii_case(id))
            })
        })
        .and_then(|w| w.get("name").or_else(|| w.get("title")))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonError {
    /// The daemon could not be reached or closed early: worth a retry.
    Unreachable(String),
    /// The daemon answered with a refusal (an old daemon without the
    /// command, a refused machine). `code` `unreachable` means the peer link
    /// is down: worth a retry too.
    Refused { code: String, message: String },
}

impl std::fmt::Display for DaemonError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DaemonError::Unreachable(why) => write!(f, "the cmux daemon is not reachable: {why}"),
            DaemonError::Refused { code, message } => write!(f, "{message} ({code})"),
        }
    }
}

/// The env naming the cmux-tui daemon socket (acpmux passes its own to the bridge).
pub const DAEMON_SOCKET_ENV: &str = "CMUX_TUI_SOCKET";

/// The real daemons: the cmux-tui daemon on its local socket
/// (`CMUX_TUI_SOCKET`, else the running app's daemon, else the `main`
/// session's: [`super::daemon_socket`]) and this user's acpmux daemon
/// (`ACPMUX_SOCKET` / `ACPMUX_HOME`).
pub struct SocketDaemon {
    pub path: PathBuf,
    /// Every path the lookup considered, for the error when none answers.
    looked: Vec<super::daemon_socket::Candidate>,
    /// The app bundle this binary ships in ("cmux NIGHTLY"), for the not-running message.
    app: Option<String>,
}

impl SocketDaemon {
    pub fn from_env() -> Self {
        let mut daemon = Self::from_candidates(super::daemon_socket::from_process());
        daemon.app = std::env::current_exe()
            .ok()
            .map(|exe| exe.canonicalize().unwrap_or(exe))
            .and_then(|exe| super::daemon_socket::bundle_name(&exe));
        daemon
    }

    /// The daemon at `path` and no other: a socket another process's environment named (the
    /// terminal a chat types into, `hub/terminal_input.rs`).
    pub fn at(path: PathBuf) -> Self {
        Self { path, looked: Vec::new(), app: None }
    }

    /// The first of `candidates` whose socket exists, else the first.
    pub fn from_candidates(candidates: Vec<super::daemon_socket::Candidate>) -> Self {
        let path = super::daemon_socket::pick(&candidates)
            .map(|c| c.path.clone())
            .unwrap_or_else(|| cmux::raw::default_socket_path("main"));
        Self { path, looked: candidates, app: None }
    }

    /// Why the daemon could not be reached: the path tried and, when the lookup had others,
    /// every one it looked at and what named it.
    fn unreachable(&self, error: &io::Error) -> DaemonError {
        let mut why = format!("{} at {}", error, self.path.display());
        if self.looked.len() > 1 {
            let looked: Vec<String> = self
                .looked
                .iter()
                .map(|c| format!("{} ({})", c.path.display(), c.source))
                .collect();
            why.push_str(&format!("; looked for {}", looked.join(", ")));
        }
        DaemonError::Unreachable(why)
    }

    #[cfg(unix)]
    fn connect(&self) -> io::Result<std::os::unix::net::UnixStream> {
        let stream = std::os::unix::net::UnixStream::connect(&self.path)?;
        stream.set_read_timeout(Some(DAEMON_WAIT))?;
        stream.set_write_timeout(Some(DAEMON_WAIT))?;
        Ok(stream)
    }

    #[cfg(windows)]
    fn connect(&self) -> io::Result<cmux::local_socket::Stream> {
        let stream = cmux::local_socket::connect_same_user(&self.path)?;
        stream.set_read_timeout(Some(DAEMON_WAIT))?;
        stream.set_write_timeout(Some(DAEMON_WAIT))?;
        Ok(stream)
    }

    /// `{"cmd": cmd, ...params}` on a new connection; the reply's `data`. A
    /// daemon older than the command is restarted once with the installed
    /// build first (`daemon_skew.rs`).
    pub fn request(&self, cmd: &str, params: Value) -> Result<Value, DaemonError> {
        crate::daemon_skew::request(self, cmd, params)
    }
}

impl crate::daemon_skew::RawDaemon for SocketDaemon {
    fn restart_in_place(&self, cli: &std::path::Path) -> Result<(), String> {
        crate::daemon_skew::restart_in_place(cli, &self.path)
    }

    fn send_once(&self, cmd: &str, params: Value) -> Result<Value, DaemonError> {
        let unreachable = |e: io::Error| self.unreachable(&e);
        let mut stream = self.connect().map_err(unreachable)?;
        let id = format!("cu-{}", uuid::Uuid::now_v7().simple());
        let mut request = match params {
            Value::Object(map) => map,
            _ => serde_json::Map::new(),
        };
        request.insert("id".into(), json!(id));
        request.insert("cmd".into(), json!(cmd));
        let mut line = Value::Object(request).to_string();
        line.push('\n');
        stream.write_all(line.as_bytes()).map_err(unreachable)?;
        stream.flush().map_err(unreachable)?;
        let mut reader = BufReader::new((&mut stream).take(MAX_DAEMON_REPLY));
        loop {
            let mut reply = String::new();
            if reader.read_line(&mut reply).map_err(unreachable)? == 0 {
                return Err(DaemonError::Unreachable("the daemon closed the connection".into()));
            }
            let Ok(reply) = serde_json::from_str::<Value>(&reply) else { continue };
            if reply.get("id") != Some(&json!(id)) {
                continue; // an event or another answer
            }
            return daemon_reply(&reply);
        }
    }
}

/// Runs `fut` to completion from a blocking thread: on the current tokio
/// runtime when there is one (the bridge's calls run in `spawn_blocking`),
/// else on a small runtime of its own (the CLI).
fn block_on<T>(
    fut: impl std::future::Future<Output = Result<T, DaemonError>>,
) -> Result<T, DaemonError> {
    match tokio::runtime::Handle::try_current() {
        Ok(handle) => handle.block_on(fut),
        Err(_) => match tokio::runtime::Builder::new_current_thread().enable_all().build() {
            Ok(runtime) => runtime.block_on(fut),
            Err(e) => {
                Err(DaemonError::Unreachable(format!("no runtime for the acpmux daemon: {e}")))
            }
        },
    }
}

/// One acpmux daemon request; an `RpcError`'s `data.code` becomes the code.
pub fn acpmux_request(method: &str, params: Value) -> Result<Value, DaemonError> {
    block_on(async move {
        let client = crate::daemon::connect(false)
            .await
            .map_err(|e| DaemonError::Unreachable(format!("{e:#}")))?;
        client.request(method, params).await.map_err(|e| {
            match e.downcast_ref::<crate::client::DaemonError>() {
                Some(crate::client::DaemonError(rpc)) => DaemonError::Refused {
                    code: rpc
                        .data
                        .as_ref()
                        .and_then(|d| d["code"].as_str())
                        .unwrap_or("refused")
                        .to_owned(),
                    message: rpc.message.clone(),
                },
                None => DaemonError::Unreachable(format!("{e:#}")),
            }
        })
    })
}

impl Daemon for SocketDaemon {
    fn endpoint(&self) -> Result<Value, DaemonError> {
        self.request(ENDPOINT_CMD, json!({}))
    }

    fn remote_call(&self, params: Value) -> Result<Value, DaemonError> {
        acpmux_request(crate::rpc::method::MUX_COMPUTER_USE_CALL, params)
    }

    fn machines(&self) -> Result<Value, DaemonError> {
        acpmux_request(crate::rpc::method::MUX_COMPUTER_USE_MACHINES, json!({}))
    }

    fn workspace_name(&self, id: &str) -> Option<String> {
        workspace_name_in(&self.request("list-workspaces", json!({})).ok()?, id)
    }

    fn person_prompt(&self, session: &str) -> super::person_ask::PersonPrompt {
        use super::person_ask::{PersonPrompt, from_agent_list, from_info, terminal_of};
        // A terminal's agent: the daemon's last prompt of it (its prompt-submit hook).
        if let Some(terminal) = terminal_of(session) {
            return match self.request("list-agents", json!({"terminal": terminal})) {
                Ok(data) => from_agent_list(&data, terminal),
                Err(_) => PersonPrompt::Unknown,
            };
        }
        // A chat: its hub's record of the person's own prompts.
        let params = json!({"sessionId": session, "waitLogs": false});
        match acpmux_request(crate::rpc::method::MUX_INFO, params) {
            Ok(info) => from_info(&info),
            Err(_) => PersonPrompt::Unknown,
        }
    }

    fn not_running(&self) -> Option<String> {
        let paths: Vec<&std::path::Path> = if self.looked.is_empty() {
            vec![self.path.as_path()]
        } else {
            self.looked.iter().map(|c| c.path.as_path()).collect()
        };
        not_running_message(self.app.as_deref(), &paths)
    }
}

/// [`Daemon::not_running`] for daemon sockets at `paths`: Some when none of them exists. Only
/// on Unix, where a listening socket is a file; elsewhere a missing path proves nothing.
pub fn not_running_message(app: Option<&str>, paths: &[&std::path::Path]) -> Option<String> {
    if !cfg!(unix) || paths.is_empty() || paths.iter().any(|p| p.exists()) {
        return None;
    }
    let app = app.unwrap_or("the cmux app");
    let looked: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
    Some(format!(
        "{app} is not running on this Mac, so Computer Use has no daemon to ask (no socket at {}); open {app}, then try again.",
        looked.join(", ")
    ))
}

/// The `data` of a cmux-tui daemon reply, or why it refused (classic
/// `{ok:false, error, error_code}`).
pub fn daemon_reply(reply: &Value) -> Result<Value, DaemonError> {
    if reply["ok"] == json!(true) {
        return Ok(reply.get("data").cloned().unwrap_or(Value::Null));
    }
    let error = &reply["error"];
    let message = match error {
        Value::String(text) => text.clone(),
        Value::Object(_) => error["message"].as_str().unwrap_or("the daemon refused").to_owned(),
        _ => "the daemon refused".to_owned(),
    };
    let code = reply["error_code"]
        .as_str()
        .or_else(|| error["code"].as_str())
        .unwrap_or("refused")
        .to_owned();
    Err(DaemonError::Refused { code, message })
}

/// Why one attempt to reach the worker failed.
#[derive(Debug)]
enum Attempt {
    /// The connection failed or closed: ask the daemon again, resend.
    Transport(String),
    /// The worker answered the request with an error (not a tool result).
    Worker(String),
}

trait Duplex: Read + Write + Send {}
impl<T: Read + Write + Send> Duplex for T {}

/// A connection to the worker, and how to lift the hello's read timeout
/// once admitted (a call may wait on the person's approval).
struct Conn {
    stream: Box<dyn Duplex>,
    unbounded: Box<dyn FnOnce()>,
}

fn open(socket: &str) -> io::Result<Conn> {
    #[cfg(windows)]
    if socket.starts_with(r"\\.\pipe\") {
        // A named pipe has no read timeout; the hello waits on the worker.
        let pipe = std::fs::OpenOptions::new().read(true).write(true).open(socket)?;
        return Ok(Conn { stream: Box::new(pipe), unbounded: Box::new(|| {}) });
    }
    #[cfg(unix)]
    let stream = std::os::unix::net::UnixStream::connect(socket)?;
    #[cfg(windows)]
    let stream = cmux::local_socket::connect_same_user(std::path::Path::new(socket))?;
    stream.set_write_timeout(Some(HELLO_WAIT))?;
    stream.set_read_timeout(Some(HELLO_WAIT))?;
    let handle = stream.try_clone()?;
    Ok(Conn {
        stream: Box::new(stream),
        unbounded: Box::new(move || {
            let _ = handle.set_read_timeout(None);
        }),
    })
}

/// One connection: the secret, the hello, then `request`'s answer.
/// A connection to the worker past its hello, and how to lift its read timeout.
fn open_admitted(
    endpoint: &Endpoint,
) -> Result<(BufReader<Box<dyn Duplex>>, Box<dyn FnOnce()>), Attempt> {
    let transport = |e: io::Error| Attempt::Transport(e.to_string());
    let Conn { stream, unbounded } = open(&endpoint.socket).map_err(transport)?;
    let mut reader = BufReader::new(stream);
    let mut hello = json!({"secret": endpoint.secret}).to_string();
    hello.push('\n');
    reader.get_mut().write_all(hello.as_bytes()).map_err(transport)?;
    let answer = read_json(&mut reader).map_err(transport)?;
    if answer.get("ok").and_then(Value::as_bool) != Some(true) {
        // A stale secret after a worker restart: ask the daemon again.
        let reason = answer.get("reason").and_then(Value::as_str).unwrap_or("refused");
        return Err(Attempt::Transport(format!("the worker refused this connection: {reason}")));
    }
    Ok((reader, unbounded))
}

fn exchange(endpoint: &Endpoint, request: &Value) -> Result<Value, Attempt> {
    exchange_with(endpoint, request, true)
}

/// One request to the worker at `endpoint`, answered within the hello's read timeout
/// ([`HELLO_WAIT`]): no retry, no presence connection and never a wait on the person. For acpmux's
/// own passive reads (turn frames of a native window, `hub/turn_frames_native.rs`), which give up
/// rather than wait. The worker's result, or why there was none.
pub(crate) fn call_bounded(endpoint: &Endpoint, request: &Value) -> Result<Value, String> {
    exchange_with(endpoint, request, false).map_err(|e| match e {
        Attempt::Transport(why) | Attempt::Worker(why) => why,
    })
}

fn exchange_with(endpoint: &Endpoint, request: &Value, wait: bool) -> Result<Value, Attempt> {
    let transport = |e: io::Error| Attempt::Transport(e.to_string());
    let (mut reader, unbounded) = open_admitted(endpoint)?;
    if wait {
        unbounded();
    }
    let mut line = request.to_string();
    line.push('\n');
    reader.get_mut().write_all(line.as_bytes()).map_err(transport)?;
    reader.get_mut().flush().map_err(transport)?;
    loop {
        let reply = read_json(&mut reader).map_err(transport)?;
        if reply.get("id") != request.get("id") {
            continue;
        }
        if reply.get("ok").and_then(Value::as_bool) == Some(true) {
            return Ok(reply.get("result").cloned().unwrap_or(Value::Null));
        }
        let error = reply.get("error").and_then(Value::as_str).unwrap_or("error");
        let reason = reply.get("reason").and_then(Value::as_str).unwrap_or_default();
        return Err(Attempt::Worker(if reason.is_empty() {
            error.to_owned()
        } else {
            format!("{error}: {reason}")
        }));
    }
}

fn read_json(reader: &mut BufReader<Box<dyn Duplex>>) -> io::Result<Value> {
    let mut total = 0usize;
    let mut buf = Vec::new();
    loop {
        let available = match reader.fill_buf() {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        if available.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "the worker closed the connection",
            ));
        }
        // Up to and including the first newline, or all of it when there is none.
        let chunk = available.split_inclusive(|b| *b == b'\n').next().unwrap_or(available);
        let done = chunk.last() == Some(&b'\n');
        let used = chunk.len();
        buf.extend_from_slice(chunk);
        reader.consume(used);
        total += used;
        if total > wire::MAX_LINE {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "the worker's answer is too long",
            ));
        }
        if done {
            return serde_json::from_slice(&buf)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()));
        }
    }
}

/// What a call ended with.
#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    /// The worker's result, refusals included (`is_error` as returned).
    Output(ToolOutput),
    /// Computer Use is off on the machine.
    Off(String),
    /// No worker answered within the budget, or the request was refused.
    Failed { code: String, message: String },
}

impl Outcome {
    /// The MCP `tools/call` result.
    pub fn to_mcp(&self) -> Value {
        match self {
            Outcome::Output(out) => out.to_mcp(),
            Outcome::Off(reason) => ToolOutput::error(
                "computer_use_off",
                format!(
                    "Computer Use is off{}. {OFF_NEXT}",
                    if reason.is_empty() {
                        " on this machine".to_owned()
                    } else {
                        format!(": {reason}")
                    }
                ),
            )
            .to_mcp(),
            Outcome::Failed { code, message } => ToolOutput::error(code, message.clone()).to_mcp(),
        }
    }
}

/// A new call id; a retry of the same call reuses it.
pub fn new_call_id() -> String {
    uuid::Uuid::now_v7().to_string()
}

/// Who calls, for every request of one session.
pub struct Caller<D: Daemon> {
    pub daemon: D,
    /// The session key (the acpmux agent session id; `cli` for the CLI).
    pub session: String,
    /// Shown to the person: "Claude Code", "Codex".
    label: Mutex<String>,
    /// Set only by a daemon that runs a call for another machine, from its
    /// authenticated peer (`server/computer_use_relay.rs`); never from a
    /// request. None: the worker treats the call as local.
    origin: Option<Value>,
    budget: Duration,
    sleep: fn(Duration),
    endpoint: Mutex<Option<Endpoint>>,
    next_id: std::sync::atomic::AtomicU64,
    /// The agent cursor's tag: the one the agent set (`cursor_tag`, kept for the session's later
    /// calls), else its cmux workspace's name, read from the daemon on the first call.
    tag: Mutex<CursorTag>,
    /// The worker this session's presence connection (`session/attach`) is
    /// open to: it closes with this process, so a crashed agent's session
    /// ends and its cursor never lingers. None until the first call, and
    /// again once the worker it was open to went away.
    attached: std::sync::Arc<Mutex<Option<Endpoint>>>,
    /// No presence connection ([`Self::detached`]): the session outlives this process.
    detached: bool,
    /// An agent's session: a call on this computer needs the person's request
    /// ([`Self::with_person_ask`]); None for the person's own CLI.
    ask: Option<super::person_ask::Gate>,
}

/// Where the agent cursor's tag comes from.
#[derive(Default)]
struct CursorTag {
    /// Set by the agent (`cursor_tag` on a tool call).
    agent: Option<String>,
    /// The workspace the agent runs in (`CMUX_WORKSPACE_ID`), until its name is read.
    workspace: Option<String>,
    /// That workspace's name, once read (None after a read that found none).
    workspace_name: Option<Option<String>>,
}

impl<D: Daemon> Caller<D> {
    pub fn new(daemon: D, session: String, label: String) -> Self {
        Self {
            daemon,
            session,
            label: Mutex::new(label),
            origin: None,
            budget: RETRY_BUDGET,
            sleep: std::thread::sleep,
            endpoint: Mutex::new(None),
            next_id: std::sync::atomic::AtomicU64::new(1),
            tag: Mutex::new(CursorTag::default()),
            attached: std::sync::Arc::new(Mutex::new(None)),
            detached: false,
            ask: None,
        }
    }

    /// The same caller for an agent's session: its calls on this computer run only when the
    /// person asked for Computer Use ([`super::person_ask`]), except on a cmux Cloud machine.
    pub fn with_person_ask(mut self) -> Self {
        if super::person_ask::applies_here() {
            self.ask = Some(super::person_ask::Gate::default());
        }
        self
    }

    /// The same caller with the ask check whatever the machine (tests).
    #[cfg(test)]
    pub fn with_person_ask_anywhere(mut self) -> Self {
        self.ask = Some(super::person_ask::Gate::with_recheck(Duration::ZERO));
        self
    }

    /// The same caller with no presence connection (`session/attach`): its session outlives
    /// this process, so the element ids one short-lived process (the `cmux computer-use call`
    /// CLI) was shown still act in the next one with the same session key. The worker ends
    /// such a session once it has been idle a while (`server/detached.rs`); [`Self::idle`]
    /// hides its cursor after each call.
    pub fn detached(mut self) -> Self {
        self.detached = true;
        self
    }

    /// Whether this caller opens a presence connection on its first call.
    pub fn attaches(&self) -> bool {
        !self.detached && self.origin.is_none()
    }

    /// Opens this session's presence connection to `endpoint` (`session/attach`) unless one is
    /// open there; best effort. A thread holds it until the worker closes it (a restart; the
    /// next call attaches again); this process's exit closes it, which ends the session on the
    /// worker. Only for this machine's own agent (a relayed call's session is the other
    /// machine's).
    fn attach(&self, endpoint: &Endpoint) {
        if !self.attaches() {
            return;
        }
        let Ok(mut attached) = self.attached.lock() else { return };
        if attached.as_ref() == Some(endpoint) {
            return;
        }
        let request = json!({"id": self.id(), "method": "session/attach", "session": self.session});
        let Ok((mut reader, unbounded)) =
            open_admitted(endpoint).and_then(|(mut reader, unbounded)| {
                let mut line = request.to_string();
                line.push('\n');
                reader
                    .get_mut()
                    .write_all(line.as_bytes())
                    .map_err(|e| Attempt::Transport(e.to_string()))?;
                read_json(&mut reader).map_err(|e| Attempt::Transport(e.to_string()))?;
                Ok((reader, unbounded))
            })
        else {
            return;
        };
        *attached = Some(endpoint.clone());
        unbounded();
        let (slot, held) = (std::sync::Arc::clone(&self.attached), endpoint.clone());
        let _ = std::thread::Builder::new().name("cu-attach".into()).spawn(move || {
            // Nothing comes on it; it ends when the worker goes.
            let mut sink = [0u8; 256];
            while matches!(reader.get_mut().read(&mut sink), Ok(n) if n > 0) {}
            if let Ok(mut attached) = slot.lock()
                && attached.as_ref() == Some(&held)
            {
                *attached = None;
            }
        });
    }

    /// The cmux workspace the agent runs in: its name is the cursor's default tag.
    pub fn with_workspace(self, id: Option<String>) -> Self {
        if let Ok(mut tag) = self.tag.lock() {
            tag.workspace = id.filter(|id| !id.trim().is_empty());
        }
        self
    }

    /// The agent's own cursor tag (a call's `cursor_tag`): kept for the session's later calls; an
    /// empty one goes back to the workspace's name.
    pub fn set_cursor_tag(&self, tag: &str) {
        if let Ok(mut slot) = self.tag.lock() {
            slot.agent = cmux_computer_use::tools::safe_tag(tag);
        }
    }

    /// The tag a call carries now (reads the workspace's name once, on this blocking thread).
    pub fn cursor_tag(&self) -> Option<String> {
        let workspace = {
            let tag = self.tag.lock().ok()?;
            if let Some(agent) = &tag.agent {
                return Some(agent.clone());
            }
            if let Some(name) = &tag.workspace_name {
                return name.clone();
            }
            tag.workspace.clone()?
        };
        let name = self
            .daemon
            .workspace_name(&workspace)
            .and_then(|n| cmux_computer_use::tools::safe_tag(&n));
        if let Ok(mut tag) = self.tag.lock() {
            tag.workspace_name = Some(name.clone());
        }
        name
    }

    /// The same caller for a call another machine sent: `origin` is
    /// `{"kind":"remote","machine":..,"same_account":..}` from the link.
    pub fn with_origin(mut self, origin: Value) -> Self {
        self.origin = Some(origin);
        self
    }

    /// What the person sees as the caller (the agent's MCP `clientInfo`).
    pub fn set_label(&self, label: &str) {
        let label: String = label.chars().filter(|c| !c.is_control()).take(80).collect();
        if let (false, Ok(mut slot)) = (label.trim().is_empty(), self.label.lock()) {
            *slot = label;
        }
    }

    pub fn label(&self) -> String {
        self.label.lock().map(|l| l.clone()).unwrap_or_default()
    }

    /// The same caller with another retry budget (tests).
    pub fn with_budget(mut self, budget: Duration) -> Self {
        self.budget = budget;
        self
    }

    fn id(&self) -> u64 {
        self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    }

    /// Runs tool `name` once (by `call_id`) on this machine, or on
    /// `arguments.machine` through the daemon's machine route.
    pub fn call(&self, name: &str, arguments: &Value, call_id: &str) -> Outcome {
        let mut arguments = if arguments.is_object() { arguments.clone() } else { json!({}) };
        // The agent's cursor tag is the bridge's, not the tool's: it stays for the later calls.
        if let Some(tag) = arguments
            .as_object_mut()
            .and_then(|a| a.remove(cmux_computer_use::tools::CURSOR_TAG_ARG))
        {
            self.set_cursor_tag(tag.as_str().unwrap_or_default());
        }
        let machine = arguments
            .as_object_mut()
            .and_then(|a| a.remove("machine"))
            .and_then(|m| m.as_str().map(str::trim).map(str::to_owned))
            .filter(|m| !m.is_empty());
        // The person's request is the bridge's, never the tool's: out of every call's arguments,
        // and checked for this agent's calls on this computer ([`super::person_ask`]).
        if let Some(arguments) = arguments.as_object_mut() {
            let gate = self.ask.as_ref().filter(|_| self.origin.is_none() && machine.is_none());
            match gate {
                Some(gate) => {
                    if let Err(message) =
                        gate.check(name, arguments, || self.daemon.person_prompt(&self.session))
                    {
                        return Outcome::Failed {
                            code: super::person_ask::NOT_ASKED.into(),
                            message,
                        };
                    }
                }
                None => {
                    arguments.remove(cmux_computer_use::tools::PERSON_ASKED_ARG);
                }
            }
        }
        if self.origin.is_some() && (machine.is_some() || name == "list_machines") {
            // A call another machine sent runs here, never one hop further.
            return Outcome::Failed {
                code: "computer_use_remote_denied".into(),
                message: "a call from another machine runs only on this one".into(),
            };
        }
        if name == "list_machines" && machine.is_none() {
            return self.list_machines();
        }
        if let Some(machine) = machine {
            return self.remote(&machine, name, &arguments, call_id);
        }
        let request = CallRequest {
            id: self.id(),
            method: "tools/call".into(),
            name: Some(name.to_owned()),
            arguments,
            session: self.session.clone(),
            label: self.label(),
            call_id: Some(call_id.to_owned()),
            tag: self.cursor_tag(),
        };
        let mut request = serde_json::to_value(&request).unwrap_or(Value::Null);
        if let (Some(origin), Some(map)) = (&self.origin, request.as_object_mut()) {
            map.insert("origin".into(), origin.clone());
        }
        match self.send(&request) {
            Ok(result) => match ToolOutput::from_json(&result) {
                Some(out) => Outcome::Output(out),
                None => Outcome::Failed {
                    code: "worker_error".into(),
                    message: "the Computer Use worker sent a result this cmux cannot read".into(),
                },
            },
            // `status` still answers with Computer Use off: that is its status.
            Err(Outcome::Off(reason)) if name == "status" => {
                Outcome::Output(ToolOutput::ok(json!({
                    "engine": "cmux Computer Use",
                    "mode": "off",
                    "reason": reason,
                    "settings": "Settings > Computer Use",
                })))
            }
            // So is the app not running: `status` says so at once, with what to open.
            Err(Outcome::Failed { code, message })
                if name == "status" && code == DAEMON_NOT_RUNNING =>
            {
                Outcome::Output(ToolOutput::ok(json!({
                    "engine": "cmux Computer Use",
                    "mode": "not_running",
                    "reason": message,
                })))
            }
            Err(outcome) => outcome,
        }
    }

    /// `method` with no tool (`status`, `session/end`) to the local worker.
    pub fn request(&self, method: &str, extra: Value) -> Result<Value, Outcome> {
        let mut request = json!({"id": self.id(), "method": method, "session": self.session});
        if let (Some(target), Value::Object(extra)) = (request.as_object_mut(), extra) {
            target.extend(extra);
        }
        self.send(&request)
    }

    /// Ends the session on the worker, once, best effort (no retry: an
    /// unreachable worker has no session state to end).
    pub fn end_session(&self) {
        let Ok(Some(endpoint)) = self.endpoint.lock().map(|e| e.clone()) else { return };
        let request = json!({"id": self.id(), "method": "session/end", "session": self.session});
        let _ = exchange(&endpoint, &request);
    }

    /// The session's Computer Use is no longer active (`session/idle`): its cursor hides, its
    /// state (element ids, last looks) stays for its next call. Once, best effort, and only
    /// when a call reached the worker (no endpoint: nothing to hide).
    pub fn idle(&self) {
        let Ok(Some(endpoint)) = self.endpoint.lock().map(|e| e.clone()) else { return };
        let request = json!({"id": self.id(), "method": "session/idle", "session": self.session});
        let _ = exchange(&endpoint, &request);
    }

    fn send(&self, request: &Value) -> Result<Value, Outcome> {
        let deadline = Instant::now() + self.budget;
        let mut backoff = FIRST_BACKOFF;
        let mut last = String::new();
        // `status` reports a daemon that is not running at once; a call gives it a short grace.
        let is_status = request.get("name").and_then(Value::as_str) == Some("status")
            || request.get("method").and_then(Value::as_str) == Some("status");
        let grace = if is_status { Duration::ZERO } else { NOT_RUNNING_GRACE };
        let mut missing_since: Option<Instant> = None;
        loop {
            let cached = self.endpoint.lock().ok().and_then(|e| e.clone());
            let endpoint = match cached {
                Some(endpoint) => Some(endpoint),
                None => match self.daemon.endpoint() {
                    Ok(data) => match EndpointState::parse(&data) {
                        EndpointState::Ready(endpoint) => {
                            if let Ok(mut slot) = self.endpoint.lock() {
                                *slot = Some(endpoint.clone());
                            }
                            Some(endpoint)
                        }
                        EndpointState::Off(reason) => return Err(Outcome::Off(reason)),
                        EndpointState::Starting(reason) => {
                            last = if reason.is_empty() {
                                "the worker is starting".into()
                            } else {
                                reason
                            };
                            None
                        }
                        EndpointState::Unavailable(reason) => {
                            last = reason;
                            None
                        }
                    },
                    Err(DaemonError::Refused { code, message }) => {
                        // A daemon without the command never gets it by waiting. An older
                        // daemon an update left running was already swapped for the
                        // installed build once (`daemon_skew.rs`); the message says why not.
                        return Err(Outcome::Failed {
                            code: "computer_use_unavailable".into(),
                            message: format!(
                                "cmux could not start Computer Use: {message} ({code})."
                            ),
                        });
                    }
                    Err(e) => {
                        last = e.to_string();
                        if let Some(why) = self.daemon.not_running() {
                            let since = *missing_since.get_or_insert_with(Instant::now);
                            if since.elapsed() >= grace {
                                return Err(Outcome::Failed {
                                    code: DAEMON_NOT_RUNNING.into(),
                                    message: why,
                                });
                            }
                        } else {
                            missing_since = None;
                        }
                        None
                    }
                },
            };
            if let Some(endpoint) = endpoint {
                self.attach(&endpoint);
                match exchange(&endpoint, request) {
                    Ok(result) => return Ok(result),
                    Err(Attempt::Worker(message)) => {
                        return Err(Outcome::Failed { code: "worker_error".into(), message });
                    }
                    Err(Attempt::Transport(why)) => {
                        if let Ok(mut slot) = self.endpoint.lock() {
                            *slot = None;
                        }
                        last = why;
                    }
                }
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(Outcome::Failed {
                    code: "computer_use_unavailable".into(),
                    message: format!(
                        "cmux Computer Use did not answer for {} s ({last}). It restarts by itself; status shows when it is back.",
                        self.budget.as_secs()
                    ),
                });
            }
            (self.sleep)(backoff.min(deadline - now));
            backoff = (backoff * 2).min(MAX_BACKOFF);
        }
    }

    /// The person's other machines a call this Mac refused as locked can run on instead (design
    /// L3, the "remote" route): reachable now, Computer Use `ready` there, never `except` (the
    /// machine that just answered locked). Only machines the person already joined to this one,
    /// over their authenticated link; nothing here unlocks a Mac. Empty for a call another machine
    /// sent (it runs only here, never one hop further) and when the daemon cannot list them.
    pub fn routable_machines(&self, except: Option<&str>) -> Vec<String> {
        if self.origin.is_some() {
            return Vec::new();
        }
        let Ok(data) = self.daemon.machines() else { return Vec::new() };
        routable_in(&data, except)
    }

    /// `list_machines`: this machine's daemon knows the person's machines.
    fn list_machines(&self) -> Outcome {
        match self.daemon.machines() {
            Ok(data) => Outcome::Output(ToolOutput::ok(json!({
                "machines": data.get("machines").cloned().unwrap_or_else(|| json!([])),
            }))),
            Err(DaemonError::Refused { code, message }) => Outcome::Output(ToolOutput::ok(json!({
                "machines": [],
                "note": format!("Only this machine is reachable from here ({message}, {code})."),
            }))),
            Err(e) => {
                Outcome::Failed { code: "computer_use_unavailable".into(), message: e.to_string() }
            }
        }
    }

    /// One call on `machine`: the local daemon forwards it over the
    /// person's authenticated machine link; the remote daemon sets the
    /// origin from that link. A lost link retries the same call id.
    fn remote(&self, machine: &str, name: &str, arguments: &Value, call_id: &str) -> Outcome {
        let deadline = Instant::now() + self.budget;
        let mut backoff = FIRST_BACKOFF;
        let params = json!({
            "machine": machine,
            "name": name,
            "arguments": arguments,
            "session": self.session,
            "label": self.label(),
            "call_id": call_id,
            "tag": self.cursor_tag(),
        });
        loop {
            match self.daemon.remote_call(params.clone()) {
                Ok(data) => {
                    return match data.get("result").and_then(ToolOutput::from_json) {
                        Some(out) => Outcome::Output(out),
                        None if data.get("state").and_then(Value::as_str) == Some("off") => {
                            Outcome::Off(format!(
                                "on {machine}: {}",
                                data.get("reason").and_then(Value::as_str).unwrap_or("off")
                            ))
                        }
                        None => Outcome::Failed {
                            code: "worker_error".into(),
                            message: format!("{machine} sent a result this cmux cannot read"),
                        },
                    };
                }
                Err(DaemonError::Refused { code, message }) => {
                    if code != "unreachable" && code != "retry" {
                        return Outcome::Failed { code, message };
                    }
                    if Instant::now() >= deadline {
                        return Outcome::Failed { code, message };
                    }
                }
                Err(e) => {
                    if Instant::now() >= deadline {
                        return Outcome::Failed {
                            code: "computer_use_unavailable".into(),
                            message: e.to_string(),
                        };
                    }
                }
            }
            let now = Instant::now();
            (self.sleep)(backoff.min(deadline.saturating_duration_since(now)));
            backoff = (backoff * 2).min(MAX_BACKOFF);
        }
    }
}

/// The machine names in a `_acpmux/computer_use_machines` answer that can take a call now.
pub(crate) fn routable_in(data: &Value, except: Option<&str>) -> Vec<String> {
    data.get("machines")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|m| m["reachable"].as_bool() == Some(true) && m["computer_use"] == "ready")
        .filter_map(|m| m["name"].as_str())
        .filter(|name| Some(*name) != except)
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
#[path = "client_tests.rs"]
mod tests;
