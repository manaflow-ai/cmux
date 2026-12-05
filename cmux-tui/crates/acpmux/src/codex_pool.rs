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
//!
//! Lifecycle (Leo, 2026-12-05: "if the shared server crashes does it really crash tho? and cant
//! we simply have good lifecycles?"):
//! - **Restart**: the keeper starts Codex again at once when it ends on its own (a crash, a
//!   kill, an exit), up to [`RESTARTS`] times a minute; past that it ends and the next chat
//!   starts a new keeper, or runs its own.
//! - **Rejoin**: a relay whose server ended connects to the new one, initializes as the chat
//!   did, resumes every thread of the chat from its rollout with the chat's params and env, and
//!   sends a turn that was cut short once more (`codex_pool_rejoin.rs`). An idle chat notices
//!   nothing; a turn that had run a tool ends as failed with a clear error, never a hang.
//! - **Shards**: at most [`SHARD_CHATS`] chats share one server; the next go to another server
//!   of the same launch, so one server's end reaches at most that many chats. A chat holds its
//!   seat (a lock file) for the relay's life and goes back to its last server when it wakes.
//! - **Upgrades**: the key holds the Codex binary's identity (path, inode, size, time), so once
//!   Codex is upgraded new chats and woken ones start a server of the new binary, while the old
//!   server keeps its running chats until they go idle and then ends: no turn is cut.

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
/// A reload (`thread/resume`) answered slower than this, or with an error, trips the pool: later
/// chats keep their own resident app-server for [`TRIP_COOLDOWN`] and the reason is logged. A
/// shared server's resume is ~13 ms, so this is a sick server, not a busy one.
pub const SLOW_RESUME: Duration = Duration::from_secs(5);
/// How long a tripped pool stays off. `ACPMUX_CODEX_POOL=1` (profile or daemon env) ignores a trip.
pub const TRIP_COOLDOWN: Duration = Duration::from_secs(600);
/// A server with no loaded thread for this long ends.
pub const SERVER_IDLE: Duration = Duration::from_secs(180);
/// How long a pooled server keeps a thread no chat is subscribed to (Codex's default is 60 s).
pub const UNLOAD_DELAY: Duration = Duration::from_secs(5);
const UNLOAD_DELAY_KEY: &str = "thread_unload_delay_secs";
/// Another [`SERVER_IDLE`] in seconds, in the launch's env (a measurement's drain).
pub const SERVER_IDLE_ENV: &str = "ACPMUX_CODEX_POOL_SERVER_IDLE_SECS";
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
/// Chats per shared server; the next go to another server of the same launch.
pub const SHARD_CHATS: usize = 32;
/// Servers per launch; past them a chat runs its own app-server.
const MAX_SHARDS: usize = 64;
/// A server that ends on its own more than this many times in [`RESTART_WINDOW`] is not
/// started again by its keeper.
pub const RESTARTS: usize = 5;
const RESTART_WINDOW: Duration = Duration::from_secs(60);
/// How long a relay whose server ended tries to reach a new one.
const REJOIN_WAIT: Duration = Duration::from_secs(30);
/// How long a relay waits for the keeper's restart before it starts a keeper itself.
const RESTART_GRACE: Duration = Duration::from_secs(3);
/// The longest a relay waits for its handshake and resumes on a new server.
const RESUME_WAIT: Duration = Duration::from_secs(30);

#[path = "codex_pool_rejoin.rs"]
mod rejoin;
pub use rejoin::{INTERRUPTED, Rejoin, UNANSWERED};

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
    let Some(found) = resolve(program, path) else { return false };
    let modified = std::fs::metadata(&found).and_then(|m| m.modified()).ok();
    let key = (found.clone(), modified);
    let seen = SEEN.get_or_init(Default::default);
    if let Some(known) = seen.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return *known;
    }
    // The version first: an older `app-server` (before 0.131) has no `--help` and serves stdio
    // until the deadline.
    let answer = quick_output(&found, &["--version"]).is_some_and(|v| version_pools(&v))
        && quick_output(&found, &["app-server", "--help"]).is_some_and(|h| h.contains("unix://"));
    seen.lock().unwrap_or_else(|e| e.into_inner()).insert(key, answer);
    answer
}

/// The first Codex release whose shared app-server the pool can use: it serves `--listen
/// unix://` (0.131) and unloads a thread no connection subscribes to after
/// `thread_unload_delay_secs` (0.154). Before 0.154 an unsubscribed thread stays loaded until the
/// server ends, so idle chats would never give their memory back and a chat could not move to
/// another server (an upgrade's): such a Codex keeps an app-server per chat, as before.
pub const MIN_VERSION: (u64, u64, u64) = (0, 154, 0);

/// Whether `codex --version` output (`codex-cli 0.174.0`) names [`MIN_VERSION`] or later. A
/// version it cannot read (a development build's `0.0.0`, another program) does not pool.
pub fn version_pools(text: &str) -> bool {
    let Some(word) =
        text.split_whitespace().find(|w| w.chars().next().is_some_and(|c| c.is_ascii_digit()))
    else {
        return false;
    };
    let core = word.split(['-', '+']).next().unwrap_or_default();
    let mut parts = core.split('.').map(|p| p.parse::<u64>().ok());
    let (Some(Some(major)), Some(Some(minor)), patch) = (parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    let patch = patch.flatten().unwrap_or(0);
    (major, minor, patch) >= MIN_VERSION
}

/// [`serves_unix`] for the relay, kept per binary identity under the pool's folder so a wake
/// does not ask Codex again.
#[cfg(unix)]
fn pools(home: &Path, program: &str, binary: &str) -> bool {
    let digest = ring::digest::digest(&ring::digest::SHA256, binary.as_bytes());
    let name: String = digest.as_ref().iter().take(12).map(|b| format!("{b:02x}")).collect();
    let dir = socket_for(home, uid(), "x").parent().map(Path::to_path_buf);
    let kept = dir.as_ref().map(|d| d.join(format!("codex-{name}.pools")));
    if !binary.is_empty()
        && let Some(answer) = kept.as_ref().and_then(|k| std::fs::read_to_string(k).ok())
    {
        return answer.trim() == "1";
    }
    let answer = serves_unix(program, None);
    if !binary.is_empty()
        && let (Some(dir), Some(kept)) = (dir, kept)
        && private_dir(&dir).is_ok()
    {
        let _ = std::fs::write(kept, if answer { "1" } else { "0" });
    }
    answer
}

/// `program ARGS`'s standard output, when it ends within 3 s.
fn quick_output(program: &Path, args: &[&str]) -> Option<String> {
    let mut child = std::process::Command::new(program)
        .args(args)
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
    Some(text)
}

/// `program` on `path` (the launch's PATH, else this process's) when it names no folder.
fn resolve(program: &str, path: Option<&str>) -> Option<PathBuf> {
    if program.contains('/') {
        return Some(PathBuf::from(program));
    }
    path.map(str::to_owned)
        .or_else(|| std::env::var("PATH").ok())
        .unwrap_or_default()
        .split(':')
        .map(|dir| Path::new(dir).join(program))
        .find(|p| p.is_file())
}

/// The installed Codex binary's identity, part of the pool key: an upgrade puts a new file in
/// its place, so new and woken chats get a server of the new binary while the old one drains.
pub fn fingerprint(program: &str, path: Option<&str>) -> String {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        let Some(found) = resolve(program, path) else { return String::new() };
        let found = std::fs::canonicalize(&found).unwrap_or(found);
        if let Ok(m) = std::fs::metadata(&found) {
            return format!(
                "{}:{}:{}:{}:{}",
                found.display(),
                m.dev(),
                m.ino(),
                m.size(),
                m.mtime()
            );
        }
    }
    #[cfg(not(unix))]
    let _ = (program, path);
    String::new()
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
    digest.as_ref().iter().take(12).map(|b| format!("{b:02x}")).collect()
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
    /// When each pending `thread/resume` was sent, to time the reload.
    resumed_at: HashMap<String, std::time::Instant>,
}

/// The reason a reload counts as a failure: an error answer, or one slower than [`SLOW_RESUME`].
pub fn resume_trouble(elapsed: Duration, error: Option<&str>) -> Option<String> {
    match error {
        Some(e) => Some(format!("thread/resume failed: {e}")),
        None if elapsed > SLOW_RESUME => Some(format!(
            "thread/resume took {} ms (over {} ms)",
            elapsed.as_millis(),
            SLOW_RESUME.as_millis()
        )),
        None => None,
    }
}

fn trip_file(home: &Path) -> Option<PathBuf> {
    socket_for(home, uid(), "x").parent().map(|d| d.join("tripped"))
}

/// Turn the pool off for [`TRIP_COOLDOWN`]: chats that start later run their own app-server, which
/// stays resident as before. Logs why.
pub fn trip(home: &Path, reason: &str) {
    eprintln!(
        "acpmux codex-link: keeping Codex threads resident (own app-server per chat) for {}s: {reason}",
        TRIP_COOLDOWN.as_secs()
    );
    if let Some(f) = trip_file(home) {
        if let Some(dir) = f.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs());
        let _ = std::fs::write(f, format!("{now}\n{reason}\n"));
    }
}

/// The reason the pool is tripped now, if it is.
pub fn tripped(home: &Path, now_secs: u64) -> Option<String> {
    let text = std::fs::read_to_string(trip_file(home)?).ok()?;
    let mut lines = text.lines();
    let at: u64 = lines.next()?.trim().parse().ok()?;
    (now_secs.saturating_sub(at) < TRIP_COOLDOWN.as_secs())
        .then(|| lines.next().unwrap_or("unknown").to_owned())
}

/// Whether the profile's or the daemon's env forces the pool on (`ACPMUX_CODEX_POOL=1`).
fn forced_on(env: &BTreeMap<String, String>) -> bool {
    let on = |v: Option<&str>| v.is_some_and(|v| matches!(v.trim(), "1" | "true" | "on"));
    on(env.get(SWITCH_ENV).map(String::as_str)) || on(std::env::var(SWITCH_ENV).ok().as_deref())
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
            if method == "thread/resume" {
                self.resumed_at.insert(id_key(&id), std::time::Instant::now());
            }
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
                if let Some(at) = self.resumed_at.remove(&id_key(id)) {
                    let error = msg.pointer("/error/message").and_then(Value::as_str);
                    if let Some(why) = resume_trouble(at.elapsed(), error) {
                        trip(&crate::config::home(), &why);
                    }
                }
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
    let mut words =
        args.get(at..).unwrap_or_default().iter().map(|a| a.to_string_lossy().into_owned());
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
    let binary = fingerprint(&program, None);
    // The daemon pools only a Codex that can (`serves_unix`); a relay started another way, or
    // after Codex was replaced by an older one, asks too (once per binary: the answer is kept).
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let env: BTreeMap<String, String> = std::env::vars().collect();
    if !forced_on(&env)
        && let Some(why) = tripped(&crate::config::home(), now)
    {
        eprintln!("acpmux codex-link: pool tripped ({why}); running this chat's own app-server");
        return Err(exec_own(&program, &launch));
    }
    if !pools(&crate::config::home(), &program, &binary) {
        eprintln!(
            "acpmux codex-link: this Codex cannot serve the shared app-server (it needs {}.{}.{} or later); running this chat's own",
            MIN_VERSION.0, MIN_VERSION.1, MIN_VERSION.2
        );
        return Err(exec_own(&program, &launch));
    }
    // The binary's identity keys the server too (upgrades), not its env.
    let mut keyed = split.server.clone();
    keyed.insert("\0codex-binary".into(), binary);
    let key = key(uid(), &program, &launch, &keyed);
    let chat = ["ACPMUX_SESSION_ID", "CMUX_AGENT_SESSION"]
        .iter()
        .find_map(|n| split.thread.get(*n).or_else(|| split.server.get(*n)))
        .cloned();
    let seat = take_seat(&crate::config::home(), uid(), &key, chat.as_deref());
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let connected = match &seat {
        Ok(seat) => {
            runtime.block_on(connect_or_start(&seat.socket, &program, &launch, &split.server))
        }
        Err(e) => Err(anyhow!("{e:#}")),
    };
    match (connected, seat) {
        (Ok(ws), Ok(seat)) => {
            eprintln!("acpmux codex-link: shared Codex app-server {}", seat.name());
            let result = runtime.block_on(relay(ws, seat.socket.clone(), program, launch, split));
            drop(seat);
            // The stdin reader is a blocking read that never ends on its own.
            runtime.shutdown_timeout(Duration::from_millis(100));
            result
        }
        (Err(error), _) | (_, Err(error)) => {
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

/// A chat's place on one of its launch's servers: the socket, and the seat's lock, held for
/// the relay's life (an `exec` of the chat's own app-server closes it).
#[derive(Debug)]
pub struct Seat {
    pub socket: PathBuf,
    pub shard: usize,
    _lock: std::fs::File,
}

impl Seat {
    fn name(&self) -> String {
        self.socket.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default()
    }
}

/// The socket of a launch's server `shard`.
pub fn shard_socket(home: &Path, uid: u32, key: &str, shard: usize) -> PathBuf {
    socket_for(home, uid, &format!("{key}-{shard}"))
}

/// The file that remembers which server a chat was on, so it goes back there when it wakes.
fn chat_memo(dir: &Path, key: &str, chat: &str) -> PathBuf {
    let digest = ring::digest::digest(&ring::digest::SHA256, chat.as_bytes());
    let short: String = digest.as_ref().iter().take(8).map(|b| format!("{b:02x}")).collect();
    dir.join(format!("{key}.chat-{short}"))
}

#[cfg(unix)]
fn try_lock(path: &Path) -> Result<Option<std::fs::File>> {
    use std::os::fd::AsRawFd as _;
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path)
        .with_context(|| format!("open {}", path.display()))?;
    // SAFETY: a valid descriptor this function owns.
    let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0;
    Ok(locked.then_some(file))
}

/// A free seat on the launch's servers: the chat's last server first, then the first with
/// fewer than [`SHARD_CHATS`] chats.
#[cfg(unix)]
pub fn take_seat(home: &Path, uid: u32, key: &str, chat: Option<&str>) -> Result<Seat> {
    let first = shard_socket(home, uid, key, 0);
    let dir = first.parent().ok_or_else(|| anyhow!("socket has no folder"))?.to_owned();
    private_dir(&dir)?;
    let memo = chat.map(|c| chat_memo(&dir, key, c));
    let last = memo
        .as_ref()
        .and_then(|m| std::fs::read_to_string(m).ok())
        .and_then(|s| s.trim().parse::<usize>().ok())
        .filter(|s| *s < MAX_SHARDS);
    for shard in last.into_iter().chain((0..MAX_SHARDS).filter(|s| Some(*s) != last)) {
        for slot in 0..SHARD_CHATS {
            let path = dir.join(format!("{key}-{shard}.seat{slot}"));
            if let Some(lock) = try_lock(&path)? {
                if let Some(memo) = &memo
                    && last != Some(shard)
                {
                    let _ = std::fs::write(memo, shard.to_string());
                }
                let socket = shard_socket(home, uid, key, shard);
                return Ok(Seat { socket, shard, _lock: lock });
            }
        }
    }
    Err(anyhow!("all {MAX_SHARDS} shared Codex app-servers of this launch are full"))
}

#[cfg(not(unix))]
pub fn take_seat(_home: &Path, _uid: u32, _key: &str, _chat: Option<&str>) -> Result<Seat> {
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

/// Copy the chat's stdio to the shared server through [`Filter`] until the chat goes. When the
/// server goes, rejoin a new one ([`Rejoin`]); on the chat's end, unsubscribe its threads first.
#[cfg(unix)]
async fn relay(
    ws: Ws,
    socket: PathBuf,
    program: String,
    launch: Vec<String>,
    split: SplitEnv,
) -> Result<()> {
    use futures_util::{SinkExt as _, StreamExt as _};
    use tokio::io::AsyncBufReadExt as _;
    use tokio_tungstenite::tungstenite::Message;
    let mut ws = ws;
    let mut filter = Filter::default();
    let mut rejoin = Rejoin::default();
    let mut stdin = tokio::io::BufReader::with_capacity(1 << 16, tokio::io::stdin()).lines();
    let mut stdout = tokio::io::stdout();
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    // The chat's `initialize` and `initialized`, sent again to a new server.
    let mut handshake: Vec<Value> = Vec::new();
    let mut lost = false;
    loop {
        if lost {
            lost = false;
            let began = std::time::Instant::now();
            let resumes = rejoin.resumes(&filter.mine, &split.thread);
            let joined =
                rejoin_server(&socket, &program, &launch, &split.server, &handshake, &resumes)
                    .await;
            let (to_server, to_chat) = rejoin.server_ended(joined.is_ok());
            for msg in &to_chat {
                if let Some(id) = msg.get("id") {
                    filter.pending.remove(&id_key(id));
                }
            }
            if !write_lines(&mut stdout, to_chat).await {
                return Ok(());
            }
            let (next, backlog) = match joined {
                Ok(joined) => joined,
                Err(error) => {
                    // The hub resumes the chat on its next prompt, on a new server or its own.
                    eprintln!(
                        "acpmux codex-link: no shared Codex app-server to rejoin ({error:#}); ending"
                    );
                    return Ok(());
                }
            };
            ws = next;
            for msg in to_server {
                if ws.send(Message::Text(msg.to_string().into())).await.is_err() {
                    lost = true;
                }
            }
            eprintln!(
                "acpmux codex-link: rejoined the shared Codex app-server in {} ms ({} threads, {} turns retried, {} failed)",
                began.elapsed().as_millis(),
                filter.mine.len(),
                rejoin.retried,
                rejoin.failed
            );
            for text in backlog {
                let out = from_server(&text, &mut rejoin, &mut filter);
                if !write_lines(&mut stdout, out).await {
                    return Ok(());
                }
            }
            continue;
        }
        let busy_at = rejoin.next_due().map(tokio::time::Instant::from_std);
        tokio::select! {
            line = stdin.next_line() => {
                let Ok(Some(line)) = line else { break };
                let Ok(mut msg) = serde_json::from_str::<Value>(&line) else { continue };
                if matches!(msg.get("method").and_then(Value::as_str), Some("initialize" | "initialized")) {
                    handshake.push(msg.clone());
                }
                filter.from_client(&mut msg, &split.thread);
                rejoin.from_client(&mut msg);
                // A server that went is noticed on its next frame; the request is sent again or
                // answered there.
                if ws.send(Message::Text(msg.to_string().into())).await.is_err() {
                    lost = true;
                }
            }
            frame = ws.next() => {
                match frame {
                    Some(Ok(Message::Text(text))) => {
                        let out = from_server(&text, &mut rejoin, &mut filter);
                        if !write_lines(&mut stdout, out).await {
                            return Ok(());
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => lost = true,
                    Some(Ok(_)) => {}
                }
            }
            _ = tokio::time::sleep_until(busy_at.unwrap_or_else(tokio::time::Instant::now)), if busy_at.is_some() => {
                for msg in rejoin.due(std::time::Instant::now()) {
                    if ws.send(Message::Text(msg.to_string().into())).await.is_err() {
                        lost = true;
                    }
                }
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

/// A server line through [`Rejoin`] and [`Filter`]: the lines the chat gets.
#[cfg(unix)]
fn from_server(text: &str, rejoin: &mut Rejoin, filter: &mut Filter) -> Vec<Value> {
    let Ok(mut msg) = serde_json::from_str::<Value>(text) else { return Vec::new() };
    let mut besides = Vec::new();
    if !rejoin.from_server(&mut msg, &mut besides) {
        return besides;
    }
    let mut out = filter.from_server(msg);
    out.extend(besides);
    out
}

/// Write lines to the chat; false when it is gone.
#[cfg(unix)]
async fn write_lines(stdout: &mut tokio::io::Stdout, lines: Vec<Value>) -> bool {
    use tokio::io::AsyncWriteExt as _;
    if lines.is_empty() {
        return true;
    }
    for out in lines {
        let mut line = out.to_string();
        line.push('\n');
        if stdout.write_all(line.as_bytes()).await.is_err() {
            return false;
        }
    }
    stdout.flush().await.is_ok()
}

/// Reach the launch's server again after it went (the keeper restarts it; past
/// [`RESTART_GRACE`] start a keeper), initialize as the chat did and resume its threads. The
/// server's other lines meanwhile come back for the chat.
#[cfg(unix)]
async fn rejoin_server(
    socket: &Path,
    program: &str,
    launch: &[String],
    server_env: &BTreeMap<String, String>,
    handshake: &[Value],
    resumes: &[Value],
) -> Result<(Ws, Vec<String>)> {
    let began = tokio::time::Instant::now();
    let deadline = began + REJOIN_WAIT;
    let mut last = anyhow!("the shared Codex app-server did not come back");
    while tokio::time::Instant::now() < deadline {
        let reached = match connect(socket).await {
            Ok(ws) => Ok(ws),
            Err(e) if began.elapsed() < RESTART_GRACE => Err(e),
            Err(_) => connect_or_start(socket, program, launch, server_env).await,
        };
        match reached {
            Ok(ws) => match join(ws, handshake, resumes).await {
                Ok(joined) => return Ok(joined),
                Err(e) => last = e,
            },
            Err(e) => last = e,
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(last)
}

#[cfg(unix)]
async fn join(mut ws: Ws, handshake: &[Value], resumes: &[Value]) -> Result<(Ws, Vec<String>)> {
    use futures_util::SinkExt as _;
    use tokio_tungstenite::tungstenite::Message;
    let mut backlog = Vec::new();
    for (i, msg) in handshake.iter().enumerate() {
        let mut msg = msg.clone();
        let own = msg.get("id").is_some().then(|| format!("{OWN_ID}replay.{i}"));
        if let (Some(own), Some(fields)) = (&own, msg.as_object_mut()) {
            fields.insert("id".into(), Value::String(own.clone()));
        }
        ws.send(Message::Text(msg.to_string().into())).await?;
        if let Some(own) = own {
            answers(&mut ws, HashMap::from([(own, None)]), &mut backlog).await?;
        }
    }
    let mut waiting = HashMap::new();
    for msg in resumes {
        let id = msg.get("id").and_then(Value::as_str)
            .ok_or_else(|| anyhow!("internal resume has no request id"))?;
        let thread = msg.pointer("/params/threadId").and_then(Value::as_str)
            .ok_or_else(|| anyhow!("internal resume has no thread id"))?;
        if waiting.insert(id.to_owned(), Some(thread.to_owned())).is_some() {
            anyhow::bail!("duplicate internal resume request");
        }
        ws.send(Message::Text(msg.to_string().into())).await?;
    }
    answers(&mut ws, waiting, &mut backlog).await?;
    Ok((ws, backlog))
}

/// A reconnect succeeds only when every internal request succeeded, and every
/// resumed thread is the one the relay requested. Do not log the remote error
/// body: it may contain transcript or environment data.
#[cfg(unix)]
fn validate_rejoin_answer(msg: &Value, thread: Option<&str>) -> Result<()> {
    if msg.get("error").is_some() {
        let code = msg.pointer("/error/code").and_then(Value::as_i64);
        anyhow::bail!("internal Codex reconnect request refused (code {code:?})");
    }
    let result = msg.get("result").and_then(Value::as_object)
        .ok_or_else(|| anyhow!("internal Codex reconnect response has no result object"))?;
    if let Some(expected) = thread {
        let actual = result.get("thread").and_then(|t| t.get("id")).and_then(Value::as_str);
        if actual != Some(expected) {
            anyhow::bail!("internal Codex reconnect returned the wrong thread");
        }
    }
    Ok(())
}

/// Wait for successful answers to the relay's own requests; other lines go to `backlog`.
#[cfg(unix)]
async fn answers(
    ws: &mut Ws,
    mut waiting: HashMap<String, Option<String>>,
    backlog: &mut Vec<String>,
) -> Result<()> {
    use futures_util::StreamExt as _;
    use tokio_tungstenite::tungstenite::Message;
    tokio::time::timeout(RESUME_WAIT, async {
        while !waiting.is_empty() {
            match ws.next().await {
                Some(Ok(Message::Text(text))) => {
                    let msg: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
                    let expected = if msg.get("method").is_none() {
                        msg.get("id").and_then(Value::as_str).and_then(|id| waiting.remove(id))
                    } else {
                        None
                    };
                    if let Some(thread) = expected {
                        validate_rejoin_answer(&msg, thread.as_deref())?;
                    } else {
                        backlog.push(text.to_string());
                    }
                }
                Some(Ok(_)) => {}
                _ => anyhow::bail!("the new server closed the connection"),
            }
        }
        Ok(())
    })
    .await
    .map_err(|_| anyhow!("the new server did not answer within {}s", RESUME_WAIT.as_secs()))?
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

/// Run the shared server on `socket` until it has had no loaded thread for [`SERVER_IDLE`] or
/// the keeper is told to end; start it again at once when it ends on its own, up to
/// [`RESTARTS`] times in [`RESTART_WINDOW`].
#[cfg(unix)]
async fn serve(socket: &Path, program: &str, launch: &[String]) -> Result<()> {
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut ends: std::collections::VecDeque<tokio::time::Instant> = Default::default();
    let mut idle = Duration::ZERO;
    let server_idle = std::env::var(SERVER_IDLE_ENV)
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .map_or(SERVER_IDLE, Duration::from_secs);
    let watch = WATCH_EVERY.min(server_idle).max(Duration::from_secs(1));
    loop {
        // Codex listens on a fresh path; a crashed one leaves its socket file behind.
        let _ = std::fs::remove_file(socket);
        let mut cmd = tokio::process::Command::new(program);
        cmd.args(launch);
        if !launch.iter().any(|a| a.contains(UNLOAD_DELAY_KEY)) {
            // An unsubscribed thread is let go of soon, so another server (an upgrade's, another
            // shard's) can take it when the chat wakes.
            cmd.arg("-c").arg(format!("{UNLOAD_DELAY_KEY}={}", UNLOAD_DELAY.as_secs()));
        }
        let mut child = cmd
            .arg("--listen")
            .arg(format!("unix://{}", socket.display()))
            .stdin(std::process::Stdio::null())
            // A group of its own: npm's `codex` is a node launcher with the native server as its
            // child, and a launcher killed outright leaves that child holding the threads.
            .process_group(0)
            .kill_on_drop(true)
            .spawn()
            .with_context(|| format!("start {program}"))?;
        let group = child.id();
        eprintln!("acpmux codex-pool-serve: {} pid {:?}", socket.display(), child.id());
        let mut tick = tokio::time::interval(watch);
        tick.tick().await;
        let stop = loop {
            tokio::select! {
                status = child.wait() => {
                    let now = tokio::time::Instant::now();
                    ends.push_back(now);
                    while ends.front().is_some_and(|t| now.duration_since(*t) > RESTART_WINDOW) {
                        ends.pop_front();
                    }
                    eprintln!("acpmux codex-pool-serve: app-server ended: {status:?}; {} in the last {}s",
                              ends.len(), RESTART_WINDOW.as_secs());
                    // What is left of it (the native server under a killed launcher) goes too,
                    // so the next one holds every thread.
                    signal_group(group, libc::SIGKILL);
                    break ends.len() > RESTARTS;
                }
                _ = term.recv() => {
                    end_server(&mut child, group).await;
                    return Ok(());
                }
                _ = tick.tick() => {
                    match loaded_threads(socket).await {
                        Ok(0) => idle += watch,
                        Ok(_) => idle = Duration::ZERO,
                        // Not answering yet (starting) or busy: no change.
                        Err(_) => {}
                    }
                    if idle >= server_idle {
                        eprintln!("acpmux codex-pool-serve: no loaded thread for {}s; ending", idle.as_secs());
                        end_server(&mut child, group).await;
                        forget_chats(socket);
                        return Ok(());
                    }
                }
            }
        };
        if stop {
            eprintln!(
                "acpmux codex-pool-serve: not restarting; the next chat starts a new server or its own"
            );
            return Ok(());
        }
    }
}

/// End the server as Codex ends on its own (SIGTERM: it finishes what it writes), then kill it.
#[cfg(unix)]
async fn end_server(child: &mut tokio::process::Child, group: Option<u32>) {
    signal_group(group, libc::SIGTERM);
    if tokio::time::timeout(Duration::from_secs(10), child.wait()).await.is_err() {
        let _ = child.kill().await;
    }
    signal_group(group, libc::SIGKILL);
}

/// Send `signal` to the server's process group (its id is the server's pid).
#[cfg(unix)]
fn signal_group(group: Option<u32>, signal: libc::c_int) {
    let Some(group) = group.and_then(|g| libc::pid_t::try_from(g).ok()) else { return };
    // SAFETY: the group the keeper made for its server; no other process joins it.
    unsafe { libc::killpg(group, signal) };
}

/// A server that ended idle holds no chat's thread: forget which chats were on it.
#[cfg(unix)]
fn forget_chats(socket: &Path) {
    let (Some(dir), Some(stem)) = (socket.parent(), socket.file_stem().and_then(|s| s.to_str()))
    else {
        return;
    };
    let Some((key, shard)) = stem.rsplit_once('-') else { return };
    let prefix = format!("{key}.chat-");
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_str().is_some_and(|n| n.starts_with(&prefix))
            && std::fs::read_to_string(entry.path()).is_ok_and(|s| s.trim() == shard)
        {
            let _ = std::fs::remove_file(entry.path());
        }
    }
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
