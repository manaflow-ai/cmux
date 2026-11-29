//! The tool hub: every chat's shared servers over the daemon's loopback HTTP gateway, with no
//! process of the chat's own (Leo, 2026-11-29: "why doesnt cmux own this? cmux with its own tool
//! server that can just help aggregate them").
//!
//! Without the hub a shared server reaches each chat through an `acpmux mcp-shim` the harness
//! starts: one resident relay per chat and server. With it ([`HUB_SETTING`] or [`HUB_ENV`]) the
//! chat's entry is an HTTP one at `/mcp/<session>/pool/<key>` of the gateway, and each request
//! is relayed here to the pool's one server of that launch: the chat adds a connection per
//! request, never a process. The pool answers `initialize` (after its first), the list methods
//! and `ping` itself ([`super::LISTS`]).
//!
//! A server named in [`PER_CALL_SETTING`] keeps state of the chat that calls it (a login, the
//! chat's own env): its `tools/call` runs in a process of its own, started with the chat's env
//! and folder, which ends with the answer, the way leo-workspace's `tool-hub` forked a kind per
//! call. Its `initialize` and lists still come from the one pooled server.
//!
//! An HTTP chat is a pool client only while one of its requests is open, so it is never handed
//! a request of the server's (roots, sampling) it could not answer, and a server no one asks
//! stops after [`super::IDLE_STOP`]. A server that started again (idle stop, crash, a new
//! daemon) hears the chat's own `initialize` again before the chat's next request.

use super::{Pool, error, line, on_client, reap};
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

/// The setting that turns the hub on (a bool).
pub const HUB_SETTING: &str = "agents.mcpServers.hub";
/// The env over it: `1` on, `0` off.
pub const HUB_ENV: &str = "ACPMUX_MCP_HUB";
/// The setting naming servers whose calls each run in a process of their own.
pub const PER_CALL_SETTING: &str = "agents.mcpServers.perCall";
/// The env over it: names with commas, `*`, or `0`.
pub const PER_CALL_ENV: &str = "ACPMUX_MCP_PER_CALL";
/// The setting naming servers that do not care which folder they run in: one serves every
/// chat's folder, where each folder would start its own.
pub const ANY_FOLDER_SETTING: &str = "agents.mcpServers.anyFolder";
/// The env over it.
pub const ANY_FOLDER_ENV: &str = "ACPMUX_MCP_ANY_FOLDER";

/// The longest a per-call run may take before it is ended (Claude Code's own MCP tool bound is
/// longer; a call this long is a stuck server).
const PER_CALL_BOUND: Duration = Duration::from_secs(3600);
/// The id the hub gives a replayed `initialize`, whose answer no chat sees.
const REPLAY_ID: &str = "acpmux-hub-replay";

/// What the hub keeps of one chat for one server.
#[derive(Default, Clone)]
struct Seat {
    /// The params of the chat's `initialize`, replayed to a server that started again.
    initialize: Option<Value>,
    /// A per-call server's run: the chat's env and folder.
    per_call: Option<(BTreeMap<String, String>, Option<PathBuf>)>,
}

fn seats() -> &'static Mutex<HashMap<(String, String), Seat>> {
    static SEATS: OnceLock<Mutex<HashMap<(String, String), Seat>>> = OnceLock::new();
    SEATS.get_or_init(Mutex::default)
}

/// Whether the hub is on for a chat with profile env `env` and settings `settings`.
pub fn on(env: &BTreeMap<String, String>, settings: Option<&str>) -> bool {
    if let Some(v) = env.get(HUB_ENV).cloned().or_else(|| std::env::var(HUB_ENV).ok()) {
        return matches!(v.trim(), "1" | "true" | "on");
    }
    settings
        .and_then(crate::user_settings::document)
        .and_then(|doc| crate::user_settings::value(&doc, HUB_SETTING))
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

/// Chat `session`'s seat at server `key`: a per-call server runs its calls with `per_call`.
pub fn seat(
    session: &str,
    key: &str,
    per_call: Option<(BTreeMap<String, String>, Option<PathBuf>)>,
) {
    let mut seats = seats().lock().unwrap_or_else(PoisonError::into_inner);
    seats.entry((session.to_owned(), key.to_owned())).or_default().per_call = per_call;
}

/// The chat ended: its seats go.
pub fn forget(session: &str) {
    seats().lock().unwrap_or_else(PoisonError::into_inner).retain(|(s, _), _| s != session);
}

/// Seats kept, for a test's count.
#[cfg(test)]
pub(crate) fn seat_count() -> usize {
    seats().lock().unwrap_or_else(PoisonError::into_inner).len()
}

/// `message` of chat `session` for the pool's server `key`, answered; none for a notification.
/// `progress` gets each of the call's progress notifications, under the chat's own token.
pub async fn call(
    session: &str,
    key: &str,
    message: Value,
    progress: &(dyn Fn(Value) + Send + Sync),
) -> Option<Value> {
    let Some(pool) = super::POOL.get() else {
        return message.get("id").cloned().map(|id| error(id, "the daemon has no MCP pool"));
    };
    call_on(pool, session, key, message, progress).await
}

/// The client a request holds while it is open: it leaves the pool when the request ends or
/// its HTTP connection drops it.
struct Attached<'a> {
    pool: &'a Arc<Pool>,
    sh: Arc<super::Shared>,
    id: u64,
}

impl Drop for Attached<'_> {
    fn drop(&mut self) {
        super::leave(self.pool, &self.sh, self.id);
    }
}

pub(crate) async fn call_on(
    pool: &Arc<Pool>,
    session: &str,
    key: &str,
    message: Value,
    progress: &(dyn Fn(Value) + Send + Sync),
) -> Option<Value> {
    let method = message.get("method").and_then(Value::as_str).map(str::to_owned);
    let id = message.get("id").cloned();
    let sh = match super::shared(pool, key).await {
        Ok(sh) => sh,
        Err(e) => return id.map(|id| error(id, &format!("{e:#}"))),
    };
    let seat_key = (session.to_owned(), key.to_owned());
    let Some(id) = id else {
        // `initialized` reaches a running server once; a chat's `cancelled` names a request of
        // a connection that is already gone here, and every other notice has no one to hear it.
        if method.as_deref() == Some("notifications/initialized") {
            let mut st = sh.lock();
            if st.to_server.is_some() {
                on_client(&mut st, u64::MAX, message);
            }
        }
        return None;
    };
    if method.as_deref() == Some("initialize") {
        let mut seats = seats().lock().unwrap_or_else(PoisonError::into_inner);
        seats.entry(seat_key.clone()).or_default().initialize = message.get("params").cloned();
    }
    let seat = seats().lock().unwrap_or_else(PoisonError::into_inner).get(&seat_key).cloned();
    if method.as_deref() == Some("tools/call")
        && let Some((env, cwd)) = seat.as_ref().and_then(|s| s.per_call.clone())
    {
        let init = seat.and_then(|s| s.initialize).unwrap_or_else(default_initialize);
        return Some(per_call(&pool.scope, &sh.spec, &env, cwd, init, message, progress).await);
    }
    let client = pool.next_client.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let attached = Attached { pool, sh: sh.clone(), id: client };
    let mut waiting_init = false;
    {
        let mut st = sh.lock();
        // Never in `order`: it cannot answer a request of the server's.
        st.clients.insert(client, tx);
        if let Err(e) = super::ensure_server(&sh, &mut st, &pool.scope) {
            return Some(error(id, &format!("cannot start MCP server: {e:#}")));
        }
        if method.as_deref() != Some("initialize") && st.init_answer.is_none() {
            // A server that started since the chat's `initialize` hears it again first.
            let params = seat.and_then(|s| s.initialize).unwrap_or_else(default_initialize);
            let init = json!({"jsonrpc": "2.0", "id": REPLAY_ID, "method": "initialize", "params": params});
            on_client(&mut st, client, init);
            waiting_init = true;
        } else {
            on_client(&mut st, client, message.clone());
        }
    }
    while let Some(l) = rx.recv().await {
        let Ok(mut m) = serde_json::from_str::<Value>(&l) else { continue };
        match m.get("method").and_then(Value::as_str) {
            Some("notifications/progress") => progress(m),
            Some(_) => {}
            None if waiting_init && m.get("id") == Some(&json!(REPLAY_ID)) => {
                waiting_init = false;
                let mut st = sh.lock();
                on_client(
                    &mut st,
                    client,
                    json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                );
                on_client(&mut st, client, message.clone());
            }
            None if m.get("id") == Some(&id) => {
                drop(attached);
                if method.as_deref() == Some("initialize") {
                    m["id"] = id;
                }
                return Some(m);
            }
            None => {}
        }
    }
    drop(attached);
    Some(error(id, "MCP server exited"))
}

/// The `initialize` params of a chat that the hub never saw initialize (it did so with the daemon
/// before this one).
fn default_initialize() -> Value {
    json!({
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "cmux-tool-hub", "version": env!("CARGO_PKG_VERSION")},
    })
}

/// One `tools/call` in a process of its own: `spec` started with the chat's `env` under the
/// person's own entry env and in the chat's `cwd`, told `init`, asked `message`, and ended.
pub(crate) async fn per_call(
    scope: &cmux_scope::Scope,
    spec: &super::Spec,
    env: &BTreeMap<String, String>,
    cwd: Option<PathBuf>,
    init: Value,
    message: Value,
    progress: &(dyn Fn(Value) + Send + Sync),
) -> Value {
    let id = message.get("id").cloned().unwrap_or(Value::Null);
    match tokio::time::timeout(
        PER_CALL_BOUND,
        run_once(scope, spec, env, cwd, init, message, progress),
    )
    .await
    {
        Ok(Ok(mut answer)) => {
            answer["id"] = id;
            answer
        }
        Ok(Err(e)) => error(id, &format!("MCP server call: {e:#}")),
        Err(_) => error(id, "MCP server call took over an hour"),
    }
}

async fn run_once(
    scope: &cmux_scope::Scope,
    spec: &super::Spec,
    env: &BTreeMap<String, String>,
    cwd: Option<PathBuf>,
    init: Value,
    mut message: Value,
    progress: &(dyn Fn(Value) + Send + Sync),
) -> Result<Value> {
    let mut command = cmux_process::Command::new(&spec.command);
    command
        .args(&spec.args)
        .envs(env.iter())
        .envs(spec.env.iter())
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null());
    if let Some(cwd) = cwd.or_else(|| spec.cwd.clone()) {
        if !cwd.is_dir() {
            return Err(anyhow!("the server's folder {} is not there", cwd.display()));
        }
        command.current_dir(cwd);
    }
    let mut child = command.spawn().map_err(|e| anyhow!("start {}: {e}", spec.command))?;
    let stdin = child.stdin.take().ok_or_else(|| anyhow!("no stdin"))?;
    let stdout = child.stdout.take().ok_or_else(|| anyhow!("no stdout"))?;
    let mut stdin = tokio::process::ChildStdin::from_std(stdin)?;
    let mut lines = BufReader::new(tokio::process::ChildStdout::from_std(stdout)?).lines();
    let init = json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": init});
    stdin.write_all(line(&init).as_bytes()).await?;
    stdin.flush().await?;
    let mut sent = false;
    let answer = loop {
        let Some(l) = lines.next_line().await? else {
            return Err(anyhow!("the server ended before it answered"));
        };
        let Ok(m) = serde_json::from_str::<Value>(&l) else { continue };
        let method = m.get("method").and_then(Value::as_str);
        match (method, m.get("id")) {
            (None, Some(got)) if *got == json!(0) && !sent => {
                sent = true;
                message["id"] = json!(1);
                let initialized = json!({"jsonrpc": "2.0", "method": "notifications/initialized"});
                stdin.write_all(line(&initialized).as_bytes()).await?;
                stdin.write_all(line(&message).as_bytes()).await?;
                stdin.flush().await?;
            }
            (None, Some(got)) if *got == json!(1) && sent => break m,
            (Some("notifications/progress"), None) => progress(m),
            // A request of the server's (roots, sampling): this run has no chat to ask.
            (Some(_), Some(asked)) => {
                let no = error(asked.clone(), "no chat attached to a per-call run");
                stdin.write_all(line(&no).as_bytes()).await?;
                stdin.flush().await?;
            }
            _ => {}
        }
    };
    // Its stdin closes; it has its grace to exit off the answer's path.
    drop(stdin);
    scope.spawn_named("mcp hub per-call reap", reap(Some(child)));
    Ok(answer)
}

#[cfg(test)]
#[path = "hub_tests.rs"]
mod tests;
