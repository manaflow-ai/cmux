//! Each chat's `cmux` MCP server, served by the daemon over loopback HTTP, not a stdio child
//! per harness: 186 processes on Leo's NIGHTLY (2026-11-17, 15 chats, most idle for days). Leo,
//! 2026-11-16: "Agents stay alive if they need to. Idle ones can obviously die".
//!
//! A harness gets `{"type": "http", "url": "http://127.0.0.1:PORT/mcp/<session>"}` and a bearer
//! token ([`register`], `agent_tools::AgentTools::via_gateway`). The daemon starts the chat's
//! `cmux mcp serve` on first request (the stdio launch's command, env, folder), relays by id,
//! stops it after [`IDLE_STOP`] idle, and replays `initialize` on restart. Nothing runs under
//! a harness (cmux#28933's class).
//!
//! Token: HMAC-SHA256 of the session id under a key kept with the port in `run/mcp-gateway.json`
//! (0600); launches in `run/mcp/<session>.gateway.json` (0600), so the next daemon keeps adopted
//! harnesses' tools. It waits [`HANDOVER_WAIT`] for the kept port ([`bind_kept`]); if moved, it
//! binds the old one too once free (`earlier`, [`bind_at`]).
//!
//! acpmux's tool servers (`tools_mcp.rs` `SERVERS`) run in-process at `/mcp/<session>/tools`
//! ([`tools_endpoint`]) in a [`crate::tool_env`] scope with the chat's `tools-mcp` env and
//! token. Without the `cmux` server each is an HTTP entry at `/mcp/<session>/tools/<server>`
//! ([`Gateway::server_endpoint`]), not five stdio processes per chat (2026-11-21).
//!
//! Only loopback, a `Host` naming this listener, no `Origin`, these routes, that session's token.

use anyhow::{Context as _, Result, anyhow};
use cmux_process::{Child, Command};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::ChildStdin;
use tokio::sync::{oneshot, watch};

/// Idle time before a chat's server stops; matches `upstream::IDLE_STOP`.
pub const IDLE_STOP: Duration = Duration::from_secs(10 * 60);
/// `0`: `cmux` as a stdio child.
pub const OFF_ENV: &str = "ACPMUX_MCP_GATEWAY";
/// How often the idle servers are looked for.
const REAP_EVERY: Duration = Duration::from_secs(30);
/// A started server's replayed `initialize`.
const START_TIMEOUT: Duration = Duration::from_secs(20);
/// Exit grace after stdin closes.
const STOP_GRACE: Duration = Duration::from_secs(3);
/// Wait for the old daemon to free the kept port ([`bind_kept`]).
pub const HANDOVER_WAIT: Duration = Duration::from_secs(10);
/// How often [`bind_kept`] tries the kept port again.
const BIND_RETRY_EVERY: Duration = Duration::from_millis(100);
/// Earlier ports `run/mcp-gateway.json` keeps: chats dial theirs for life; on 2026-11-22
/// one home's configs named 20 ports, and 8 refused the oldest.
const PORTS_REMEMBERED: usize = 24;
/// Derived ports: IANA dynamic range, never a service's.
const DERIVED_PORT_BASE: u16 = 49_152;
#[cfg(test)]
const DERIVED_PORT_SPAN: u16 = 8_192;
/// `DERIVED_PORT_SPAN - 1`: masking can't panic or divide by zero.
/// `the_derived_port_mask_is_the_span` checks it.
const DERIVED_PORT_MASK: u64 = 8_191;
/// Ports tried upward, then any free one.
const DERIVED_PORT_TRIES: u16 = 16;
const MAX_HEAD: usize = 64 * 1024;
const MAX_BODY: usize = 32 * 1024 * 1024;
/// Id of the replayed `initialize`.
const REPLAY_ID: &str = "acpmux-gateway-initialize";
/// [`Gateway::prestart`]'s `tools/list` id.
const PRESTART_ID: &str = "acpmux-gateway-prestart";
/// `0` disables [`Gateway::prestart`].
pub const PRESTART_ENV: &str = "ACPMUX_MCP_GATEWAY_PRESTART";

// test-hook-allow: no hook; set once by the daemon
static GATEWAY: OnceLock<Arc<Gateway>> = OnceLock::new();

/// Where a harness reaches its chat's `cmux` server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub url: String,
    /// The `Authorization` header's value.
    pub authorization: String,
}

/// How a chat's server starts: what its stdio launch would have been.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Launch {
    pub command: PathBuf,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<PathBuf>,
}

/// Launch plus last `initialize` params.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Kept {
    launch: Launch,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    initialize: Option<Value>,
    /// Server's start answers ([`Answers`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    answers: Option<Answers>,
}

/// The server's last `initialize` and `tools/list` answers for this launch and [`stamp`].
/// Every harness start (new chat, wake) asks both first, which kept a server up for
/// [`IDLE_STOP`] though most call no cmux tool. Answered here; a call starts the server
/// with `initialize` replayed. A wake's list, and so the prompt cache, stays the same.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
struct Answers {
    /// Binary [`stamp`]: updates re-ask.
    stamp: String,
    /// `initialize`'s params and the server's result.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    initialize: Option<(Value, Value)>,
    /// `tools/list`'s params and the server's result.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    list: Option<(Value, Value)>,
}

/// Binary size and mtime (an update differs); a `PATH` command: its name.
fn stamp(launch: &Launch) -> String {
    let at = std::fs::metadata(&launch.command).ok();
    let modified = at
        .as_ref()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos());
    format!("{}:{}:{modified}", launch.command.display(), at.map_or(0, |m| m.len()))
}

/// The methods a kept answer may stand in for.
fn answered_from_kept(method: &str) -> bool {
    matches!(method, "initialize" | "tools/list")
}

/// `run/mcp-gateway.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Listener {
    port: u16,
    key: String,
    /// Ports earlier runs advertised, newest first; old configs name them ([`bind_at`]).
    /// Since 2026-11-22.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    earlier: Vec<u16>,
    /// `port`'s daemon: wait only while it runs here ([`may_hand_over`]); none (pre-2026-11-23): wait.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    holder: Option<Holder>,
}

/// The process that holds a gateway's port, as `run/mcp-gateway.json` names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Holder {
    pid: u32,
    /// Start time: tells pid reuse apart.
    started_ms: u64,
    /// Its acpmux home: a copied home carries a record whose port the original holds.
    home: PathBuf,
}

impl Holder {
    fn of_self(home: &Path) -> Option<Self> {
        let pid = std::process::id();
        let started_ms = started_ms(pid)?;
        Some(Self { pid, started_ms, home: home.to_owned() })
    }
}

/// When `pid` started (Unix only); without it no holder, so successors wait for the port.
#[cfg(unix)]
fn started_ms(pid: u32) -> Option<u64> {
    cmux_tui_platform::process_identity::started_ms(pid)
}

#[cfg(not(unix))]
fn started_ms(_pid: u32) -> Option<u64> {
    None
}

/// Whether the replaced daemon may still free the taken port: its holder runs in this home,
/// or none is named. Waiting [`HANDOVER_WAIT`] on others missed `daemon::START_BUDGET`
/// (clone-own-identity of own-machines-e2e, red 2026-11-22, on a copied home).
fn may_hand_over(kept: &Listener, home: &Path) -> bool {
    let Some(holder) = kept.holder.as_ref() else { return true };
    let same_home = holder.home == home
        || std::fs::canonicalize(&holder.home)
            .is_ok_and(|held| std::fs::canonicalize(home).is_ok_and(|here| held == here));
    same_home && started_ms(holder.pid) == Some(holder.started_ms)
}

pub struct Gateway {
    port: u16,
    /// Earlier ports also served, as `port`.
    recovered: Vec<u16>,
    key: Vec<u8>,
    home: PathBuf,
    /// The daemon socket the tool servers' calls go to.
    socket: PathBuf,
    idle: Duration,
    /// Every task of the gateway and its servers' readers.
    scope: Arc<cmux_scope::Scope>,
    chats: Mutex<HashMap<String, Arc<Chat>>>,
    /// Looks for idle servers made ([`reap`]); tests read it.
    reap_passes: AtomicUsize,
    /// A chat had a request: [`reap`] looks again while it may hold a server.
    used: Arc<tokio::sync::Notify>,
    /// Every chat's start answers by launch shape ([`Shared`]).
    shared: Arc<Shared>,
}

/// Start answers ([`Answers`]) by launch shape (minus session id, [`Chat::shape`]). A new
/// chat's first asks spawned its server though few use cmux tools early; a same-shape chat
/// answered within [`SHARED_FOR`] answers instead. In memory only.
#[derive(Default)]
struct Shared {
    by_shape: Mutex<HashMap<String, (Instant, Answers)>>,
}

/// Shared answers ([`Shared`]) stand this long: a list can change with no new launch
/// (an added connection). The idle window: a burst shares one start.
const SHARED_FOR: Duration = IDLE_STOP;

/// Session id mark in shapes and answers.
const SESSION_MARK: &str = "\u{1}session\u{1}";

/// Token mark in shapes, never answers.
const TOKEN_MARK: &str = "\u{1}token\u{1}";

/// A chat's own secrets in its launch: its token and its upstreams' (`CMUX_MCP_UPSTREAMS`'
/// `ACPMUX_SESSION_TOKEN`, `Authorization`). Kept in, 40 new chats had 40 shapes
/// (2026-11-28), each starting `cmux mcp serve`; Codex and OpenCode waited 140-900 ms
/// (cmux#65869).
///
/// Only headers of HTTP upstreams at `/mcp/<session>/` count: a person's own account stays,
/// so two accounts never share a list.
fn launch_secrets(launch: &Launch, session: &str) -> Vec<String> {
    fn walk(value: &Value, own_path: &str, at_gateway: bool, out: &mut Vec<String>) {
        match value {
            Value::Object(fields) => {
                // An HTTP upstream at this chat's gateway endpoint: its headers are the chat's.
                let at_gateway = at_gateway
                    || fields
                        .get("url")
                        .and_then(Value::as_str)
                        .is_some_and(|url| !own_path.is_empty() && url.contains(own_path));
                for (key, value) in fields {
                    let secret = key == "ACPMUX_SESSION_TOKEN"
                        || (at_gateway && key.eq_ignore_ascii_case("authorization"));
                    match value {
                        Value::String(text) if secret => out.push(text.clone()),
                        other => walk(other, own_path, at_gateway, out),
                    }
                }
            }
            Value::Array(items) => {
                items.iter().for_each(|item| walk(item, own_path, at_gateway, out));
            }
            _ => {}
        }
    }
    let own_path = if session.is_empty() { String::new() } else { format!("/mcp/{session}/") };
    let mut secrets = Vec::new();
    for (key, value) in &launch.env {
        if key == "ACPMUX_SESSION_TOKEN" {
            secrets.push(value.clone());
        } else if key == crate::agent_tools::UPSTREAMS_ENV
            && let Ok(specs) = serde_json::from_str::<Value>(value)
        {
            walk(&specs, &own_path, false, &mut secrets);
        }
    }
    // A header names its scheme (`Bearer <token>`): the token is the secret.
    let mut secrets: Vec<String> = secrets
        .into_iter()
        .map(|s| s.rsplit(' ').next().unwrap_or_default().to_owned())
        .filter(|s| s.len() >= 8)
        .collect();
    secrets.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
    secrets.dedup();
    secrets
}

/// `value` with every `from` in its strings replaced by `to`.
fn swap_strings(value: &Value, from: &str, to: &str) -> Value {
    match value {
        Value::String(s) if s.contains(from) => Value::String(s.replace(from, to)),
        Value::Array(items) => {
            Value::Array(items.iter().map(|v| swap_strings(v, from, to)).collect())
        }
        Value::Object(fields) => Value::Object(
            fields.iter().map(|(k, v)| (k.clone(), swap_strings(v, from, to))).collect(),
        ),
        other => other.clone(),
    }
}

struct Chat {
    id: String,
    /// Its kept launch file.
    file: PathBuf,
    scope: Arc<cmux_scope::Scope>,
    kept: Mutex<Kept>,
    server: tokio::sync::Mutex<Option<Arc<Server>>>,
    /// Its tool servers' daemon connection, made by their first call.
    tools_daemon: Arc<crate::tools_mcp::Daemon>,
    /// Tool servers, with their launch.
    tools: Mutex<Option<(Launch, Arc<Vec<crate::tools_mcp::Served>>)>>,
    last: Mutex<Instant>,
    /// [`Chat::last`] as of [`reap`]'s release; equal: nothing held.
    reaped: Mutex<Instant>,
    /// The gateway's [`Gateway::used`].
    used: Arc<tokio::sync::Notify>,
    inflight: AtomicUsize,
    /// The gateway's start answers by launch shape.
    shared: Arc<Shared>,
    /// Bumped on list-changed; stale lists die ([`Chat::forget_list`]).
    list_gen: AtomicU64,
}

/// What a server's reader calls when the server says its tool list changed.
type ListChanged = Arc<dyn Fn() + Send + Sync>;

/// Set on the gateway's `cmux mcp serve`: no notice reaches the client, so no stored-list
/// answers (`cli/mcp/exec_listing.rs`); the gateway caches instead.
pub const NO_CLIENT_NOTICES_ENV: &str = "CMUX_MCP_NO_CLIENT_NOTICES";

/// One running `cmux mcp serve`.
struct Server {
    child: Mutex<Option<Child>>,
    stdin: tokio::sync::Mutex<Option<ChildStdin>>,
    waiting: Arc<Mutex<HashMap<String, Waiter>>>,
    alive: Arc<AtomicBool>,
}

struct Waiter {
    reply: oneshot::Sender<Value>,
    /// `_meta.progressToken` of the request.
    token: Option<Value>,
    progress: Option<ProgressTx>,
}

/// Coalescing slot: newest `notifications/progress` and count (RFD 0124 R4). The newest
/// supersedes older ones, so a slow SSE reader can't pile up notes.
type ProgressTx = watch::Sender<(u64, Option<Value>)>;

/// Progress notes superseded unread.
static PROGRESS_COALESCED: AtomicU64 = AtomicU64::new(0);

#[cfg(test)]
fn progress_coalesced() -> u64 {
    PROGRESS_COALESCED.load(Ordering::Relaxed)
}

/// The newest note in `rx` past the `seen`th, counting the ones it replaced.
fn newest_progress(
    rx: &mut watch::Receiver<(u64, Option<Value>)>,
    seen: &mut u64,
) -> Option<Value> {
    let newest = rx.borrow_and_update();
    let (count, note) = &*newest;
    if *count <= *seen {
        return None;
    }
    PROGRESS_COALESCED.fetch_add(*count - *seen - 1, Ordering::Relaxed);
    *seen = *count;
    note.clone()
}

/// Puts `note` in the slot, over any note not yet read.
fn post_progress(progress: &ProgressTx, note: Value) {
    progress.send_modify(|(count, slot)| {
        *count += 1;
        *slot = Some(note);
    });
}

/// The daemon's gateway, once [`start`] bound it.
pub fn current() -> Option<Arc<Gateway>> {
    GATEWAY.get().cloned()
}

/// Gateway, unless [`OFF_ENV`] is `0`.
pub fn active() -> Option<Arc<Gateway>> {
    if std::env::var(OFF_ENV).is_ok_and(|v| v.trim() == "0") {
        return None;
    }
    current()
}

/// Keeps the launch; `None` without a gateway (stdio then). A changed launch stops
/// the server.
pub fn register(session: &str, launch: Launch) -> Option<Endpoint> {
    active()?.register(session, launch)
}

/// Harness hibernated (`hub/idle.rs`): stop its server now, not at [`IDLE_STOP`]; kept
/// answers serve the wake ([`Answers`]).
pub fn hibernated(session: &str) {
    if let Some(gateway) = current() {
        gateway.stop_chat(session);
    }
}

/// The chat ended: its server stops and its launch file goes.
pub fn forget(home: &Path, session: &str) {
    forget_on(current().as_deref(), home, session);
}

/// [`forget`] on `gateway`.
fn forget_on(gateway: Option<&Gateway>, home: &Path, session: &str) {
    let _ = crate::home_fs::remove_file(launch_path(home, session));
    // End the worker's Computer Use session.
    crate::computer_use::served::end(session);
    #[cfg(unix)]
    crate::mcp_pool::hub::forget(session);
    if let Some(gateway) = gateway {
        gateway.forget_chat(session);
    }
}

/// A pooled session ended (`hub/pool`: discarded, expired, daemon stop). Its harness may have
/// started the chat's `cmux` server, but pooled sessions never reach [`forget`], so servers
/// lingered until [`IDLE_STOP`]: hundreds of spares left gigabytes of `cmux mcp serve`.
/// Unclaimed: drop server, launch file and MCP config. Claimed (the chat now uses this id,
/// `hub/pool`'s `take`): stop only the server, as [`hibernated`].
pub fn pooled_ended(home: &Path, session: &str, claimed: bool) {
    pooled_ended_on(current().as_deref(), home, session, claimed);
}

/// [`pooled_ended`] on `gateway`.
fn pooled_ended_on(gateway: Option<&Gateway>, home: &Path, session: &str, claimed: bool) {
    if claimed {
        if let Some(gateway) = gateway {
            gateway.stop_chat(session);
        }
        return;
    }
    let config = crate::agent_tools::mcp_config_path(home, session);
    let _ = crate::home_fs::remove_file(crate::bg_hook::denied_path(&config));
    let _ = crate::home_fs::remove_file(config);
    forget_on(gateway, home, session);
}

/// Binds the gateway ([`bind`]) for sessions; called before any starts. On failure, logs
/// and harnesses keep stdio.
pub async fn start(home: &Path) {
    match bind(home, IDLE_STOP, REAP_EVERY).await {
        Ok(gateway) => {
            match gateway.recovered_ports() {
                [] => tracing::info!("mcp gateway on 127.0.0.1:{}", gateway.port),
                ports => tracing::info!(
                    "mcp gateway on 127.0.0.1:{}, and on {ports:?} for the chats configured there \
                     before a restart moved it",
                    gateway.port
                ),
            }
            let _ = GATEWAY.set(gateway);
        }
        Err(e) => {
            tracing::warn!("mcp gateway not started; chats keep their own cmux MCP server: {e:#}");
        }
    }
}

/// Binds (kept port if free) and serves; reaps `idle` servers every `reap_every`.
pub async fn bind(home: &Path, idle: Duration, reap_every: Duration) -> Result<Arc<Gateway>> {
    bind_at(home, crate::config::socket_path(), idle, reap_every, HANDOVER_WAIT).await
}

/// [`bind`] with daemon `socket`, `handover` wait.
pub async fn bind_at(
    home: &Path,
    socket: PathBuf,
    idle: Duration,
    reap_every: Duration,
    handover: Duration,
) -> Result<Arc<Gateway>> {
    let path = home.join("run").join("mcp-gateway.json");
    let kept: Option<Listener> =
        std::fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok());
    let key = match kept.as_ref().map(|k| decode_hex(&k.key)) {
        Some(Some(key)) if key.len() == 32 => key,
        _ => {
            let mut key = vec![0u8; 32];
            getrandom::fill(&mut key).map_err(|e| anyhow!("the OS random generator: {e}"))?;
            key
        }
    };
    let mut earlier: Vec<u16> = kept.as_ref().map(|k| k.earlier.clone()).unwrap_or_default();
    // A port held by anything but the daemon this one replaces is not waited for.
    let handover = match kept.as_ref() {
        Some(kept) if !may_hand_over(kept, home) => Duration::ZERO,
        _ => handover,
    };
    let listener = match kept.as_ref().map(|k| k.port).filter(|p| *p != 0) {
        Some(port) => match bind_kept(port, handover).await {
            Ok(l) => l,
            Err(e) => {
                // New chats get a free port; `earlier` keeps the old one for its harnesses.
                tracing::warn!(
                    "mcp gateway: port {port} is still taken after {handover:?} ({e}); taking a \
                     free one and keeping {port} in run/mcp-gateway.json"
                );
                earlier.insert(0, port);
                bind_derived(home).await?
            }
        },
        None => bind_derived(home).await?,
    };
    let port = listener.local_addr()?.port();
    // The record may be stale or lost; written configs are what harnesses dial. Use both.
    earlier.extend(ports_chats_are_configured_at(home));
    let mut seen = std::collections::HashSet::new();
    earlier.retain(|p| *p != 0 && *p != port && seen.insert(*p));
    earlier.truncate(PORTS_REMEMBERED);
    // Serve each now-free earlier port too.
    let mut recovered = Vec::new();
    let mut listeners = vec![listener];
    for earlier in &earlier {
        match TcpListener::bind(("127.0.0.1", *earlier)).await {
            Ok(l) => {
                recovered.push(*earlier);
                listeners.push(l);
            }
            Err(e) => tracing::debug!("mcp gateway: earlier port {earlier} is not free ({e})"),
        }
    }
    let record = Listener { port, key: encode_hex(&key), earlier, holder: Holder::of_self(home) };
    crate::agent_tools::write_private(&path, &serde_json::to_vec(&record)?)
        .context("mcp gateway: keeping the port and key")?;
    let gateway = Arc::new(Gateway {
        port,
        recovered,
        key,
        home: home.to_owned(),
        socket,
        idle,
        scope: Arc::new(cmux_scope::Scope::new("mcp gateway")),
        chats: Mutex::new(HashMap::new()),
        reap_passes: AtomicUsize::new(0),
        used: Arc::new(tokio::sync::Notify::new()),
        shared: Arc::default(),
    });
    for listener in listeners {
        gateway.scope.spawn_named("mcp gateway listener", serve(gateway.clone(), listener));
    }
    gateway.scope.spawn_named("mcp gateway idle stop", reap(gateway.clone(), reap_every));
    Ok(gateway)
}

/// Ports in this home's `--mcp-config` files (`run/mcp/<session>.json`), newest first. A
/// harness dials only its launch url, so this is ground truth; `run/mcp-gateway.json` may
/// be lost.
fn ports_chats_are_configured_at(home: &Path) -> Vec<u16> {
    let Ok(entries) = std::fs::read_dir(home.join("run").join("mcp")) else {
        return Vec::new();
    };
    let mut found: Vec<(std::time::SystemTime, u16)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        // `<session>.gateway.json` is the kept launch, which names no url.
        if !name.ends_with(".json") || name.ends_with(".gateway.json") {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(entry.path()) else { continue };
        let when = entry
            .metadata()
            .and_then(|m| m.modified())
            .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
        for port in configured_ports(&text) {
            found.push((when, port));
        }
    }
    // Newest first: likeliest still live.
    found.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut seen = std::collections::HashSet::new();
    found.into_iter().map(|(_, port)| port).filter(|p| seen.insert(*p)).collect()
}

/// Every loopback gateway port named in one config's text.
fn configured_ports(text: &str) -> Vec<u16> {
    const MARK: &str = "http://127.0.0.1:";
    text.split(MARK)
        .skip(1)
        .filter_map(|rest| {
            let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
            // Only our `/mcp/` routes. `strip_prefix` avoids proving a char boundary.
            if !rest.strip_prefix(digits.as_str())?.starts_with("/mcp/") {
                return None;
            }
            digits.parse().ok()
        })
        .collect()
}

/// Home-derived port, probing up: with no kept port (lost record, reinstall) it lands
/// where the predecessor did, as live chats expect.
async fn bind_derived(home: &Path) -> std::io::Result<TcpListener> {
    let first = derived_port(home);
    for step in 0..DERIVED_PORT_TRIES {
        let within_span = (u64::from(first.saturating_sub(DERIVED_PORT_BASE))
            .saturating_add(u64::from(step)))
            & DERIVED_PORT_MASK;
        let port = DERIVED_PORT_BASE.saturating_add(u16::try_from(within_span).unwrap_or(0));
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => return Ok(listener),
            Err(e) => tracing::debug!("mcp gateway: derived port {port} is taken ({e})"),
        }
    }
    TcpListener::bind(("127.0.0.1", 0)).await
}

/// `DERIVED_PORT_BASE + FNV-1a(home) & DERIVED_PORT_MASK`; hand-written, as `DefaultHasher`
/// may change across app updates.
pub(crate) fn derived_port(home: &Path) -> u16 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in home.as_os_str().as_encoded_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100_0000_01b3);
    }
    // Masked, so nothing overflows: base + mask is 57343.
    DERIVED_PORT_BASE.saturating_add(u16::try_from(hash & DERIVED_PORT_MASK).unwrap_or(0))
}

/// Binds the kept port, retrying until `wait`: a successor starts while its predecessor holds
/// it a second more (`daemon.stops.json` handover). Taking a free port at once stranded live
/// harnesses (2026-11-22: eight restarts, eight ports, `ECONNREFUSED`).
async fn bind_kept(port: u16, wait: Duration) -> std::io::Result<TcpListener> {
    let deadline = Instant::now() + wait;
    loop {
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => return Ok(listener),
            Err(e) => {
                if Instant::now() >= deadline {
                    return Err(e);
                }
                tokio::time::sleep(BIND_RETRY_EVERY).await;
            }
        }
    }
}

/// The config with gateway servers shown as their stdio launches, for `bg_hook::route`.
pub fn stdio_view(home: &Path, session: &str, mut config: Value) -> Value {
    let Some(servers) = config.get_mut("mcpServers").and_then(Value::as_object_mut) else {
        return config;
    };
    let kept = || -> Option<Kept> {
        serde_json::from_slice(&std::fs::read(launch_path(home, session)).ok()?).ok()
    };
    // Only our entry; other HTTP is the user's.
    let Some(listener) = std::fs::read(home.join("run").join("mcp-gateway.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Listener>(&b).ok())
    else {
        return config;
    };
    // Current and earlier ports: old configs name those.
    let ours: Vec<String> = std::iter::once(listener.port)
        .chain(listener.earlier.iter().copied())
        .map(|port| format!("http://127.0.0.1:{port}/mcp/{session}"))
        .collect();
    for server in servers.values_mut() {
        if server.get("type").and_then(Value::as_str) != Some("http")
            || !server
                .get("url")
                .and_then(Value::as_str)
                .is_some_and(|url| ours.iter().any(|ours| ours == url))
        {
            continue;
        }
        if let Some(kept) = kept() {
            let env: serde_json::Map<String, Value> =
                kept.launch.env.into_iter().map(|(k, v)| (k, Value::String(v))).collect();
            *server = json!({"type": "stdio", "command": kept.launch.command, "args": kept.launch.args, "env": env});
        }
    }
    config
}

/// `run/mcp/<session>.gateway.json`.
pub fn launch_path(home: &Path, session: &str) -> PathBuf {
    let config = crate::agent_tools::mcp_config_path(home, session);
    config.with_extension("gateway.json")
}

impl Gateway {
    pub fn port(&self) -> u16 {
        self.port
    }

    /// Earlier ports also served, for pre-restart harnesses.
    pub fn recovered_ports(&self) -> &[u16] {
        &self.recovered
    }

    /// Every port it serves: `port` first, then the earlier ones it took back.
    fn ports(&self) -> impl Iterator<Item = u16> + '_ {
        std::iter::once(self.port).chain(self.recovered.iter().copied())
    }

    pub fn endpoint(&self, session: &str) -> Endpoint {
        Endpoint {
            url: format!("http://127.0.0.1:{}/mcp/{session}", self.port),
            authorization: format!("Bearer {}", self.token(session)),
        }
    }

    /// `/tools` endpoint for the chat's `cmux mcp serve`.
    pub fn tools_endpoint(&self, session: &str) -> Endpoint {
        let Endpoint { url, authorization } = self.endpoint(session);
        Endpoint { url: format!("{url}/tools"), authorization }
    }

    /// Endpoint for acpmux server `name` as its own harness entry (no `cmux` front).
    pub fn server_endpoint(&self, session: &str, name: &str) -> Endpoint {
        let Endpoint { url, authorization } = self.tools_endpoint(session);
        Endpoint { url: format!("{url}/{name}"), authorization }
    }

    /// [`register`] on this gateway.
    pub fn register(&self, session: &str, launch: Launch) -> Option<Endpoint> {
        self.keep(session, launch)
            .map_err(|e| tracing::warn!("mcp gateway: {session}: {e:#}"))
            .ok()?;
        self.prestart(session);
        Some(self.endpoint(session))
    }

    /// A new chat with no kept or shared answer: its first `tools/list` starts `cmux mcp serve`,
    /// which starts its other servers (hosted: a platform round trip) and asks the app for
    /// actions. Claude Code's `system/init` waits on every server's `tools/list`: most of 1.6 s
    /// on a fresh Cloud VM. So list once during harness boot; not kept (replayed `initialize`).
    /// Chats with kept answers start nothing.
    fn prestart(&self, session: &str) {
        if std::env::var(PRESTART_ENV).is_ok_and(|v| v.trim() == "0")
            || tokio::runtime::Handle::try_current().is_err()
        {
            return;
        }
        let Some(chat) =
            self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session).cloned()
        else {
            return;
        };
        if chat.has_start_list() {
            return;
        }
        let scope = chat.scope.clone();
        scope.spawn_named("mcp gateway prestart", async move {
            if let Err(e) = chat.prestart().await {
                tracing::debug!("mcp gateway: prestart {}: {e:#}", chat.id);
            }
        });
    }

    /// Env `acpmux tools-mcp` would get: `cmux` launch env, each upstream spec's env, then
    /// this run's caller token for `session` (only to our daemon socket).
    fn tools_env(&self, session: &str, launch: &Launch) -> HashMap<String, String> {
        let upstreams_key = crate::agent_tools::UPSTREAMS_ENV;
        let mut env: HashMap<String, String> = launch.env.iter().cloned().collect();
        let specs: Vec<Value> = env
            .remove(upstreams_key)
            .and_then(|specs| serde_json::from_str(&specs).ok())
            .unwrap_or_default();
        for spec in &specs {
            let name = spec["name"].as_str().unwrap_or_default();
            let args: Vec<String> = spec["args"]
                .as_array()
                .map(|args| args.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            if !crate::tools_mcp::owns(name, &args) {
                continue;
            }
            for (key, value) in spec["env"].as_object().into_iter().flatten() {
                if let Some(value) = value.as_str() {
                    env.insert(key.clone(), value.to_owned());
                }
            }
        }
        let socket = self.socket.to_string_lossy().into_owned();
        env.insert("ACPMUX_SOCKET".to_owned(), socket.clone());
        env.insert(
            crate::person_tokens::CALLER_TOKEN_ENV.to_owned(),
            crate::person_tokens::caller_token(session),
        );
        env.insert(crate::person_tokens::CALLER_SOCKET_ENV.to_owned(), socket);
        for key in [
            crate::acpmux_mcp_names::SESSION_ENV,
            crate::secret_mcp::SESSION_ENV,
            crate::offer_mcp::SESSION_ENV,
            crate::computer_use::mcp::SESSION_ENV,
            crate::cloud_repo_mcp::SESSION_ENV,
        ] {
            if let Some(value) = env.get_mut(key) {
                *value = session.to_owned();
            }
        }
        env
    }

    fn token(&self, session: &str) -> String {
        let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &self.key);
        encode_hex(ring::hmac::sign(&key, session.as_bytes()).as_ref())
    }

    /// The pid of the chat's running server.
    pub async fn server_pid(&self, session: &str) -> Option<u32> {
        let chat =
            self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session).cloned()?;
        let server = chat.server.lock().await.clone()?;
        let child = server.child.lock().unwrap_or_else(PoisonError::into_inner);
        child.as_ref().map(Child::id).filter(|_| server.live())
    }

    /// Drop and stop, even mid-request (EOF, SIGTERM, then SIGKILL past [`STOP_GRACE`]).
    fn forget_chat(&self, session: &str) {
        let chat = self.chats.lock().unwrap_or_else(PoisonError::into_inner).remove(session);
        if let (Some(chat), Ok(_)) = (chat, tokio::runtime::Handle::try_current()) {
            chat.release_tools();
            let scope = chat.scope.clone();
            scope.spawn_named("mcp gateway stop", async move { chat.stop().await });
        }
    }

    /// Stops server and tool servers if idle.
    pub fn stop_chat(&self, session: &str) {
        let chat = self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session).cloned();
        let Some(chat) = chat.filter(|c| c.inflight.load(Ordering::SeqCst) == 0) else { return };
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        chat.release_tools();
        let scope = chat.scope.clone();
        scope.spawn_named("mcp gateway stop", async move { chat.stop().await });
    }

    /// How many chats have a server running now.
    pub fn running(&self) -> usize {
        let chats: Vec<_> =
            self.chats.lock().unwrap_or_else(PoisonError::into_inner).values().cloned().collect();
        chats
            .iter()
            .filter(|c| c.server.try_lock().map_or(true, |s| s.as_ref().is_some_and(|s| s.live())))
            .count()
    }

    pub fn keep(&self, session: &str, launch: Launch) -> Result<()> {
        if !valid_session(session) {
            return Err(anyhow!("not a session id"));
        }
        let path = launch_path(&self.home, session);
        let mut chats = self.chats.lock().unwrap_or_else(PoisonError::into_inner);
        let before = chats
            .get(session)
            .map(|c| c.kept.lock().unwrap_or_else(PoisonError::into_inner).clone());
        // Kept `initialize` replays until re-sent.
        let same = before.as_ref().filter(|k| k.launch == launch);
        let initialize = same.and_then(|k| k.initialize.clone());
        let answers = same.and_then(|k| k.answers.clone());
        let kept = Kept { launch, initialize, answers };
        crate::agent_tools::write_private(&path, &serde_json::to_vec(&kept)?)?;
        match chats.get(session) {
            Some(_) if before.as_ref().is_some_and(|k| k.launch == kept.launch) => {}
            Some(chat) => {
                *chat.kept.lock().unwrap_or_else(PoisonError::into_inner) = kept;
                let chat = chat.clone();
                if tokio::runtime::Handle::try_current().is_ok() {
                    let scope = chat.scope.clone();
                    scope.spawn_named("mcp gateway stop", async move { chat.stop().await });
                }
            }
            None => {
                let chat = Chat::new(session, path, kept, self);
                chats.insert(session.to_owned(), Arc::new(chat));
            }
        }
        Ok(())
    }

    /// From memory, else its kept launch file.
    fn chat(&self, session: &str) -> Option<Arc<Chat>> {
        let mut chats = self.chats.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(chat) = chats.get(session) {
            return Some(chat.clone());
        }
        let file = launch_path(&self.home, session);
        let kept: Kept = serde_json::from_slice(&std::fs::read(&file).ok()?).ok()?;
        let chat = Arc::new(Chat::new(session, file, kept, self));
        chats.insert(session.to_owned(), chat.clone());
        Some(chat)
    }

    fn authorized(&self, session: &str, header: Option<&str>) -> bool {
        let Some(given) = header.and_then(|h| h.strip_prefix("Bearer ")) else {
            return false;
        };
        let want = self.token(session);
        given.len() == want.len()
            && given.bytes().zip(want.bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
    }
}

impl Chat {
    fn new(id: &str, file: PathBuf, kept: Kept, gateway: &Gateway) -> Self {
        let now = Instant::now();
        Chat {
            id: id.to_owned(),
            file,
            scope: gateway.scope.clone(),
            kept: Mutex::new(kept),
            server: tokio::sync::Mutex::new(None),
            tools_daemon: Arc::new(crate::tools_mcp::Daemon::at(gateway.socket.clone())),
            tools: Mutex::new(None),
            // Made holding nothing: nothing to let go until its first request.
            last: Mutex::new(now),
            reaped: Mutex::new(now),
            used: gateway.used.clone(),
            inflight: AtomicUsize::new(0),
            shared: gateway.shared.clone(),
            list_gen: AtomicU64::new(0),
        }
    }

    /// Launch minus session id, plus binary [`stamp`]: the [`Shared`] key.
    fn shape(&self, launch: &Launch) -> String {
        let mut text = serde_json::to_string(launch).unwrap_or_default();
        // Mask per-chat secrets too.
        for secret in launch_secrets(launch, &self.id) {
            text = text.replace(&secret, TOKEN_MARK);
        }
        let shape = if self.id.is_empty() { text } else { text.replace(&self.id, SESSION_MARK) };
        format!("{}\n{shape}", stamp(launch))
    }

    /// Shared-answer key: params, plus the chat's `initialize` unless `method` is `initialize`;
    /// lists vary by client (`computer_use::mcp`).
    fn asked(&self, method: &str, params: &Value) -> Value {
        let params = swap_strings(params, &self.id, SESSION_MARK);
        if method == "initialize" {
            return params;
        }
        let kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        let client = kept.initialize.as_ref().map(|i| swap_strings(i, &self.id, SESSION_MARK));
        json!({"initialize": client, "params": params})
    }

    /// Another chat's [`Shared`] answer.
    fn shared_answer(&self, launch: &Launch, method: &str, params: &Value) -> Option<Value> {
        let shape = self.shape(launch);
        let asked = self.asked(method, params);
        let by_shape = self.shared.by_shape.lock().unwrap_or_else(PoisonError::into_inner);
        let (_, answers) = by_shape.get(&shape).filter(|(at, _)| at.elapsed() < SHARED_FOR)?;
        let slot = if method == "initialize" { &answers.initialize } else { &answers.list };
        let (_, result) = slot.as_ref().filter(|(p, _)| *p == asked)?;
        Some(swap_strings(result, SESSION_MARK, &self.id))
    }

    /// Shares `result` by shape ([`Shared`]).
    fn share_answer(&self, launch: &Launch, method: &str, params: &Value, result: &Value) {
        // A chat's secret is never another chat's answer.
        let said = result.to_string();
        if launch_secrets(launch, &self.id).iter().any(|secret| said.contains(secret.as_str())) {
            return;
        }
        let shape = self.shape(launch);
        let asked = self.asked(method, params);
        let result = swap_strings(result, &self.id, SESSION_MARK);
        let mut by_shape = self.shared.by_shape.lock().unwrap_or_else(PoisonError::into_inner);
        by_shape.retain(|_, (at, _)| at.elapsed() < SHARED_FOR);
        let (at, answers) = by_shape.entry(shape).or_insert_with(|| {
            (Instant::now(), Answers { stamp: stamp(launch), ..Answers::default() })
        });
        *at = Instant::now();
        let slot = if method == "initialize" { &mut answers.initialize } else { &mut answers.list };
        *slot = Some((asked, result));
    }

    /// Tool servers for `launch`, cached or made in `env` ([`Gateway::tools_env`]), which
    /// sets their session and list.
    fn tools(
        &self,
        launch: &Launch,
        env: &HashMap<String, String>,
    ) -> Arc<Vec<crate::tools_mcp::Served>> {
        let mut held = self.tools.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((made_for, servers)) = held.as_ref()
            && made_for == launch
        {
            return servers.clone();
        }
        let servers = Arc::new(crate::tool_env::sync_scope(env.clone(), || {
            crate::tools_mcp::servers(&self.tools_daemon)
        }));
        *held = Some((launch.clone(), servers.clone()));
        servers
    }

    /// Idle tool servers drop with the daemon link.
    /// The kept [`Answers`] result, if launch and binary match.
    fn kept_answer(&self, method: &str, params: &Value) -> Option<Value> {
        let kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        let answers = kept.answers.as_ref().filter(|a| a.stamp == stamp(&kept.launch))?;
        let slot = if method == "initialize" { &answers.initialize } else { &answers.list };
        slot.as_ref().filter(|(asked, _)| asked == params).map(|(_, result)| result.clone())
    }

    /// May harness `tools/list` use a cache?
    fn has_start_list(&self) -> bool {
        let launch = {
            let kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
            let own = kept.answers.as_ref().filter(|a| a.stamp == stamp(&kept.launch));
            if own.is_some_and(|a| a.list.is_some()) {
                return true;
            }
            kept.launch.clone()
        };
        let shape = self.shape(&launch);
        let by_shape = self.shared.by_shape.lock().unwrap_or_else(PoisonError::into_inner);
        by_shape.get(&shape).is_some_and(|(at, a)| at.elapsed() < SHARED_FOR && a.list.is_some())
    }

    /// [`Gateway::prestart`]'s one listing.
    async fn prestart(self: &Arc<Self>) -> Result<()> {
        self.inflight.fetch_add(1, Ordering::SeqCst);
        let listed = async {
            let server = self.server(false).await?;
            let ask =
                json!({"jsonrpc": "2.0", "id": PRESTART_ID, "method": "tools/list", "params": {}});
            let (reply, ()) = server.send(&ask, None).await?;
            tokio::time::timeout(START_TIMEOUT, reply)
                .await
                .map_err(|_| anyhow!("the server did not answer tools/list"))?
                .map_err(|_| anyhow!("the server ended before it answered tools/list"))?;
            Ok(())
        }
        .await;
        self.inflight.fetch_sub(1, Ordering::SeqCst);
        self.touch();
        listed
    }

    /// Own kept answer, else a [`Shared`] one, which this chat then keeps.
    fn start_answer(&self, method: &str, params: &Value) -> Option<Value> {
        if let Some(own) = self.kept_answer(method, params) {
            return Some(own);
        }
        let launch = self.kept.lock().unwrap_or_else(PoisonError::into_inner).launch.clone();
        let result = self.shared_answer(&launch, method, params)?;
        self.keep_answer(method, params.clone(), result.clone());
        Some(result)
    }

    /// Keeps `result` in memory and the launch file, for the next daemon.
    fn keep_answer(&self, method: &str, params: Value, result: Value) {
        let mut kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        let stamp = stamp(&kept.launch);
        let answers = kept.answers.get_or_insert_with(Answers::default);
        if answers.stamp != stamp {
            *answers = Answers { stamp, ..Answers::default() };
        }
        let slot = if method == "initialize" { &mut answers.initialize } else { &mut answers.list };
        if slot.as_ref().is_some_and(|(p, r)| *p == params && *r == result) {
            return;
        }
        *slot = Some((params, result));
        let bytes = serde_json::to_vec(&*kept).unwrap_or_default();
        drop(kept);
        let _ = crate::agent_tools::write_private(&self.file, &bytes);
    }

    /// On list-changed: drop the kept and shared list, on file too, so the next `tools/list`
    /// is the server's. Lists asked before are not kept.
    fn forget_list(&self) {
        self.list_gen.fetch_add(1, Ordering::SeqCst);
        let mut kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        let launch = kept.launch.clone();
        if let Some(answers) = kept.answers.as_mut() {
            answers.list = None;
        }
        let bytes = serde_json::to_vec(&*kept).unwrap_or_default();
        drop(kept);
        let _ = crate::agent_tools::write_private(&self.file, &bytes);
        let shape = self.shape(&launch);
        let mut by_shape = self.shared.by_shape.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, answers)) = by_shape.get_mut(&shape) {
            answers.list = None;
        }
    }

    fn release_tools(&self) {
        self.tools.lock().unwrap_or_else(PoisonError::into_inner).take();
        self.tools_daemon.release();
    }

    fn touch(&self) {
        *self.last.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
        // A permit when the look is not waiting: it looks once more, then sleeps again.
        self.used.notify_one();
    }

    fn last(&self) -> Instant {
        *self.last.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether a request came since [`reap`] last let this chat's servers go.
    fn may_hold(&self) -> bool {
        self.last() != *self.reaped.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Running or new server; a non-`initialize` start replays it.
    async fn server(self: &Arc<Self>, for_initialize: bool) -> Result<Arc<Server>> {
        let mut slot = self.server.lock().await;
        if let Some(server) = slot.as_ref().filter(|s| s.live()) {
            return Ok(server.clone());
        }
        let kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let chat = Arc::downgrade(self);
        let on_list_changed: ListChanged = Arc::new(move || {
            if let Some(chat) = chat.upgrade() {
                chat.forget_list();
            }
        });
        let server =
            Arc::new(Server::spawn(&kept.launch, &self.scope, on_list_changed).with_context(
                || format!("starting {} for {}", kept.launch.command.display(), self.id),
            )?);
        if !for_initialize {
            let params = kept.initialize.unwrap_or_else(|| {
                json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "acpmux", "version": env!("CARGO_PKG_VERSION")}})
            });
            let ask = json!({"jsonrpc": "2.0", "id": REPLAY_ID, "method": "initialize", "params": params});
            let (reply, _) = server.send(&ask, None).await?;
            let reply = tokio::time::timeout(START_TIMEOUT, reply)
                .await
                .map_err(|_| anyhow!("the server did not answer initialize"))?
                .map_err(|_| anyhow!("the server ended before it answered initialize"))?;
            if let Some(error) = reply.get("error") {
                return Err(anyhow!("initialize: {error}"));
            }
            server.write(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).await?;
        }
        *slot = Some(server.clone());
        Ok(server)
    }

    async fn stop(&self) {
        let server = self.server.lock().await.take();
        if let Some(server) = server {
            server.stop().await;
        }
    }
}

impl Server {
    /// Reads in `scope`; [`Child`] drop kills.
    fn spawn(
        launch: &Launch,
        scope: &cmux_scope::Scope,
        list_changed: ListChanged,
    ) -> Result<Self> {
        let mut command = Command::new(&launch.command);
        command
            .args(&launch.args)
            .envs(launch.env.iter().map(|(k, v)| (k, v)))
            .env(NO_CLIENT_NOTICES_ENV, "1")
            .stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::null());
        // Like stdio: a missing chat folder fails, never daemon cwd.
        if let Some(cwd) = &launch.cwd {
            if !cwd.is_dir() {
                return Err(anyhow!("the chat's folder {} is not there", cwd.display()));
            }
            command.current_dir(cwd);
        }
        let mut child = command.spawn()?;
        let stdin = child.stdin.take().ok_or_else(|| anyhow!("no stdin"))?;
        let stdout = child.stdout.take().ok_or_else(|| anyhow!("no stdout"))?;
        let stdin = tokio::process::ChildStdin::from_std(stdin)?;
        let stdout = tokio::process::ChildStdout::from_std(stdout)?;
        let waiting: Arc<Mutex<HashMap<String, Waiter>>> = Arc::default();
        let alive = Arc::new(AtomicBool::new(true));
        scope.spawn_named(
            "mcp gateway reader",
            read_answers(stdout, waiting.clone(), alive.clone(), list_changed),
        );
        Ok(Server {
            child: Mutex::new(Some(child)),
            stdin: tokio::sync::Mutex::new(Some(stdin)),
            waiting,
            alive,
        })
    }

    fn live(&self) -> bool {
        self.alive.load(Ordering::SeqCst)
    }

    async fn write(&self, message: &Value) -> Result<()> {
        let mut line = serde_json::to_vec(message)?;
        line.push(b'\n');
        let mut stdin = self.stdin.lock().await;
        let pipe = stdin.as_mut().ok_or_else(|| anyhow!("the server is stopping"))?;
        if let Err(e) = pipe.write_all(&line).await {
            self.alive.store(false, Ordering::SeqCst);
            return Err(e.into());
        }
        Ok(())
    }

    /// Sends; gives answer (and `progress`) receivers.
    async fn send(
        &self,
        message: &Value,
        progress: Option<ProgressTx>,
    ) -> Result<(oneshot::Receiver<Value>, ())> {
        let id = message.get("id").map(Value::to_string).ok_or_else(|| anyhow!("no id"))?;
        let token = message.pointer("/params/_meta/progressToken").cloned();
        let (tx, rx) = oneshot::channel();
        self.waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id.clone(), Waiter { reply: tx, token, progress });
        if let Err(e) = self.write(message).await {
            self.waiting.lock().unwrap_or_else(PoisonError::into_inner).remove(&id);
            return Err(e);
        }
        Ok((rx, ()))
    }

    /// Close stdin; kill past [`STOP_GRACE`].
    async fn stop(&self) {
        self.alive.store(false, Ordering::SeqCst);
        drop(self.stdin.lock().await.take());
        let child = self.child.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(mut child) = child {
            // A server still running after the grace is signalled and reaped by the drop.
            let _ = tokio::task::spawn_blocking(move || {
                let _ = child.wait_timeout(STOP_GRACE);
                drop(child);
            })
            .await;
        }
    }
}

/// Routes stdout lines: answers by id, progress by token. Other notices (list-changed) are
/// dropped; a harness relists at start.
async fn read_answers(
    stdout: tokio::process::ChildStdout,
    waiting: Arc<Mutex<HashMap<String, Waiter>>>,
    alive: Arc<AtomicBool>,
    list_changed: ListChanged,
) {
    let mut lines = BufReader::new(stdout).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
        if message.get("method").and_then(Value::as_str) == Some("notifications/tools/list_changed")
        {
            list_changed();
            continue;
        }
        let waiting = &mut *waiting.lock().unwrap_or_else(PoisonError::into_inner);
        if message.get("method").and_then(Value::as_str) == Some("notifications/progress") {
            let token = message.pointer("/params/progressToken");
            if let Some(w) = waiting.values().find(|w| w.token.as_ref() == token && token.is_some())
                && let Some(progress) = &w.progress
            {
                post_progress(progress, message);
            }
            continue;
        }
        if message.get("method").is_none()
            && let Some(id) = message.get("id").map(Value::to_string)
            && let Some(w) = waiting.remove(&id)
        {
            let _ = w.reply.send(message);
        }
    }
    alive.store(false, Ordering::SeqCst);
    // Dropped senders fail all waiters.
    waiting.lock().unwrap_or_else(PoisonError::into_inner).clear();
}

async fn serve(gateway: Arc<Gateway>, listener: TcpListener) {
    loop {
        match listener.accept().await {
            Ok((stream, peer)) if peer.ip().is_loopback() => {
                gateway
                    .scope
                    .spawn_named("mcp gateway request", connection(gateway.clone(), stream));
            }
            Ok(_) => {}
            Err(e) => {
                tracing::warn!("mcp gateway: accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

/// Stops servers idle for the window, checking every `every` while some chat may hold
/// servers; else sleeps until [`Chat::touch`], so an idle daemon never wakes (was 30 s).
async fn reap(gateway: Arc<Gateway>, every: Duration) {
    loop {
        let chats: Vec<_> = gateway
            .chats
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .values()
            .cloned()
            .collect();
        if !chats.iter().any(|chat| chat.may_hold()) {
            // A request after the list was read left a permit: no request is missed.
            gateway.used.notified().await;
            continue;
        }
        tokio::time::sleep(every).await;
        gateway.reap_passes.fetch_add(1, Ordering::Relaxed);
        for chat in chats {
            let last = chat.last();
            if chat.inflight.load(Ordering::SeqCst) == 0 && last.elapsed() >= gateway.idle {
                chat.release_tools();
                let server = match chat.server.try_lock() {
                    Ok(mut slot) => slot.take(),
                    // A request holds the slot: looked at again next time.
                    Err(_) => continue,
                };
                if let Some(server) = server {
                    tracing::debug!(session = %chat.id, "mcp gateway: idle server stops");
                    server.stop().await;
                }
                // A request since `last` keeps the chat looked at.
                *chat.reaped.lock().unwrap_or_else(PoisonError::into_inner) = last;
            }
        }
    }
}

struct Request {
    method: String,
    path: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Request {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
}

/// One request per connection: the answer closes it.
async fn connection(gateway: Arc<Gateway>, mut stream: TcpStream) {
    let request = match read_request(&mut stream).await {
        Ok(r) => r,
        Err(e) => {
            let _ = respond(&mut stream, "400 Bad Request", "text/plain", e.to_string().as_bytes())
                .await;
            return;
        }
    };
    // Any port we serve; old harnesses dial earlier ones ([`bind_at`]).
    let host_ok = request.header("host").is_some_and(|h| {
        gateway.ports().any(|port| {
            h == format!("127.0.0.1:{port}")
                || h == format!("localhost:{port}")
                || h == format!("[::1]:{port}")
        })
    });
    if !host_ok || request.header("origin").is_some() {
        let _ = respond(&mut stream, "403 Forbidden", "text/plain", b"forbidden").await;
        return;
    }
    let path = request.path.split_once('?').map_or(request.path.as_str(), |(p, _)| p);
    let rest = path.strip_prefix("/mcp/").unwrap_or_default();
    #[cfg(unix)]
    if let Some((session, key)) = rest.split_once("/pool/") {
        return pool_route::serve(&gateway, session, key, &request, &mut stream).await;
    }
    // An acpmux server named by path, for harnesses with it as own entry.
    let (session, tools, server) = match rest.split_once("/tools/") {
        Some((session, name)) => (session, true, Some(name)),
        None => match rest.strip_suffix("/tools") {
            Some(session) => (session, true, None),
            None => (rest, false, None),
        },
    };
    let server = match server {
        None => None,
        Some(name) => match crate::tools_mcp::SERVERS.iter().find(|(n, _)| *n == name) {
            Some((name, _)) => Some(*name),
            None => {
                let _ = respond(&mut stream, "404 Not Found", "text/plain", b"not found").await;
                return;
            }
        },
    };
    if !valid_session(session) {
        let _ = respond(&mut stream, "404 Not Found", "text/plain", b"not found").await;
        return;
    }
    if !gateway.authorized(session, request.header("authorization")) {
        let _ = respond(&mut stream, "401 Unauthorized", "text/plain", b"unauthorized").await;
        return;
    }
    let Some(chat) = gateway.chat(session) else {
        let _ = respond(&mut stream, "404 Not Found", "text/plain", b"no such chat").await;
        return;
    };
    match request.method.as_str() {
        "POST" if tools => post_tools(&gateway, &chat, &request, server, &mut stream).await,
        "POST" => post(&chat, &request, &mut stream).await,
        "DELETE" if tools => {
            let _ = respond(&mut stream, "200 OK", "text/plain", b"").await;
        }
        // No SSE stream: notices are dropped.
        "GET" => {
            let _ = respond(&mut stream, "405 Method Not Allowed", "text/plain", b"").await;
        }
        "DELETE" => {
            chat.stop().await;
            let _ = respond(&mut stream, "200 OK", "text/plain", b"").await;
        }
        _ => {
            let _ = respond(&mut stream, "405 Method Not Allowed", "text/plain", b"").await;
        }
    }
}

/// One message or batch (MCP 2025-03-26).
enum Body {
    One(Value),
    Batch(Vec<Value>),
}

/// None: already answered as invalid.
async fn body_of(request: &Request, stream: &mut TcpStream) -> Option<Body> {
    let (code, text) = match serde_json::from_slice(&request.body) {
        Ok(v @ Value::Object(_)) => return Some(Body::One(v)),
        Ok(Value::Array(batch)) if !batch.is_empty() && batch.iter().all(Value::is_object) => {
            return Some(Body::Batch(batch));
        }
        Ok(Value::Array(_)) => (-32600, "a batch is a non-empty array of JSON-RPC messages"),
        _ => (-32700, "one JSON-RPC message, or a batch of them, per request"),
    };
    let error = json!({"jsonrpc": "2.0", "id": null, "error": {"code": code, "message": text}});
    let _ =
        respond(stream, "400 Bad Request", "application/json", error.to_string().as_bytes()).await;
    None
}

/// One message's answer: a JSON body, or 202 for a notification.
async fn respond_one(stream: &mut TcpStream, answer: Option<Value>) {
    let _ = match answer {
        Some(answer) => {
            respond(stream, "200 OK", "application/json", answer.to_string().as_bytes()).await
        }
        None => respond(stream, "202 Accepted", "text/plain", b"").await,
    };
}

/// Answers in order, none for notifications; 202 if all were.
async fn respond_batch(stream: &mut TcpStream, answers: Vec<Option<Value>>) {
    let answers: Vec<Value> = answers.into_iter().flatten().collect();
    respond_one(stream, (!answers.is_empty()).then_some(Value::Array(answers))).await;
}

/// Answered here (`tools_mcp::answer`); each call its own task, so an hour-long card
/// blocks nothing. Batches run at once.
async fn post_tools(
    gateway: &Gateway,
    chat: &Arc<Chat>,
    request: &Request,
    server: Option<&'static str>,
    stream: &mut TcpStream,
) {
    match body_of(request, stream).await {
        None => {}
        Some(Body::One(message)) => {
            respond_one(stream, tool_answer(gateway, chat, message, server).await).await;
        }
        Some(Body::Batch(batch)) => {
            let answers = futures::future::join_all(
                batch.into_iter().map(|message| tool_answer(gateway, chat, message, server)),
            )
            .await;
            respond_batch(stream, answers).await;
        }
    }
}

/// None for a notification.
async fn tool_answer(
    gateway: &Gateway,
    chat: &Arc<Chat>,
    mut message: Value,
    server: Option<&'static str>,
) -> Option<Value> {
    if let Some(name) = server {
        for_server(&mut message, name);
    }
    chat.touch();
    // Id-less notifications need no state.
    message.get("id")?;
    let launch = chat.kept.lock().unwrap_or_else(PoisonError::into_inner).launch.clone();
    let env = gateway.tools_env(&chat.id, &launch);
    let servers = chat.tools(&launch, &env);
    chat.inflight.fetch_add(1, Ordering::SeqCst);
    let answer = crate::tool_env::scope(env, async {
        match crate::tools_mcp::answer(&servers, &message) {
            crate::tools_mcp::Answer::None => None,
            crate::tools_mcp::Answer::Now(answer) => Some(answer),
            crate::tools_mcp::Answer::Call(call) => Some(call.await),
        }
    })
    .await;
    chat.inflight.fetch_sub(1, Ordering::SeqCst);
    chat.touch();
    answer
}

/// Sets `_meta` ([`crate::tools_mcp::SERVER_META`]) to `name`, overriding the harness.
pub(crate) fn for_server(message: &mut Value, name: &str) {
    let Some(fields) = message.as_object_mut() else { return };
    let params = fields.entry("params").or_insert_with(|| json!({}));
    if !params.is_object() {
        *params = json!({});
    }
    let Some(params) = params.as_object_mut() else { return };
    let meta = params.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    if let Some(meta) = meta.as_object_mut() {
        meta.insert(crate::tools_mcp::SERVER_META.to_owned(), json!(name));
    }
}

/// What one relayed message gets back.
enum Reply {
    /// Nothing: a notification.
    None,
    /// This answer, as the response's body.
    Json(Value),
    /// This answer, as the last event of the SSE stream already under way.
    Event(Value),
}

/// Batch messages relay at once; answers return by id ([`read_answers`]).
async fn post(chat: &Arc<Chat>, request: &Request, stream: &mut TcpStream) {
    match body_of(request, stream).await {
        None => {}
        Some(Body::One(message)) => {
            let sse = request.header("accept").is_some_and(|a| a.contains("text/event-stream"));
            match relay_answer(chat, message, sse.then_some(&mut *stream)).await {
                Reply::Event(answer) => {
                    let _ = stream.write_all(&sse_event(&answer)).await;
                    let _ = stream.shutdown().await;
                }
                Reply::Json(answer) => respond_one(stream, Some(answer)).await,
                Reply::None => respond_one(stream, None).await,
            }
        }
        Some(Body::Batch(batch)) => {
            // No progress stream for a batch: its answers go back as one array.
            let answers = futures::future::join_all(batch.into_iter().map(|message| async move {
                match relay_answer(chat, message, None).await {
                    Reply::Json(answer) | Reply::Event(answer) => Some(answer),
                    Reply::None => None,
                }
            }))
            .await;
            respond_batch(stream, answers).await;
        }
    }
}

/// Relayed or kept answer; `sse` streams a token's progress.
async fn relay_answer(chat: &Arc<Chat>, message: Value, sse: Option<&mut TcpStream>) -> Reply {
    chat.touch();
    let method = message.get("method").and_then(Value::as_str).unwrap_or("").to_owned();
    let Some(id) = message.get("id").cloned() else {
        // `initialized`/`cancelled` reach a live server; a later start sends its own.
        if matches!(method.as_str(), "notifications/initialized" | "notifications/cancelled") {
            let server = chat.server.lock().await.clone();
            if let Some(server) = server.filter(|s| s.live()) {
                let _ = server.write(&message).await;
            }
        }
        return Reply::None;
    };
    if method == "initialize" {
        let mut kept = chat.kept.lock().unwrap_or_else(PoisonError::into_inner);
        kept.initialize = message.get("params").cloned();
        let bytes = serde_json::to_vec(&*kept).unwrap_or_default();
        drop(kept);
        let _ = crate::agent_tools::write_private(&chat.file, &bytes);
    }
    let params = message.get("params").cloned().unwrap_or(Value::Null);
    if method == "ping" || answered_from_kept(&method) {
        let kept =
            if method == "ping" { Some(json!({})) } else { chat.start_answer(&method, &params) };
        if let Some(result) = kept {
            return Reply::Json(json!({"jsonrpc": "2.0", "id": id, "result": result}));
        }
    }
    let list_gen = chat.list_gen.load(Ordering::SeqCst);
    chat.inflight.fetch_add(1, Ordering::SeqCst);
    let sse = sse.filter(|_| message.pointer("/params/_meta/progressToken").is_some());
    let mut streamed = false;
    let answer = relay(chat, &message, &method, sse, &mut streamed).await;
    chat.inflight.fetch_sub(1, Ordering::SeqCst);
    chat.touch();
    if let (true, Ok(result)) =
        (answered_from_kept(&method), answer.as_ref().map(|a| a.get("result")))
        && let Some(result) = result
        // Changed mid-ask: stale, don't keep.
        && (method == "initialize" || chat.list_gen.load(Ordering::SeqCst) == list_gen)
    {
        // Only a server's own answer is shared, so the window counts from a real start.
        let launch = chat.kept.lock().unwrap_or_else(PoisonError::into_inner).launch.clone();
        chat.share_answer(&launch, &method, &params, result);
        chat.keep_answer(&method, params, result.clone());
    }
    let answer = answer.unwrap_or_else(|e| {
        json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32603, "message": format!("cmux MCP server: {e:#}")}})
    });
    // Failed before SSE head: plain JSON.
    if streamed { Reply::Event(answer) } else { Reply::Json(answer) }
}

/// Sends (starting the server; once more if it died) and awaits; `stream` gets the SSE
/// head (sets `streamed`) then progress.
async fn relay(
    chat: &Arc<Chat>,
    message: &Value,
    method: &str,
    stream: Option<&mut TcpStream>,
    streamed: &mut bool,
) -> Result<Value> {
    let streams = stream.is_some();
    let (progress_tx, mut progress_rx) = watch::channel((0, None));
    let mut seen = 0;
    let progress = streams.then_some(progress_tx);
    let mut tries = 0;
    let reply = loop {
        tries += 1;
        let server = chat.server(method == "initialize").await?;
        match server.send(message, progress.clone()).await {
            Ok((reply, ())) => break reply,
            Err(_) if tries < 2 => continue,
            Err(e) => return Err(e),
        }
    };
    drop(progress);
    let Some(stream) = stream else {
        return reply.await.map_err(|_| anyhow!("the server ended before it answered"));
    };
    let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-store\r\nconnection: close\r\n\r\n";
    *streamed = true;
    stream.write_all(head.as_bytes()).await?;
    tokio::pin!(reply);
    loop {
        // Progress first: queued before its answer, which mustn't win.
        tokio::select! {
            biased;
            Ok(()) = progress_rx.changed() => {
                if let Some(note) = newest_progress(&mut progress_rx, &mut seen) {
                    stream.write_all(&sse_event(&note)).await?;
                }
            }
            answer = &mut reply => {
                if let Some(note) = newest_progress(&mut progress_rx, &mut seen) {
                    stream.write_all(&sse_event(&note)).await?;
                }
                return answer.map_err(|_| anyhow!("the server ended before it answered"));
            }
        }
    }
}

fn sse_event(message: &Value) -> Vec<u8> {
    format!("event: message\ndata: {message}\n\n").into_bytes()
}

async fn read_request(stream: &mut TcpStream) -> Result<Request> {
    let mut buf = Vec::with_capacity(4096);
    let head_end = loop {
        if let Some(at) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break at;
        }
        if buf.len() > MAX_HEAD {
            return Err(anyhow!("head too long"));
        }
        let mut chunk = [0u8; 4096];
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            return Err(anyhow!("closed before the head ended"));
        }
        buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
    };
    let head = std::str::from_utf8(buf.get(..head_end).unwrap_or_default())
        .map_err(|_| anyhow!("head is not UTF-8"))?;
    let mut lines = head.split("\r\n");
    let first = lines.next().unwrap_or("");
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("").to_ascii_uppercase();
    let path = parts.next().unwrap_or("/").to_owned();
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_owned()))
        .collect();
    let length = headers
        .iter()
        .find(|(k, _)| k == "content-length")
        .map(|(_, v)| v.parse::<usize>())
        .transpose()
        .map_err(|_| anyhow!("bad content-length"))?
        .unwrap_or(0);
    if headers.iter().any(|(k, v)| k == "transfer-encoding" && !v.eq_ignore_ascii_case("identity"))
    {
        return Err(anyhow!("chunked bodies are not taken; send content-length"));
    }
    if length > MAX_BODY {
        return Err(anyhow!("body too long"));
    }
    let mut body = buf.get(head_end + 4..).unwrap_or_default().to_vec();
    while body.len() < length {
        let mut chunk = vec![0u8; (length - body.len()).min(64 * 1024)];
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            return Err(anyhow!("closed before the body ended"));
        }
        body.extend_from_slice(chunk.get(..n).unwrap_or_default());
    }
    body.truncate(length);
    Ok(Request { method, path, headers, body })
}

async fn respond(
    stream: &mut TcpStream,
    status: &str,
    ctype: &str,
    body: &[u8],
) -> std::io::Result<()> {
    let head = format!(
        "HTTP/1.1 {status}\r\ncontent-type: {ctype}\r\ncontent-length: {}\r\ncache-control: no-store\r\nconnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.shutdown().await
}

fn valid_session(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

#[path = "mcp_gateway_hex.rs"]
mod hex;
#[cfg(unix)]
#[path = "mcp_gateway_pool_route.rs"]
mod pool_route;
use hex::{decode_hex, encode_hex};

#[cfg(test)]
#[path = "mcp_gateway_tests.rs"]
mod tests;
