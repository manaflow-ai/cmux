//! App servers: the top-level manifest `server` that implements an app's
//! catalog ops in its own process (app-platform.md, server kinds).
//!
//! Runs now: first-party `native` servers whose binary ships in the cmux
//! bundle (`binaries`), resolved next to `cmux-app-host`
//! ([`super::host::resolve_server_dir`]); `js` and `external` servers of any
//! tier, once the person approved them. Third-party native servers
//! (`artifacts`) answer `apps.server_unsupported` until artifact
//! verification lands. A declared binary that is not in the bundle answers
//! `apps.server_missing`; nothing retries it, so there is no crash loop.
//!
//! Approval ([`APPROVAL_SCOPE`]): a `js` or `external` server runs only
//! while the app holds `server:execute`, a scope the manifest asks for with
//! its reason and the consent card grants at install (revocable in
//! Settings, like any scope). Without it every op answers
//! `apps.server_unapproved`. A manifest that declares no server never runs
//! one, so both kinds are off unless the manifest declares them.
//!
//! - `js`: the catalog ops run as exports of the app's own QuickJS host
//!   (`runtime.main`, each op's `export`), the process a view gets: the same
//!   sandbox, VM limits and budget ladder (`budget.rs`). The server gate
//!   ([`Supervisor::admit_server_op`]) runs first. `lifecycle.start: always`
//!   keeps the host up with no view (`activation.rs`).
//! - `external`: a process the person starts, in any language, connects to
//!   the daemon's control socket with the app's credential
//!   (`server_external.rs`): only a credential the person approved in the
//!   cmux app (origin user), local connections only, one connection per
//!   app. It speaks this wire inside `apps-server-line` frames and may send
//!   `result` and `event` lines only.
//!
//! Lifecycle (`server.lifecycle`): `always` starts the server when the app is
//! installed and enabled (and when the supervisor starts for an app that
//! already is); `onDemand` (the default) starts it on the first `apps-run` of
//! one of its catalog ops. Disable and uninstall stop it. `idleStopSeconds`
//! stops an on-demand server that has no call in flight (absent: the
//! supervisor's idle stop; 0: never). An `always` server that crashes
//! restarts after a backoff, at most [`MAX_CRASHES`] times in a row.
//!
//! Wire: JSON lines on the server's stdin and stdout.
//!
//! - Catalog ops, supervisor -> server: `{"type":"op","id":"s1","op",
//!   "args":{},"origin":"user|cli|mcp|script|remote","idempotency_key"}`;
//!   server -> supervisor `{"type":"result","id":"s1","ok":true,"result":{}}`
//!   or `{"type":"result","id":"s1","ok":false,"error":{"code","message"}}`.
//!   Server events `{"type":"event","event","data"}` are broadcast to apps
//!   clients as `apps-server-event {app, name, data}`, under the full
//!   name (`cmux.<event>` for a first-party app).
//! - Host-only ops (`host.request` frames) are answered in `host_ops.rs`.
//!
//! Open tokens for user runs are minted in `open_tokens.rs`.
//!
//! Environment: an allowlist only. `CMUX_APP_ID`, `CMUX_APP_DATA_DIR` (the
//! app's data directory; one subdirectory per `server.data` entry, the
//! ephemeral ones emptied at each start; removed at uninstall), `TMPDIR`
//! (a per-app directory emptied at each start) and the daemon's `LANG`.
//! Anything else, link details included, goes over ops. The server's stderr
//! goes to the app's log.

use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, SyncSender, TrySendError, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::catalog::Package;
use super::host::Exit;
use super::mirror::{Origin, Tier};
use super::supervisor::{ApiError, Inner, MAX_CRASHES, Out, Responder, Supervisor};
use super::timer::TimerId;
use crate::backoff::Backoff;
use cmux_json::JsonSet as _;

/// Longest line a server may write (a 16 MiB file read, base64 encoded).
const MAX_LINE_BYTES: u64 = 32 << 20;
/// Lines queued for one server before it counts as stuck and is killed.
const QUEUE: usize = 4096;
/// How long a stopping server may take to exit after its stdin closed.
const STOP_GRACE: Duration = Duration::from_secs(5);
/// Longest stderr line kept in the app's log.
const LOG_LINE_BYTES: usize = 4096;

/// How to run one app's server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ServerSpec {
    pub binary: PathBuf,
    pub args: Vec<String>,
    /// `lifecycle.start` is `always`.
    pub always: bool,
    /// When an idle on-demand server stops; `None` never.
    pub idle: Option<Duration>,
}

/// This machine's key in `server.binaries`.
fn platform() -> Option<&'static str> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Some("darwin-arm64"),
        ("macos", "x86_64") => Some("darwin-x64"),
        ("linux", "aarch64") => Some("linux-arm64"),
        ("linux", "x86_64") => Some("linux-x64"),
        _ => None,
    }
}

/// The scope that approves an app's `js` or `external` server: asked for in
/// the manifest's `scopes`, granted on the consent card (module docs).
pub(super) const APPROVAL_SCOPE: &str = "server:execute";

/// The `server.kind` `package` declares, if it declares a server.
pub(super) fn kind(package: &Package) -> Option<&str> {
    package.manifest.get("server")?.get("kind")?.as_str()
}

/// The server process `package` declares: `None` without one (a `js`
/// server runs in the app host, not in a process of its own), `Err` when it
/// cannot run here. The daemon never starts an `external` server: until its
/// process connects, a call answers `apps.server_unavailable` at once.
pub(super) fn spec(
    package: &Package,
    dir: Option<&Path>,
    default_idle: Duration,
) -> Option<Result<ServerSpec, ApiError>> {
    let server = package.manifest.get("server")?;
    let id = &package.id;
    let kind = server["kind"].as_str().unwrap_or_default();
    if kind == "js" {
        return None;
    }
    if kind == "external" {
        return Some(Err(ApiError::new(
            "apps.server_unavailable",
            format!(
                "the external server of {id} is not connected: start it with the credential you approved"
            ),
        )));
    }
    let binaries = server.get("binaries").and_then(Value::as_object);
    let Some(binaries) = binaries.filter(|_| kind == "native" && package.tier == Tier::FirstParty)
    else {
        return Some(Err(ApiError::new(
            "apps.server_unsupported",
            format!("{id} declares a {kind} server; native servers run for first-party apps only"),
        )));
    };
    // The schema limits names to [a-z0-9-], so a name never leaves the directory.
    let Some(name) = platform().and_then(|p| binaries.get(p)).and_then(Value::as_str) else {
        return Some(Err(ApiError::new(
            "apps.server_missing",
            format!("{id} ships no server binary for this platform"),
        )));
    };
    let Some(binary) = dir.map(|d| d.join(name)).filter(|p| p.is_file()) else {
        return Some(Err(ApiError::new(
            "apps.server_missing",
            format!("the server binary {name} of {id} is not in the cmux bundle"),
        )));
    };
    let args = server["args"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|a| a.as_str().map(str::to_string))
        .collect();
    let always = server.pointer("/lifecycle/start").and_then(Value::as_str) == Some("always");
    let idle = match server.pointer("/lifecycle/idleStopSeconds").and_then(Value::as_u64) {
        Some(0) => None,
        Some(seconds) => Some(Duration::from_secs(seconds)),
        None => (!always).then_some(default_idle),
    };
    Some(Ok(ServerSpec { binary, args, always, idle }))
}

/// One running server process of an app.
pub(super) struct Server {
    pub generation: u64,
    pub process: Arc<ServerProcess>,
    pub spec: ServerSpec,
    /// Calls by wire id; every one waits for its `result` line.
    pub pending: HashMap<String, Responder>,
    /// Wire ids of pending calls admitted with origin user: while one is in
    /// flight, a relay line may claim origin user (`relay.rs`).
    pub user_ops: HashSet<String>,
    /// Lines for calls that arrived while the process was stopping; they go
    /// to the next process.
    pub queued: Vec<(String, Vec<u8>)>,
    pub next_id: u64,
    pub idle: Option<TimerId>,
    /// Asked to exit (idle, disable, uninstall); the exit is expected.
    pub stopping: bool,
    pub kill: Option<TimerId>,
    /// An `external` server: the control connection it attached on.
    pub client: Option<u64>,
}

/// Restart spacing of crashed `always` servers, per app.
#[derive(Default)]
pub(super) struct Crashes {
    pub count: u32,
    pub backoff: Option<Backoff>,
    pub restart: Option<TimerId>,
}

enum Outgoing {
    Line(Vec<u8>),
    Close,
}

/// A server process. Sending never blocks: lines go through a bounded queue
/// to a writer thread, so the supervisor lock never waits on the server.
pub(super) struct ServerProcess {
    queue: SyncSender<Outgoing>,
    /// The child's pid until the reader thread reaps it; a kill only signals
    /// a pid that is not reaped yet.
    pid: Arc<Mutex<Option<u32>>>,
    /// An external server's connection: set, its writer sends nothing more
    /// and ends (`server_external.rs`).
    detached: Option<Arc<std::sync::atomic::AtomicBool>>,
}

/// A started server that no thread owns yet: dropped, it is killed and
/// reaped, so a failed start leaves no process and no zombie.
struct ReapOnDrop(Option<std::process::Child>);

impl Drop for ReapOnDrop {
    fn drop(&mut self) {
        if let Some(mut child) = self.0.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// Starts one of a server's threads. Tests make the n-th start fail
/// ([`fail_thread_start_for_test`]), as a thread limit would.
fn thread(name: String, body: impl FnOnce() + Send + 'static) -> std::io::Result<()> {
    #[cfg(test)]
    if FAIL_THREAD_START.with(|fail| {
        let left = fail.get();
        fail.set(left.saturating_sub(1));
        left == 1
    }) {
        return Err(std::io::Error::other("thread start failed (test)"));
    }
    std::thread::Builder::new().name(name).spawn(body).map(drop)
}

#[cfg(test)]
thread_local! {
    /// 0: no failure; n: the n-th thread start from now fails.
    static FAIL_THREAD_START: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
thread_local! {
    /// The pid of the last server this test thread spawned.
    static LAST_SPAWNED_PID: std::cell::Cell<Option<u32>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
pub(super) fn last_spawned_pid_for_test() -> Option<u32> {
    LAST_SPAWNED_PID.with(std::cell::Cell::take)
}

/// Makes the `nth` thread start of this test thread's next spawn fail.
#[cfg(test)]
pub(super) fn fail_thread_start_for_test(nth: usize) {
    FAIL_THREAD_START.with(|fail| fail.set(nth));
}

impl ServerProcess {
    /// Spawns `binary` with only `env` set. `on_line` runs on the
    /// reader thread for each stdout line, `on_log` for each stderr line,
    /// and `on_exit` once after stdout closed and the child was reaped.
    pub fn spawn(
        binary: &Path,
        args: &[String],
        env: &[(String, String)],
        name: &str,
        on_line: impl Fn(Value) + Send + 'static,
        on_log: impl Fn(String) + Send + 'static,
        on_exit: impl FnOnce(Exit) + Send + 'static,
    ) -> std::io::Result<Self> {
        let mut child = Command::new(binary)
            .args(args)
            .env_clear()
            .envs(env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let (Some(stdin), Some(stdout), Some(stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(std::io::Error::other("the server has no stdio pipes"));
        };
        #[cfg(test)]
        LAST_SPAWNED_PID.with(|last| last.set(Some(child.id())));
        let pid = Arc::new(Mutex::new(Some(child.id())));
        // Until the reaper thread runs, a failed start kills and waits the child.
        let mut child = ReapOnDrop(Some(child));
        let (queue, outgoing) = sync_channel(QUEUE);
        thread(format!("cmux-app-server-w:{name}"), move || write_loop(stdin, outgoing))?;
        thread(format!("cmux-app-server-e:{name}"), move || {
            for line in BufReader::new(stderr).lines() {
                let Ok(mut line) = line else { break };
                if line.len() > LOG_LINE_BYTES {
                    let mut end = LOG_LINE_BYTES;
                    while !line.is_char_boundary(end) {
                        end -= 1;
                    }
                    line.truncate(end);
                }
                on_log(line);
            }
        })?;
        let reaper = pid.clone();
        thread(format!("cmux-app-server:{name}"), move || {
            let mut lines = BufReader::new(stdout);
            let mut line = Vec::new();
            loop {
                line.clear();
                match lines.by_ref().take(MAX_LINE_BYTES + 1).read_until(b'\n', &mut line) {
                    Ok(0) | Err(_) => break,
                    // An oversized line ends the server.
                    Ok(_) if line.last() != Some(&b'\n') => break,
                    Ok(_) if line.iter().all(u8::is_ascii_whitespace) => {}
                    Ok(_) => {
                        on_line(serde_json::from_slice(&line).unwrap_or_else(
                            |e| json!({ "type": "invalid", "error": e.to_string() }),
                        ));
                    }
                }
            }
            // Stdout closed (or a bad line): end the process, then reap it.
            if let Some(pid) =
                reaper.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
            {
                // SAFETY: signalling our own child by pid; it is not reaped yet.
                unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
            }
            let Some(mut child) = child.0.take() else { return };
            let exit = match child.wait() {
                Ok(status) => {
                    use std::os::unix::process::ExitStatusExt;
                    Exit { code: status.code(), signal: status.signal() }
                }
                Err(_) => Exit { code: None, signal: None },
            };
            on_exit(exit);
        })?;
        Ok(Self { queue, pid, detached: None })
    }

    /// An external server's end of the wire: each line goes to the control
    /// connection that attached it, as `apps-server-line {app, line}`
    /// through `deliver` (false: the connection is gone or full), on a
    /// writer thread, so the supervisor lock never waits on the connection.
    /// A close sends `{"type":"stop"}` first. `on_exit` runs once when the
    /// writer ends: closed, detached, or the connection refused a line.
    pub fn external(
        app: &str,
        deliver: impl Fn(&Value) -> bool + Send + 'static,
        on_exit: impl FnOnce(Exit) + Send + 'static,
    ) -> std::io::Result<Self> {
        let detached = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (queue, outgoing) = sync_channel::<Outgoing>(QUEUE);
        let (name, gone) = (app.to_string(), detached.clone());
        thread(format!("cmux-app-server-x:{name}"), move || {
            let frame =
                |line: Value| json!({ "event": "apps-server-line", "app": name, "line": line });
            while let Ok(item) = outgoing.recv() {
                if gone.load(std::sync::atomic::Ordering::Acquire) {
                    break;
                }
                let line = match item {
                    Outgoing::Line(line) => serde_json::from_slice(&line).unwrap_or(Value::Null),
                    Outgoing::Close => {
                        deliver(&frame(json!({ "type": "stop" })));
                        break;
                    }
                };
                if !deliver(&frame(line)) {
                    break;
                }
            }
            on_exit(Exit { code: Some(0), signal: None });
        })?;
        Ok(Self { queue, pid: Arc::new(Mutex::new(None)), detached: Some(detached) })
    }

    /// Queues one line. A server whose queue is full is stuck and is killed.
    pub fn send(&self, line: Vec<u8>) {
        if let Err(TrySendError::Full(_) | TrySendError::Disconnected(_)) =
            self.queue.try_send(Outgoing::Line(line))
        {
            self.kill();
        }
    }

    /// Closes the server's stdin after the queued lines: it reads end of
    /// input and exits.
    pub fn close(&self) {
        if self.queue.try_send(Outgoing::Close).is_err() {
            self.kill();
        }
    }

    pub fn kill(&self) {
        if let Some(detached) = &self.detached {
            detached.store(true, std::sync::atomic::Ordering::Release);
            // Wakes a writer waiting for a line; a full queue wakes it anyway.
            let _ = self.queue.try_send(Outgoing::Close);
            return;
        }
        if let Some(pid) = *self.pid.lock().unwrap_or_else(std::sync::PoisonError::into_inner) {
            // SAFETY: the pid is ours and not reaped (the reader takes it first).
            unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
        }
    }
}

fn write_loop(mut stdin: ChildStdin, outgoing: Receiver<Outgoing>) {
    while let Ok(item) = outgoing.recv() {
        match item {
            Outgoing::Line(line) => {
                if stdin.write_all(&line).and_then(|()| stdin.flush()).is_err() {
                    return;
                }
            }
            Outgoing::Close => return,
        }
    }
}

/// The scope a server op needs, from the fragment family and the op's risk:
/// the derivation `gen-cmux-global` uses for scopes.json (`<family>:read`,
/// `:write` for mutate-own and mutate-shared, `:execute`, `:external`).
/// `None` (destructive) means no app scope covers it: only the user runs it.
pub(super) fn op_scope(family: &str, entry: &Value) -> Option<String> {
    let verb = match entry["risk"].as_str() {
        Some("read") => "read",
        Some("mutate-own" | "mutate-shared") => "write",
        Some("execute") => "execute",
        Some("send-external") => "external",
        Some(_) => return None,
        None => match entry["class"].as_str() {
            Some("read") => "read",
            Some("mutation") => "write",
            _ => return None,
        },
    };
    Some(format!("{family}:{verb}"))
}

pub(super) fn line(value: &Value) -> Vec<u8> {
    let mut line = serde_json::to_vec(value).unwrap_or_default();
    line.push(b'\n');
    line
}

impl Supervisor {
    fn server_spec_locked(&self, inner: &Inner, app: &str) -> Option<Result<ServerSpec, ApiError>> {
        let package = inner.catalog.packages.get(app)?;
        spec(package, self.config.server_dir.as_deref(), self.config.idle_stop)
    }

    /// Whether `app`'s server may run: a `js` or `external` server needs the
    /// person's approval ([`APPROVAL_SCOPE`] granted); other kinds have
    /// their own checks ([`spec`]).
    pub(super) fn server_approved_locked(inner: &Inner, app: &str) -> Result<(), ApiError> {
        let Some(kind) = inner.catalog.packages.get(app).and_then(kind) else { return Ok(()) };
        if !matches!(kind, "js" | "external") {
            return Ok(());
        }
        let key = super::supervisor::HostKey { app: app.to_string(), preview: false };
        if Self::grant_for(inner, &key).scopes.contains(APPROVAL_SCOPE) {
            return Ok(());
        }
        Err(ApiError::new(
            "apps.server_unapproved",
            format!(
                "{app} declares a {kind} server you have not approved: its manifest asks for {APPROVAL_SCOPE}, which you grant when you install it"
            ),
        ))
    }

    /// The supervisor's own check of a server op, before the server's (a
    /// second layer): a `gesture: required` op needs origin user (admitted
    /// on the wire only from the hosting app connection, A2), and the app
    /// must hold the op's scope. A destructive op has no scope and needs
    /// origin user.
    pub(super) fn admit_server_op(
        inner: &Inner,
        app: &str,
        op: &str,
        origin: Origin,
    ) -> Result<(), ApiError> {
        let user = origin == Origin::User;
        let package = inner.catalog.packages.get(app);
        let Some((family, entry)) = package.and_then(|p| p.catalog_op(op)).or_else(|| {
            // A backend op the app serves: the backend catalog's policy (super::serves).
            package.and_then(|p| p.served_op(op)).map(|policy| {
                let family = op.split('.').next().unwrap_or(op).to_string();
                let mut entry = policy.entry;
                if policy.person_only {
                    entry.set("gesture", Value::from("required"));
                }
                (family, entry)
            })
        }) else {
            return Err(ApiError::new("apps.op.unknown", format!("{app} has no op {op}")));
        };
        if entry["gesture"] == "required" && !user {
            return Err(ApiError::new(
                "apps.gesture_required",
                format!("{op} runs only from a user action (a tap, palette pick or shortcut)"),
            ));
        }
        let key = super::supervisor::HostKey { app: app.to_string(), preview: false };
        match op_scope(&family, &entry) {
            Some(scope) if !Self::grant_for(inner, &key).scopes.contains(&scope) => {
                Err(ApiError::new("apps.scope_missing", format!("{app} is not granted {scope}")))
            }
            None if !user => {
                Err(ApiError::new("apps.scope_missing", format!("only you can run {op}")))
            }
            _ => Ok(()),
        }
    }

    /// True when `app` declares a server and `op` is one of its catalog ops,
    /// or a backend op it serves that a server may run (`serves`).
    /// A `js` server's ops run in the app host instead (`runs.rs`).
    pub(super) fn server_op_locked(inner: &Inner, app: &str, op: &str) -> bool {
        inner.catalog.packages.get(app).is_some_and(|package| {
            package.manifest.get("server").is_some()
                && kind(package) != Some("js")
                && (package.catalog_ops().iter().any(|(name, _)| name == op)
                    || package.served_op(op).is_some())
        })
    }

    /// Sends `op` to the app's server, starting it first when needed. The
    /// caller has checked install, enable and hidden access.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn call_server_locked(
        &self,
        inner: &mut Inner,
        app: &str,
        op: &str,
        mut args: Value,
        origin: Origin,
        idempotency_key: Option<String>,
        op_call: Option<u64>,
        respond: Responder,
    ) -> Vec<Out> {
        let outs = match self.start_server_locked(inner, app) {
            Ok(outs) => outs,
            Err(error) => return vec![Out::Respond(respond, Err(error))],
        };
        // Only the supervisor mints open tokens: a client's never reaches the
        // server, and only a user run (origin user, admitted by the A2 gate)
        // of one of the app's openOps gets one.
        if let Some(fields) = args.as_object_mut() {
            fields.remove("open_token");
        }
        let open_op = inner.catalog.packages.get(app).is_some_and(|p| p.open_ops().contains(op));
        let open_token = (origin == Origin::User && open_op).then(|| {
            super::open_tokens::mint_open_token(
                inner,
                app,
                op,
                idempotency_key.clone(),
                Instant::now(),
            )
        });
        let server = inner.servers.get_mut(app).expect("started");
        if let Some(timer) = server.idle.take() {
            self.timers.cancel(timer);
        }
        server.next_id += 1;
        let id = format!("s{}", server.next_id);
        let mut message = json!({
            "type": "op", "id": id, "op": op, "args": args, "origin": origin,
            "idempotency_key": idempotency_key,
        });
        if let Some(token) = open_token {
            message.set("open_token", json!(token));
        }
        let message = line(&message);
        server.pending.insert(id.clone(), respond);
        if origin == Origin::User {
            server.user_ops.insert(id.clone());
        }
        if server.stopping {
            server.queued.push((id.clone(), message));
        } else {
            server.process.send(message);
        }
        if let Some(call) = op_call {
            Self::op_sent_locked(inner, call, app, id);
        }
        outs
    }

    /// Starts the app's server unless one runs. A stopping server keeps its
    /// slot: calls queue and the next process starts after its exit, so one
    /// app never has two servers (single writer).
    fn start_server_locked(&self, inner: &mut Inner, app: &str) -> Result<Vec<Out>, ApiError> {
        if inner.servers.contains_key(app) {
            return Ok(vec![]);
        }
        let spec = match self.server_spec_locked(inner, app) {
            Some(Ok(spec)) => spec,
            Some(Err(error)) => return Err(error),
            None => {
                return Err(ApiError::new("apps.server_missing", format!("{app} has no server")));
            }
        };
        if let Some(timer) = inner.server_crashes.get_mut(app).and_then(|c| c.restart.take()) {
            self.timers.cancel(timer);
        }
        let env = self.prepare_server_env(inner, app)?;
        let generation = inner.next_generation;
        inner.next_generation += 1;
        let (me_line, me_log, me_exit) = (self.me.clone(), self.me.clone(), self.me.clone());
        let (app_line, app_log, app_exit) = (app.to_string(), app.to_string(), app.to_string());
        let process = ServerProcess::spawn(
            &spec.binary,
            &spec.args,
            &env,
            app,
            move |value| {
                if let Some(me) = me_line.upgrade() {
                    me.server_line(&app_line, generation, value);
                }
            },
            move |message| {
                if let Some(me) = me_log.upgrade() {
                    let outs = {
                        let mut inner =
                            me.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        me.log_locked(&mut inner, &app_log, "info", message)
                    };
                    me.emit(outs);
                }
            },
            move |exit| {
                if let Some(me) = me_exit.upgrade() {
                    me.server_exit(&app_exit, generation, exit);
                }
            },
        )
        .map_err(|e| {
            ApiError::new("apps.server_failed", format!("could not start the server: {e}"))
        })?;
        inner.servers.insert(
            app.to_string(),
            Server {
                generation,
                process: Arc::new(process),
                spec,
                pending: HashMap::new(),
                user_ops: HashSet::new(),
                queued: Vec::new(),
                next_id: 0,
                idle: None,
                stopping: false,
                kill: None,
                client: None,
            },
        );
        let mut outs = self.log_locked(inner, app, "info", "server started".into());
        outs.push(Out::Broadcast(
            json!({ "event": "apps-server", "app": app, "state": "running" }),
        ));
        Ok(outs)
    }

    /// Asks the app's server to exit; it is killed when it has not exited
    /// after [`STOP_GRACE`]. Calls in flight fail with `reason`.
    pub(super) fn stop_server_locked(
        &self,
        inner: &mut Inner,
        app: &str,
        reason: &str,
    ) -> Vec<Out> {
        if let Some(timer) = inner.server_crashes.get_mut(app).and_then(|c| c.restart.take()) {
            self.timers.cancel(timer);
        }
        let Some(server) = inner.servers.get_mut(app).filter(|s| !s.stopping) else {
            return vec![];
        };
        server.stopping = true;
        if let Some(timer) = server.idle.take() {
            self.timers.cancel(timer);
        }
        server.process.close();
        let process = server.process.clone();
        server.kill = Some(self.timers.schedule(STOP_GRACE, move || process.kill()));
        let mut outs: Vec<Out> = server
            .pending
            .drain()
            .map(|(_, respond)| {
                Out::Respond(respond, Err(ApiError::new("apps.server_stopped", reason)))
            })
            .collect();
        server.queued.clear();
        outs.extend(self.cancel_relay_calls_locked(inner, app));
        outs.extend(self.log_locked(inner, app, "info", format!("server stopping: {reason}")));
        outs
    }

    /// After a commit: an installed and enabled app with an `always` server
    /// runs it; any other app's server stops.
    pub(super) fn sync_server_locked(&self, inner: &mut Inner, app: &str) -> Vec<Out> {
        let active = inner.mirror.apps.get(app).is_some_and(|r| r.installed && r.enabled);
        if !active {
            // Enabling again starts over after a crash series.
            inner.server_crashes.remove(app);
            return self.stop_server_locked(inner, app, "disabled");
        }
        // A revoked approval ends a connected external server.
        if let Err(error) = Self::server_approved_locked(inner, app) {
            return self.stop_server_locked(inner, app, &error.message);
        }
        let gave_up = inner.server_crashes.get(app).is_some_and(|c| c.count > MAX_CRASHES);
        match self.server_spec_locked(inner, app) {
            Some(Ok(spec)) if spec.always && !gave_up => match self.start_server_locked(inner, app)
            {
                Ok(outs) => outs,
                Err(error) => self.log_locked(inner, app, "error", error.message),
            },
            // Logged once per commit or start; nothing retries it.
            Some(Err(error)) if !inner.servers.contains_key(app) => {
                let always = inner.catalog.packages.get(app).is_some_and(|p| {
                    p.manifest.pointer("/server/lifecycle/start").and_then(Value::as_str)
                        == Some("always")
                });
                if always { self.log_locked(inner, app, "error", error.message) } else { vec![] }
            }
            _ => vec![],
        }
    }

    /// At supervisor start: the `always` servers of enabled apps.
    pub(super) fn start_always_servers(&self) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let apps: Vec<String> = inner.catalog.packages.keys().cloned().collect();
            let mut outs = Vec::new();
            for app in apps {
                outs.extend(self.sync_server_locked(&mut inner, &app));
            }
            outs
        };
        self.emit(outs);
    }

    pub(super) fn server_line(&self, app: &str, generation: u64, value: Value) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if inner.servers.get(app).is_none_or(|s| s.generation != generation) {
                return;
            }
            if Self::is_terminal_line(&value) {
                let process = inner.servers[app].process.clone();
                drop(inner);
                self.terminal_line(app, &value).iter().for_each(|r| process.send(line(r)));
                return;
            }
            if super::relay::is_relay_line(&value) {
                let generation = inner.servers[app].generation;
                if inner.servers[app].stopping {
                    // An app being disabled or removed starts no Cloud call.
                    let reply = super::relay::stopping_reply(&value);
                    inner.servers[app].process.send(line(&reply));
                    return;
                }
                match self.relay_line_locked(&mut inner, app, generation, &value) {
                    Ok(outs) => {
                        drop(inner);
                        self.emit(outs);
                    }
                    Err(reply) => inner.servers[app].process.send(line(&reply)),
                }
                return;
            }
            if value["t"] == "host.request" {
                // The scope is read under the lock; the folder checks run after it is released.
                let allowed = Self::host_op_allowed(&inner, app, "cmux.host.link.get");
                let process = inner.servers[app].process.clone();
                drop(inner);
                let (reply, refused) = self.host_request(app, allowed, &value);
                process.send(line(&reply));
                if let Some(reason) = refused {
                    self.stop_for_unsafe_folder(app, &reason);
                }
                return;
            }
            let server = inner.servers.get_mut(app).expect("current server");
            match value["type"].as_str() {
                Some("result") => {
                    let id = value["id"].as_str().unwrap_or_default();
                    server.user_ops.remove(id);
                    let Some(respond) = server.pending.remove(id) else { return };
                    let result = if value["ok"] == true {
                        Ok(json!({ "value": value.get("result").cloned().unwrap_or(Value::Null) }))
                    } else {
                        Err(ApiError::from_body(&value["error"], "command.failed"))
                    };
                    if let Some(crashes) = inner.server_crashes.get_mut(app) {
                        crashes.count = 0;
                        crashes.backoff = None;
                    }
                    let mut outs = vec![Out::Respond(respond, result)];
                    outs.extend(self.server_idle_check_locked(&mut inner, app));
                    outs
                }
                Some("event") => {
                    // Events go out under their full name (`cmux.cloud.…`).
                    let name = value["event"].as_str().unwrap_or_default();
                    let name = match inner.catalog.packages.get(app) {
                        Some(package) => package.full_name(name),
                        None => name.to_string(),
                    };
                    vec![Out::Broadcast(json!({
                        "event": "apps-server-event", "app": app,
                        "name": name, "data": value["data"],
                    }))]
                }
                _ => self.log_locked(
                    &mut inner,
                    app,
                    "warn",
                    format!("server line ignored: {value}"),
                ),
            }
        };
        self.emit(outs);
    }

    /// Schedules the idle stop of an on-demand server with nothing in flight.
    pub(super) fn server_idle_check_locked(&self, inner: &mut Inner, app: &str) -> Vec<Out> {
        let Some(server) = inner.servers.get_mut(app) else { return vec![] };
        let Some(after) = server.spec.idle.filter(|_| !server.spec.always) else { return vec![] };
        if server.stopping || !server.pending.is_empty() || server.idle.is_some() {
            return vec![];
        }
        let (me, app_id, generation) = (self.me.clone(), app.to_string(), server.generation);
        server.idle = Some(self.timers.schedule(after, move || {
            let Some(me) = me.upgrade() else { return };
            let outs = {
                let mut inner = me.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                match inner.servers.get_mut(&app_id) {
                    Some(server)
                        if server.generation == generation && server.pending.is_empty() =>
                    {
                        server.idle = None;
                        me.stop_server_locked(&mut inner, &app_id, "idle")
                    }
                    _ => vec![],
                }
            };
            me.emit(outs);
        }));
        vec![]
    }

    pub(super) fn server_exit(&self, app: &str, generation: u64, exit: Exit) {
        // The path is read under the lock; the folder goes after it is released.
        let (outs, gone) = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if inner.servers.get(app).is_none_or(|s| s.generation != generation) {
                return;
            }
            let mut server = inner.servers.remove(app).expect("server");
            for timer in [server.idle.take(), server.kill.take()].into_iter().flatten() {
                self.timers.cancel(timer);
            }
            let queued: Vec<(String, Vec<u8>)> = std::mem::take(&mut server.queued);
            // Calls this process received fail; queued ones go to the next one.
            let (keep, sent): (HashMap<String, Responder>, HashMap<String, Responder>) =
                server.pending.drain().partition(|(id, _)| queued.iter().any(|(q, _)| q == id));
            let mut outs: Vec<Out> = sent
                .into_values()
                .map(|respond| {
                    Out::Respond(respond, Err(ApiError::new("apps.server_exited", exit.describe())))
                })
                .collect();
            outs.extend(self.terminal_server_gone_locked(&mut inner, app));
            outs.extend(self.cancel_relay_calls_locked(&mut inner, app));
            let level = if server.stopping { "info" } else { "error" };
            outs.extend(self.log_locked(
                &mut inner,
                app,
                level,
                format!("server {}", exit.describe()),
            ));
            outs.push(Out::Broadcast(
                json!({ "event": "apps-server", "app": app, "state": "stopped" }),
            ));
            let active = inner.mirror.apps.get(app).is_some_and(|r| r.installed && r.enabled);
            // Its temporary and socket folder goes with the process, unless a next process starts
            // now or by a restart timer (that start empties and checks the folder itself).
            let mut gone = None;
            if !queued.is_empty() {
                // Calls that arrived while it stopped: start the next process.
                outs.extend(self.restart_with_queued_locked(
                    &mut inner,
                    app,
                    keep,
                    queued,
                    server.next_id,
                    active,
                ));
            } else if !server.stopping && server.spec.always && active {
                outs.extend(self.schedule_server_restart_locked(&mut inner, app));
            } else {
                gone = self.server_dirs(app).ok().map(|(_, tmp)| tmp);
            }
            (outs, gone)
        };
        if let Some(tmp) = gone {
            super::server_tmp::remove_server_tmp(&tmp);
        }
        self.emit(outs);
    }

    fn restart_with_queued_locked(
        &self,
        inner: &mut Inner,
        app: &str,
        mut pending: HashMap<String, Responder>,
        queued: Vec<(String, Vec<u8>)>,
        next_id: u64,
        active: bool,
    ) -> Vec<Out> {
        let started = if active {
            self.start_server_locked(inner, app)
        } else {
            Err(ApiError::new("apps.disabled", "the app is disabled"))
        };
        match started {
            Ok(mut outs) => {
                let server = inner.servers.get_mut(app).expect("started");
                // Queued calls keep their wire ids; new ones never reuse them.
                server.next_id = next_id;
                for (id, message) in queued {
                    if let Some(respond) = pending.remove(&id) {
                        server.pending.insert(id, respond);
                        server.process.send(message);
                    }
                }
                outs.extend(pending.into_values().map(|respond| {
                    Out::Respond(
                        respond,
                        Err(ApiError::new("apps.server_exited", "server restarted")),
                    )
                }));
                outs
            }
            Err(error) => pending
                .into_values()
                .map(|respond| Out::Respond(respond, Err(error.clone())))
                .collect(),
        }
    }

    /// A crashed `always` server restarts after a backoff, at most
    /// [`MAX_CRASHES`] times in a row (a successful call resets the count).
    fn schedule_server_restart_locked(&self, inner: &mut Inner, app: &str) -> Vec<Out> {
        let crashes = inner.server_crashes.entry(app.to_string()).or_default();
        crashes.count += 1;
        if crashes.count > MAX_CRASHES {
            let count = crashes.count - 1;
            return self.log_locked(
                inner,
                app,
                "error",
                format!("server crashed {count} times in a row; not restarting until the app is enabled again"),
            );
        }
        let delay = crashes
            .backoff
            .get_or_insert_with(|| {
                Backoff::new(Duration::from_millis(500), Duration::from_secs(30))
            })
            .next_delay();
        let (me, app_id) = (self.me.clone(), app.to_string());
        crashes.restart = Some(self.timers.schedule(delay, move || {
            let Some(me) = me.upgrade() else { return };
            let outs = {
                let mut inner = me.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(crashes) = inner.server_crashes.get_mut(&app_id) {
                    crashes.restart = None;
                }
                me.sync_server_locked(&mut inner, &app_id)
            };
            me.emit(outs);
        }));
        vec![]
    }
}

impl Supervisor {
    /// The data and temporary directories of `app`'s server:
    /// `<state>/apps-data/<namespace>`, and the temporary (and socket) folder
    /// of server_tmp.rs, or why there is none (cx-wmd8x).
    /// A daemon without a state directory (an in-memory session) runs no app
    /// server: there is no private place for its data or sockets (fail closed).
    pub(super) fn server_dirs(&self, app: &str) -> Result<(PathBuf, PathBuf), String> {
        let base = self.config.state_dir.clone().ok_or_else(|| {
            "this daemon has no state directory, so app servers do not run here".to_string()
        })?;
        let namespace = cmux_app_manifest::app_namespace(app);
        let tmp = super::server_tmp::server_tmp_dir(&base, &namespace)?;
        Ok((base.join("apps-data").join(&namespace), tmp))
    }

    /// Creates the server's directories and returns its environment (the
    /// allowlist in the module docs).
    fn prepare_server_env(
        &self,
        inner: &Inner,
        app: &str,
    ) -> Result<Vec<(String, String)>, ApiError> {
        use std::os::unix::fs::DirBuilderExt;
        let failed = |e: std::io::Error| {
            ApiError::new("apps.server_failed", format!("server directories: {e}"))
        };
        let fresh = |dir: &Path| -> std::io::Result<()> {
            match std::fs::remove_dir_all(dir) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)
        };
        let (data, tmp) = self
            .server_dirs(app)
            .map_err(|e| ApiError::new("apps.server_failed", format!("server directories: {e}")))?;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&data).map_err(failed)?;
        let entries = inner
            .catalog
            .packages
            .get(app)
            .and_then(|p| p.manifest.pointer("/server/data").and_then(Value::as_array).cloned())
            .unwrap_or_default();
        for entry in entries {
            // The schema limits names to a local id, so a name stays inside.
            let Some(name) = entry["name"].as_str() else { continue };
            let dir = data.join(name);
            if entry["class"] == "ephemeral" {
                fresh(&dir).map_err(failed)?;
            } else {
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(&dir)
                    .map_err(failed)?;
            }
        }
        // The socket folder is a trust boundary: checked before it is emptied and after it is made.
        super::server_tmp::fresh_server_tmp(&tmp)
            .map_err(|e| ApiError::new("apps.server_failed", format!("server directories: {e}")))?;
        let mut env = vec![
            ("CMUX_APP_ID".to_string(), app.to_string()),
            ("CMUX_APP_DATA_DIR".to_string(), data.to_string_lossy().into_owned()),
            ("TMPDIR".to_string(), tmp.to_string_lossy().into_owned()),
        ];
        if let Ok(lang) = std::env::var("LANG") {
            env.push(("LANG".to_string(), lang));
        }
        Ok(env)
    }

    /// Uninstall: the server's data and temporary directories go with the
    /// app's storage.
    pub(super) fn remove_server_dirs(&self, app: &str) {
        if let Ok((data, tmp)) = self.server_dirs(app) {
            let _ = std::fs::remove_dir_all(data);
            super::server_tmp::remove_server_tmp(&tmp);
        }
    }
}

#[cfg(test)]
#[path = "servers_spawn_tests.rs"]
mod spawn_tests;
