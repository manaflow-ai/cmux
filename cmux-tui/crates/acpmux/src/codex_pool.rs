//! One shared `codex app-server` per login and launch, with each chat a thread on it (Leo,
//! 2026-12-04: "i heard codex's app server stuff and thread unloading we can do more there;
//! there was some exciting stuff that happened").
//!
//! Before, every Codex chat ran its own `codex app-server` over stdio, and an idle chat was
//! hibernated by ending that process; the next prompt started a new one and resumed the thread.
//! Codex's app-server now serves many connections over a Unix socket (`--listen unix://PATH`,
//! WebSocket text frames), unloads a thread that has had no subscriber and no activity for
//! `thread_unload_delay_secs` (60 s by default) and gives the memory back, and shares its stdio MCP
//! servers across threads. So a Codex chat's harness is now `acpmux codex-link -- <codex launch>`:
//! a small relay that copies the chat's stdio to that shared server.
//!
//! - **The pool key** is the launch's program, arguments and environment, less the per-chat
//!   variables the daemon names in [`THREAD_ENV`] (the chat's `ACPMUX_*` caller context, its
//!   temporary folder, ...). Two chats share a server only when everything else they would have
//!   started Codex with is the same: one account (`CODEX_HOME`, credentials), one config.
//! - **Per chat**: the cwd, approval policy, sandbox, model and the chat's own MCP servers were
//!   already sent per thread (`thread/start`, `turn/start`); the per-chat variables go with each
//!   `thread/start`, `thread/resume` and `thread/fork` as the thread's
//!   `shell_environment_policy.set`, so the chat's commands see its own values (a resume does
//!   not keep a start's config, so each one sends them again).
//! - **Isolation**: the server tells every connection when any thread starts or changes status.
//!   The relay passes on only its own threads (those its requests started, resumed or forked,
//!   and their subagents) and drops another chat's.
//! - **Idle**: when the hub hibernates the chat it ends the relay, as it ended the process
//!   before. The relay unsubscribes its threads first (closing the connection does too), and the
//!   server unloads them after the delay. Wake is a new relay and `thread/resume` on a warm server.
//! - **The server** is started by the first relay that finds none, as `acpmux codex-pool-serve`
//!   in a session (and on Linux a scope) of its own, so it outlives the chat, the agent host and
//!   the daemon. It ends after [`SERVER_IDLE`] with no loaded thread. A chat's thread id is what
//!   the hub already stores to resume it, and the thread's state is its rollout file, so a new
//!   server resumes every chat.
//! - **Fallback**: when the shared server cannot be reached or started, the relay runs the chat's
//!   own `codex app-server` in its place (`exec`, the same pid and pipes), as before.
//!   `ACPMUX_CODEX_POOL=0` (the daemon's env or the profile's) turns pooling off.

use anyhow::{Context as _, Result, anyhow};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The word the harness runs in place of `codex app-server`: `acpmux codex-link -- PROGRAM ARGS`.
pub const LINK_ARG: &str = "codex-link";
/// The shared server's keeper: `acpmux codex-pool-serve SOCKET -- PROGRAM ARGS`.
pub const SERVE_ARG: &str = "codex-pool-serve";
/// The per-chat variables of the relay's env, comma separated: they go to the chat's threads,
/// not into the pool key or the server's env.
pub const THREAD_ENV: &str = "ACPMUX_CODEX_POOL_THREAD_ENV";
/// `0` turns pooling off (daemon or profile env).
pub const SWITCH_ENV: &str = "ACPMUX_CODEX_POOL";
/// A server with no loaded thread for this long ends.
pub const SERVER_IDLE: Duration = Duration::from_secs(180);
/// How often the keeper asks the server for its loaded threads.
const WATCH_EVERY: Duration = Duration::from_secs(15);
/// The longest a relay waits for a server it started to listen.
const START_WAIT: Duration = Duration::from_secs(15);
/// The longest a relay waits for its unsubscribes when the chat ends.
const UNSUBSCRIBE_WAIT: Duration = Duration::from_millis(1500);
/// The id prefix of the relay's own requests, whose answers the chat never sees.
const OWN_ID: &str = "acpmux.codex-link.";
/// The longest line taken either way (a turn's image input).
const MAX_LINE: usize = 64 << 20;
/// Unix socket paths longer than this do not fit `sun_path` everywhere.
const MAX_SOCKET_PATH: usize = 100;

/// Whether a chat's local Codex launch goes through the pool: on unless `ACPMUX_CODEX_POOL=0`
/// in the profile's env or the daemon's.
pub fn wanted(profile_env: &BTreeMap<String, String>) -> bool {
    let off = |v: Option<&str>| v.is_some_and(|v| matches!(v.trim(), "0" | "false" | "off"));
    cfg!(unix)
        && !off(profile_env.get(SWITCH_ENV).map(String::as_str))
        && !off(std::env::var(SWITCH_ENV).ok().as_deref())
}

/// The relay's command line in place of `program`: this binary's `codex-link -- program`; the
/// launch's arguments follow. None when this binary's path is unknown.
pub fn link_argv(program: &str) -> Option<(String, Vec<String>)> {
    let me = crate::self_command::SelfCommand::current().ok()?;
    if !runs_acpmux(&me) {
        return None;
    }
    let words = [LINK_ARG, "--", program];
    let argv = me.args_lossy(&words);
    // The path, not `program()`: another process starts it (a scope wrapper, the agent host),
    // where `/proc/self/exe` is that process.
    Some((me.exe.to_string_lossy().into_owned(), argv))
}

/// Whether `program` (found on `path`, the launch's PATH, when it names no folder) serves app-server
/// connections on a Unix socket: its `app-server --help` names `unix://` (Codex 0.174 and later).
/// Asked once per binary and modification time; a Codex that cannot, or does not answer within
/// 3 s, keeps an app-server per chat.
pub fn serves_unix(program: &str, path: Option<&str>) -> bool {
    use std::sync::{Mutex, OnceLock};
    static SEEN: OnceLock<Mutex<HashMap<(PathBuf, Option<std::time::SystemTime>), bool>>> =
        OnceLock::new();
    let found = if program.contains('/') {
        Some(PathBuf::from(program))
    } else {
        path.map(str::to_owned)
            .or_else(|| std::env::var("PATH").ok())
            .unwrap_or_default()
            .split(':')
            .map(|dir| Path::new(dir).join(program))
            .find(|p| p.is_file())
    };
    let Some(found) = found else { return false };
    let modified = std::fs::metadata(&found).and_then(|m| m.modified()).ok();
    let key = (found.clone(), modified);
    let seen = SEEN.get_or_init(Default::default);
    if let Some(known) = seen.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return *known;
    }
    let answer = (|| {
        let mut child = std::process::Command::new(&found)
            .args(["app-server", "--help"])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .ok()?;
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            if child.try_wait().ok()?.is_some() {
                break;
            }
            if std::time::Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let mut text = String::new();
        std::io::Read::read_to_string(&mut child.stdout.take()?, &mut text).ok()?;
        Some(text.contains("unix://"))
    })()
    .unwrap_or(false);
    seen.lock().unwrap_or_else(|e| e.into_inner()).insert(key, answer);
    answer
}

/// Whether `me` answers acpmux's words: the `acpmux` binary, or the cmux multicall binary with
/// its prefix. A program that only embeds the hub (a test binary) has no `codex-link`, and its
/// chats keep an app-server of their own.
fn runs_acpmux(me: &crate::self_command::SelfCommand) -> bool {
    !me.prefix.is_empty()
        || me
            .exe
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with("acpmux") || n.starts_with("cmux"))
}

/// The env names `after` sets that `before` does not, or sets to another value: the per-chat
/// variables of a launch.
pub fn changed_names(
    before: &[(String, Option<String>)],
    after: &[(String, Option<String>)],
) -> Vec<String> {
    let old: HashMap<&str, &Option<String>> = before.iter().map(|(k, v)| (k.as_str(), v)).collect();
    let mut names: Vec<String> = after
        .iter()
        .filter(|(k, v)| v.is_some() && old.get(k.as_str()).is_none_or(|o| *o != v))
        .map(|(k, _)| k.clone())
        .collect();
    names.sort();
    names.dedup();
    names
}

/// The launch's split env: what the server runs with (and its key hashes), and what goes to
/// the chat's threads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SplitEnv {
    pub server: BTreeMap<String, String>,
    pub thread: BTreeMap<String, String>,
}

/// Split `env` by the [`THREAD_ENV`] list it carries.
pub fn split_env(env: impl IntoIterator<Item = (String, String)>) -> SplitEnv {
    let env: BTreeMap<String, String> = env.into_iter().collect();
    let names: HashSet<String> = env
        .get(THREAD_ENV)
        .map(|list| {
            list.split(',').map(str::trim).filter(|n| !n.is_empty()).map(str::to_owned).collect()
        })
        .unwrap_or_default();
    let mut split = SplitEnv { server: BTreeMap::new(), thread: BTreeMap::new() };
    for (k, v) in env {
        if k == THREAD_ENV {
            continue;
        }
        if names.contains(&k) {
            split.thread.insert(k, v);
        } else {
            split.server.insert(k, v);
        }
    }
    split
}

/// The pool's name for a launch: the same user, program, arguments and server env share one.
pub fn key(
    uid: u32,
    program: &str,
    args: &[String],
    server_env: &BTreeMap<String, String>,
) -> String {
    let bytes = serde_json::to_vec(&json!([uid, program, args, server_env])).unwrap_or_default();
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    digest.as_ref()[..12].iter().map(|b| format!("{b:02x}")).collect()
}

/// Where the pool's sockets are: `<home>/run/codex-pool`, or a short private folder under `/tmp`
/// when that path is too long for a socket.
pub fn socket_for(home: &Path, uid: u32, key: &str) -> PathBuf {
    let name = format!("{key}.sock");
    let preferred = home.join("run").join("codex-pool").join(&name);
    if preferred.as_os_str().len() <= MAX_SOCKET_PATH {
        return preferred;
    }
    PathBuf::from(format!("/tmp/acpmux-codex-pool-{uid}")).join(name)
}

/// The params of an outgoing `thread/start`, `thread/resume` or `thread/fork` with the chat's
/// variables set for its commands; a value the request names already wins.
pub fn with_thread_env(msg: &mut Value, thread_env: &BTreeMap<String, String>) {
    if thread_env.is_empty() {
        return;
    }
    let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) else { return };
    let config = params.entry("config").or_insert_with(|| json!({}));
    if !config.is_object() {
        *config = json!({});
    }
    let Some(config) = config.as_object_mut() else { return };
    // A dotted key the translator may have set stays as it is; its values are merged below.
    let dotted = config.remove("shell_environment_policy.set");
    let policy = config.entry("shell_environment_policy").or_insert_with(|| json!({}));
    if !policy.is_object() {
        *policy = json!({});
    }
    let Some(policy) = policy.as_object_mut() else { return };
    let set = policy.entry("set").or_insert_with(|| json!({}));
    if !set.is_object() {
        *set = json!({});
    }
    let Some(set) = set.as_object_mut() else { return };
    if let Some(Value::Object(dotted)) = dotted {
        for (k, v) in dotted {
            set.insert(k, v);
        }
    }
    for (k, v) in thread_env {
        set.entry(k.clone()).or_insert_with(|| Value::String(v.clone()));
    }
}

/// The methods the server sends every connection, about any thread.
fn broadcast(method: &str) -> bool {
    matches!(
        method,
        "thread/started"
            | "thread/status/changed"
            | "thread/readState/changed"
            | "thread/closed"
            | "thread/archived"
            | "thread/unarchived"
            | "thread/name/updated"
            | "thread/deleted"
    )
}

/// The thread a server message is about, if any.
fn thread_of(msg: &Value) -> Option<&str> {
    let params = msg.get("params")?;
    params
        .get("threadId")
        .and_then(Value::as_str)
        .or_else(|| params.pointer("/thread/id").and_then(Value::as_str))
        .or_else(|| params.get("conversationId").and_then(Value::as_str))
}

/// The thread a started thread was spawned from, if it is a subagent.
fn parent_of(msg: &Value) -> Option<&str> {
    let thread = msg.pointer("/params/thread")?;
    thread.get("parentThreadId").and_then(Value::as_str).or_else(|| {
        thread.pointer("/source/subAgent/thread_spawn/parent_thread_id").and_then(Value::as_str)
    })
}

/// What a relay passes on: one chat's view of the shared server.
#[derive(Debug, Default)]
pub struct Filter {
    /// The chat's own requests that answer with a thread (`thread/start`, `thread/resume`,
    /// `thread/fork`), by id.
    pending: HashMap<String, String>,
    /// The chat's threads, its subagents' included.
    pub mine: HashSet<String>,
    /// Threads another chat started.
    foreign: HashSet<String>,
    /// Broadcasts about a thread not known yet, held while one of the chat's own requests may
    /// still name it (the server may say a thread started before it answers its start).
    held: Vec<Value>,
}

fn id_key(id: &Value) -> String {
    id.to_string()
}

impl Filter {
    /// A line from the chat, before it goes to the server.
    pub fn from_client(&mut self, msg: &mut Value, thread_env: &BTreeMap<String, String>) {
        let method = msg.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
        let Some(id) = msg.get("id").cloned() else { return };
        if matches!(method.as_str(), "thread/start" | "thread/resume" | "thread/fork") {
            with_thread_env(msg, thread_env);
            self.pending.insert(id_key(&id), method);
        }
    }

    /// A line from the server: the lines the chat gets for it, in order.
    pub fn from_server(&mut self, msg: Value) -> Vec<Value> {
        let is_request = msg.get("method").is_some() && msg.get("id").is_some();
        if let (Some(id), false) = (msg.get("id"), msg.get("method").is_some()) {
            if id.as_str().is_some_and(|s| s.starts_with(OWN_ID)) {
                return Vec::new();
            }
            if self.pending.remove(&id_key(id)).is_some() {
                if let Some(tid) = msg.pointer("/result/thread/id").and_then(Value::as_str) {
                    self.mine.insert(tid.to_owned());
                    self.foreign.remove(tid);
                }
                let mut out = vec![msg];
                out.extend(self.release());
                return out;
            }
            return vec![msg];
        }
        if is_request {
            return vec![msg];
        }
        let method = msg.get("method").and_then(Value::as_str).unwrap_or_default();
        let Some(tid) = thread_of(&msg).map(str::to_owned) else { return vec![msg] };
        if self.mine.contains(&tid) {
            return vec![msg];
        }
        if method == "thread/started" && parent_of(&msg).is_some_and(|p| self.mine.contains(p)) {
            self.mine.insert(tid);
            return vec![msg];
        }
        if self.foreign.contains(&tid) {
            return Vec::new();
        }
        let held_thread = self.held.iter().any(|h| thread_of(h) == Some(tid.as_str()));
        if !broadcast(method) && !held_thread {
            // Only a subscriber gets a thread's items and turns: a thread of ours whose start
            // this relay did not see (a subagent whose parent it learns later).
            return vec![msg];
        }
        if self.starting() || held_thread {
            self.held.push(msg);
            return self.release();
        }
        if method == "thread/started" {
            self.foreign.insert(tid);
        }
        Vec::new()
    }

    /// Whether one of the chat's requests that name a thread is unanswered.
    fn starting(&self) -> bool {
        !self.pending.is_empty()
    }

    /// The held broadcasts that are the chat's now; with nothing pending, the rest are another
    /// chat's and are dropped.
    fn release(&mut self) -> Vec<Value> {
        let held = std::mem::take(&mut self.held);
        let mut out = Vec::new();
        for msg in held {
            let tid = thread_of(&msg).unwrap_or_default().to_owned();
            if !self.mine.contains(&tid)
                && msg.get("method").and_then(Value::as_str) == Some("thread/started")
                && parent_of(&msg).is_some_and(|p| self.mine.contains(p))
            {
                self.mine.insert(tid.clone());
            }
            if self.mine.contains(&tid) {
                out.push(msg);
            } else if self.starting() {
                self.held.push(msg);
            } else if msg.get("method").and_then(Value::as_str) == Some("thread/started") {
                self.foreign.insert(tid);
            }
        }
        out
    }

    /// The relay's own unsubscribes for every thread of the chat, as the chat ends.
    pub fn unsubscribes(&self) -> Vec<Value> {
        let mut ids: Vec<&String> = self.mine.iter().collect();
        ids.sort();
        ids.into_iter()
            .enumerate()
            .map(|(i, tid)| {
                json!({"jsonrpc": "2.0", "id": format!("{OWN_ID}unsubscribe.{i}"),
                       "method": "thread/unsubscribe", "params": {"threadId": tid}})
            })
            .collect()
    }
}

// ---------------------------------------------------------------------------------------------
// The relay: `acpmux codex-link -- PROGRAM ARGS`.

/// `acpmux codex-link -- PROGRAM ARGS` (and `codex-pool-serve`).
pub fn subcommand(args: &[OsString]) -> Option<Result<()>> {
    let rest = args.get(1..).unwrap_or_default();
    match args.first()?.to_str()? {
        LINK_ARG => Some(link_main(rest)),
        SERVE_ARG => Some(serve_main(rest)),
        _ => None,
    }
}

fn after_dashes(args: &[OsString]) -> Result<(String, Vec<String>)> {
    let at = args.iter().position(|a| a == "--").map_or(0, |i| i + 1);
    let mut words = args[at..].iter().map(|a| a.to_string_lossy().into_owned());
    let program = words.next().ok_or_else(|| anyhow!("no Codex program after `--`"))?;
    Ok((program, words.collect()))
}

fn uid() -> u32 {
    #[cfg(unix)]
    // SAFETY: getuid has no preconditions.
    let id = unsafe { libc::getuid() };
    #[cfg(not(unix))]
    let id = 0;
    id
}

#[cfg(unix)]
fn link_main(args: &[OsString]) -> Result<()> {
    let (program, launch) = after_dashes(args)?;
    let split = split_env(std::env::vars());
    let key = key(uid(), &program, &launch, &split.server);
    let socket = socket_for(&crate::config::home(), uid(), &key);
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let connected = runtime.block_on(connect_or_start(&socket, &program, &launch, &split.server));
    match connected {
        Ok(ws) => {
            eprintln!("acpmux codex-link: shared Codex app-server {key}");
            let result = runtime.block_on(relay(ws, socket, program, launch, split));
            // The stdin reader is a blocking read that never ends on its own.
            runtime.shutdown_timeout(Duration::from_millis(100));
            result
        }
        Err(error) => {
            eprintln!(
                "acpmux codex-link: shared Codex app-server unavailable ({error:#}); \
                 running this chat's own"
            );
            drop(runtime);
            Err(exec_own(&program, &launch))
        }
    }
}

#[cfg(not(unix))]
fn link_main(_args: &[OsString]) -> Result<()> {
    Err(crate::platform::unsupported("the shared Codex app-server"))
}

/// Run the chat's own `codex app-server` in this process's place.
#[cfg(unix)]
fn exec_own(program: &str, launch: &[String]) -> anyhow::Error {
    use std::os::unix::process::CommandExt as _;
    let error = std::process::Command::new(program).args(launch).env_remove(THREAD_ENV).exec();
    anyhow!("could not run {program}: {error}")
}

type Ws = tokio_tungstenite::WebSocketStream<tokio::net::UnixStream>;

#[cfg(unix)]
async fn connect(socket: &Path) -> Result<Ws> {
    let stream = tokio::net::UnixStream::connect(socket)
        .await
        .with_context(|| format!("connect {}", socket.display()))?;
    let config = tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
        .max_message_size(Some(MAX_LINE))
        .max_frame_size(Some(MAX_LINE));
    let (ws, _) =
        tokio_tungstenite::client_async_with_config("ws://localhost/", stream, Some(config))
            .await
            .with_context(|| format!("handshake {}", socket.display()))?;
    Ok(ws)
}

/// A connection to the launch's shared server, starting its keeper when none listens.
#[cfg(unix)]
async fn connect_or_start(
    socket: &Path,
    program: &str,
    launch: &[String],
    server_env: &BTreeMap<String, String>,
) -> Result<Ws> {
    if let Ok(ws) = connect(socket).await {
        return Ok(ws);
    }
    let dir = socket.parent().ok_or_else(|| anyhow!("socket has no folder"))?;
    private_dir(dir)?;
    // One start at a time per key: the lock is held until the server listens.
    let lock_path = socket.with_extension("start.lock");
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(&lock_path)
        .with_context(|| format!("open {}", lock_path.display()))?;
    let lock = tokio::task::spawn_blocking(move || {
        use std::os::fd::AsRawFd as _;
        // SAFETY: a valid descriptor this closure owns.
        (unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } == 0).then_some(lock)
    })
    .await?
    .ok_or_else(|| anyhow!("lock {}", lock_path.display()))?;
    if let Ok(ws) = connect(socket).await {
        return Ok(ws);
    }
    let mut keeper = start_keeper(socket, program, launch, server_env)?;
    let deadline = tokio::time::Instant::now() + START_WAIT;
    let ws = loop {
        match connect(socket).await {
            Ok(ws) => break ws,
            Err(e) if tokio::time::Instant::now() >= deadline => {
                return Err(e.context("the shared Codex app-server did not start listening"));
            }
            Err(e) => {
                // A keeper that ended before it listened (a Codex too old for `--listen`): no
                // wait for the deadline.
                if let Ok(Some(status)) = keeper.try_wait() {
                    return Err(e.context(format!("the shared Codex app-server ended: {status}")));
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }
    };
    drop(lock);
    // Reaped in the background: it lives on after this relay.
    std::thread::spawn(move || {
        let _ = keeper.wait();
    });
    Ok(ws)
}

#[cfg(unix)]
fn private_dir(dir: &Path) -> Result<()> {
    use std::os::unix::fs::{DirBuilderExt as _, MetadataExt as _, PermissionsExt as _};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let meta = std::fs::metadata(dir)?;
    anyhow::ensure!(meta.uid() == uid(), "{} is another user's", dir.display());
    if meta.permissions().mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Start `acpmux codex-pool-serve SOCKET -- PROGRAM ARGS` with the server env only, in a
/// session of its own (and on Linux a scope of its own in the sessions slice), so ending the
/// chat that started it never ends it.
#[cfg(unix)]
fn start_keeper(
    socket: &Path,
    program: &str,
    launch: &[String],
    server_env: &BTreeMap<String, String>,
) -> Result<std::process::Child> {
    use std::os::unix::process::CommandExt as _;
    let me = crate::self_command::SelfCommand::current()?;
    let mut words: Vec<OsString> =
        vec![SERVE_ARG.into(), socket.into(), "--".into(), program.into()];
    words.extend(launch.iter().map(OsString::from));
    let log =
        std::fs::OpenOptions::new().create(true).append(true).open(socket.with_extension("log"))?;
    let home = server_env.get("HOME").map(PathBuf::from).filter(|h| h.is_dir());
    let build = |argv: Vec<OsString>| -> Result<std::process::Command> {
        let (first, rest) = argv.split_first().ok_or_else(|| anyhow!("empty command"))?;
        let mut cmd = std::process::Command::new(first);
        cmd.args(rest)
            .env_clear()
            .envs(server_env)
            .current_dir(home.clone().unwrap_or_else(|| PathBuf::from("/")))
            .stdin(std::process::Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log.try_clone()?);
        // SAFETY: setsid is async-signal-safe.
        unsafe {
            cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
        Ok(cmd)
    };
    let own = me.args(&words);
    let own: Vec<OsString> = std::iter::once(me.exe.clone().into_os_string()).chain(own).collect();
    #[cfg(target_os = "linux")]
    if let Some(runner) = crate::session_scope::scope_runner() {
        let unit = format!(
            "acpmux-codex-pool-{}-{}",
            socket.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default(),
            std::process::id()
        );
        let mut argv: Vec<OsString> = vec![
            runner.into(),
            "--user".into(),
            "--scope".into(),
            "--quiet".into(),
            "--collect".into(),
            format!("--slice={}", crate::session_scope::SESSIONS_SLICE).into(),
            format!("--unit={unit}").into(),
            "--".into(),
        ];
        argv.extend(own.iter().cloned());
        // `systemd-run --scope` execs the keeper in the new scope: the same pid.
        if let Ok(mut child) = build(argv).and_then(|mut c| Ok(c.spawn()?)) {
            std::thread::sleep(Duration::from_millis(50));
            match child.try_wait() {
                // No scope (no user manager): start it without one.
                Ok(Some(status)) if !status.success() => {}
                _ => return Ok(child),
            }
        }
    }
    build(own)?.spawn().context("start the shared Codex app-server")
}

/// Copy the chat's stdio to the shared server through [`Filter`] until the chat or the server
/// goes. On the chat's end, unsubscribe its threads first.
#[cfg(unix)]
async fn relay(
    ws: Ws,
    socket: PathBuf,
    program: String,
    launch: Vec<String>,
    split: SplitEnv,
) -> Result<()> {
    use futures_util::{SinkExt as _, StreamExt as _};
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _};
    use tokio_tungstenite::tungstenite::Message;
    let mut ws = ws;
    let mut filter = Filter::default();
    let mut stdin = tokio::io::BufReader::with_capacity(1 << 16, tokio::io::stdin()).lines();
    let mut stdout = tokio::io::stdout();
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    // The chat's `initialize` and `initialized`, replayed to a new server while the chat has
    // no thread on the old one.
    let mut handshake: Vec<Value> = Vec::new();
    loop {
        tokio::select! {
            line = stdin.next_line() => {
                let Ok(Some(line)) = line else { break };
                let Ok(mut msg) = serde_json::from_str::<Value>(&line) else { continue };
                if matches!(msg.get("method").and_then(Value::as_str), Some("initialize" | "initialized")) {
                    handshake.push(msg.clone());
                }
                filter.from_client(&mut msg, &split.thread);
                if ws.send(Message::Text(msg.to_string().into())).await.is_err() {
                    break;
                }
            }
            frame = ws.next() => {
                let text = match frame {
                    Some(Ok(Message::Text(t))) => t,
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => {
                        // The server went. A chat with no thread on it moves to a new one; one
                        // with threads ends, and the hub resumes them on its next prompt.
                        if filter.mine.is_empty() && filter.pending.is_empty() {
                            match connect_or_start(&socket, &program, &launch, &split.server).await {
                                Ok(next) => {
                                    ws = next;
                                    for (i, msg) in handshake.iter().enumerate() {
                                        let mut msg = msg.clone();
                                        if msg.get("id").is_some() {
                                            msg["id"] = Value::String(format!("{OWN_ID}replay.{i}"));
                                        }
                                        let _ = ws.send(Message::Text(msg.to_string().into())).await;
                                    }
                                    continue;
                                }
                                Err(_) => return Ok(()),
                            }
                        }
                        return Ok(());
                    }
                    Some(Ok(_)) => continue,
                };
                let Ok(msg) = serde_json::from_str::<Value>(&text) else { continue };
                for out in filter.from_server(msg) {
                    let mut line = out.to_string();
                    line.push('\n');
                    if stdout.write_all(line.as_bytes()).await.is_err() {
                        return Ok(());
                    }
                }
                let _ = stdout.flush().await;
            }
            _ = term.recv() => break,
        }
    }
    // The chat ended (hibernate, stop, close): let the server unload its threads now.
    let unsubscribes = filter.unsubscribes();
    let waiting = unsubscribes.len();
    for msg in unsubscribes {
        let _ = ws.send(Message::Text(msg.to_string().into())).await;
    }
    let _ = tokio::time::timeout(UNSUBSCRIBE_WAIT, async {
        let mut answered = 0;
        while answered < waiting {
            match ws.next().await {
                Some(Ok(Message::Text(t))) => {
                    if t.contains(OWN_ID) {
                        answered += 1;
                    }
                }
                Some(Ok(_)) => {}
                _ => break,
            }
        }
    })
    .await;
    let _ = ws.close(None).await;
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// The keeper: `acpmux codex-pool-serve SOCKET -- PROGRAM ARGS`.

#[cfg(unix)]
fn serve_main(args: &[OsString]) -> Result<()> {
    use std::os::fd::AsRawFd as _;
    let socket = PathBuf::from(
        args.first().ok_or_else(|| anyhow!("usage: acpmux {SERVE_ARG} SOCKET -- PROGRAM ARGS"))?,
    );
    let (program, launch) = after_dashes(args)?;
    // One keeper per socket for its whole life.
    let lock_path = socket.with_extension("lock");
    let lock =
        std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(&lock_path)?;
    // SAFETY: a valid descriptor held for this process's life.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(());
    }
    let _ = std::fs::remove_file(&socket);
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let result = runtime.block_on(serve(&socket, &program, &launch));
    let _ = std::fs::remove_file(&socket);
    drop(lock);
    result
}

#[cfg(not(unix))]
fn serve_main(_args: &[OsString]) -> Result<()> {
    Err(crate::platform::unsupported("the shared Codex app-server"))
}

#[cfg(unix)]
async fn serve(socket: &Path, program: &str, launch: &[String]) -> Result<()> {
    let mut child = tokio::process::Command::new(program)
        .args(launch)
        .arg("--listen")
        .arg(format!("unix://{}", socket.display()))
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("start {program}"))?;
    eprintln!("acpmux codex-pool-serve: {} pid {:?}", socket.display(), child.id());
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut idle = Duration::ZERO;
    let mut tick = tokio::time::interval(WATCH_EVERY);
    tick.tick().await;
    loop {
        tokio::select! {
            status = child.wait() => {
                eprintln!("acpmux codex-pool-serve: app-server ended: {status:?}");
                return Ok(());
            }
            _ = term.recv() => break,
            _ = tick.tick() => {
                match loaded_threads(socket).await {
                    Ok(0) => idle += WATCH_EVERY,
                    Ok(_) => idle = Duration::ZERO,
                    // Not answering yet (starting) or busy: no change.
                    Err(_) => {}
                }
                if idle >= SERVER_IDLE {
                    eprintln!("acpmux codex-pool-serve: no loaded thread for {}s; ending", idle.as_secs());
                    break;
                }
            }
        }
    }
    if let Some(pid) = child.id() {
        // SAFETY: the child is unreaped, so the pid is still ours.
        unsafe { libc::kill(pid as i32, libc::SIGTERM) };
    }
    if tokio::time::timeout(Duration::from_secs(5), child.wait()).await.is_err() {
        let _ = child.kill().await;
    }
    Ok(())
}

/// How many threads the server has loaded (`thread/loaded/list`, every page).
#[cfg(unix)]
pub async fn loaded_threads(socket: &Path) -> Result<usize> {
    use futures_util::{SinkExt as _, StreamExt as _};
    use tokio_tungstenite::tungstenite::Message;
    let mut ws = connect(socket).await?;
    let ask = async {
        let send = |id: &str, method: &str, params: Value| {
            Message::Text(
                json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}).to_string().into(),
            )
        };
        ws.send(send("w0", "initialize", json!({"clientInfo": {"name": "acpmux_pool_keeper", "title": "acpmux", "version": env!("CARGO_PKG_VERSION")}})))
            .await?;
        ws.send(Message::Text(json!({"jsonrpc":"2.0","method":"initialized"}).to_string().into()))
            .await?;
        let mut count = 0usize;
        let mut cursor: Option<Value> = None;
        for page in 0..1000 {
            let id = format!("w{}", page + 1);
            let params = cursor.take().map_or_else(|| json!({}), |c| json!({"cursor": c}));
            ws.send(send(&id, "thread/loaded/list", params)).await?;
            loop {
                let Some(frame) = ws.next().await else { anyhow::bail!("closed") };
                let Message::Text(text) = frame? else { continue };
                let msg: Value = serde_json::from_str(&text)?;
                if msg.get("id").and_then(Value::as_str) != Some(id.as_str()) {
                    continue;
                }
                let result =
                    msg.get("result").ok_or_else(|| anyhow!("thread/loaded/list refused"))?;
                count += result.get("data").and_then(Value::as_array).map_or(0, Vec::len);
                cursor = result.get("nextCursor").filter(|c| !c.is_null()).cloned();
                break;
            }
            if cursor.is_none() {
                return Ok(count);
            }
        }
        Ok(count)
    };
    let count = tokio::time::timeout(Duration::from_secs(10), ask)
        .await
        .map_err(|_| anyhow!("timed out"))?;
    let _ = ws.close(None).await;
    count
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "codex_pool_tests.rs"]
mod tests;
