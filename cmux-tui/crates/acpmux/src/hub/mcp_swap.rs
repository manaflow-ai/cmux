//! Part of `Hub`; see `hub/mod.rs`. A running Claude Code chat moves onto a user MCP server's new
//! registration in place: a server the person's `~/.claude.json` now reaches by URL (the host's
//! tool-hub registration) replaces the stdio copy the chat started with, and that copy
//! ends.
//!
//! Claude Code reads its MCP registrations once, at its start, and a stdio server's death is final
//! to it (it reconnects only the other transports; `mcp_reconnect` starts the same config again,
//! never reading the file). So when a host switched a server to the hub, every chat started before
//! kept its own stdio process until it ended, and a coordinator lives for days:
//! one agent host, 2026-11-29 08:0xZ, 42 MCP server processes, 959 MB PSS, all from chats started
//! before the switch (the health report's `left_over` count).
//!
//! Claude Code's `mcp_set_servers` control request swaps a server in a running process with no
//! model turn (measured on 2.1.332, 2026-11-29): the set it gives replaces the set an earlier one
//! gave (a name left out is removed, and a user server it shadowed is not restored) and never
//! touches the `--mcp-config` servers (acpmux's own); a name of a user server is shadowed by it,
//! whose process stays running, unreaped, and may then be ended (the next call is answered by the
//! new one). So each pass, for each live Claude Code chat:
//!
//! - its `.claude.json` (the harness's `CLAUDE_CONFIG_DIR`, else its `HOME`) is read once per
//!   change: a pass with no URL-registered user server asks nothing;
//! - its `mcp_status` names the user servers it runs over stdio; each whose registration is now a
//!   URL is set, with every server set before that is still not acpmux's own (a `--mcp-config`
//!   name: [`crate::agent_tools::mcp_config_path`]) and still URL-registered, so none is dropped:
//!   the set is computed from the chat itself, not from what this daemon remembers, and a
//!   restarted daemon sends the same one;
//! - once Claude Code added it, the shadowed process (a direct child of the harness whose argv
//!   is exactly the old config's command and args, `tree::argv`) is sent SIGTERM.
//!
//! A turn that runs refuses the swap ([`crate::claude_stdio::MCP_SWAP_BUSY`]): a call on the old
//! server would lose its answer; the next pass tries again. An agent host before this build
//! answers `mcp_status` `method_not_found`: when a server its harness started with is in none of
//! its configs now (`LaunchServers::dropped_from`), its chat restarts once quiet
//! (`Hub::respawn_when_quiet`, under every gate of an idle exit), and its resume reads them again.

#![cfg(unix)]

use super::*;
use crate::claude_stdio::{MCP_SET_SERVERS, MCP_STATUS, MCP_SWAP_BUSY};
use serde_json::Map;
use std::time::SystemTime;

/// How often live chats are looked at. A pass with nothing changed is a `stat` per chat.
const SWEEP_EVERY: std::time::Duration = std::time::Duration::from_secs(60);
/// How long Claude Code has to answer `mcp_status`.
const STATUS_WITHIN: std::time::Duration = std::time::Duration::from_secs(10);
/// How long Claude Code has to connect the servers set: an http one is dialed.
const SET_WITHIN: std::time::Duration = std::time::Duration::from_secs(30);

/// What one chat's last look found, so a pass with nothing new asks it nothing: the agent it
/// looked at, the config it read and that file's modification time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SwapSeen {
    generation: u64,
    config: PathBuf,
    modified: Option<SystemTime>,
}

/// What one pass did, for its log line and the tests.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct SwapPass {
    /// Servers moved onto their new registration.
    pub(crate) swapped: usize,
    /// Shadowed stdio processes ended.
    pub(crate) ended: usize,
    /// Chats in a turn, tried again next pass.
    pub(crate) busy: usize,
    /// Chats whose agent host cannot swap (a build before this one), marked to restart once quiet.
    pub(crate) old_hosts: usize,
}

/// One chat's swap: the servers to set, and the old stdio launch (command, args) of each name
/// moved now.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct SwapPlan {
    pub(crate) servers: Map<String, Value>,
    pub(crate) moved: Vec<(String, String, Vec<String>)>,
}

impl Hub {
    /// Every [`SWEEP_EVERY`] while live sessions exist (parked with zero wakeups while none
    /// exist), move live Claude Code chats onto their user servers' new registrations.
    pub(super) fn sweep_mcp_swaps(self: &Arc<Self>) {
        let hub = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("mcp-swap-sweep", async move {
            mcp_swap_loop_with(hub, SWEEP_EVERY, |hub, seen| async move {
                hub.swap_moved_servers(seen).await
            })
            .await;
        });
    }

    /// One pass over the live chats; `seen` keeps what each one's last look found.
    pub(crate) async fn swap_moved_servers(
        self: &Arc<Self>,
        seen: &mut HashMap<String, SwapSeen>,
    ) -> SwapPass {
        let mut pass = SwapPass::default();
        for session in self.live_session_handles() {
            if self.stopping.load(Ordering::SeqCst) {
                break;
            }
            self.swap_one(&session, seen, &mut pass).await;
        }
        let live: HashSet<String> =
            self.live_session_handles().into_iter().map(|s| s.id.clone()).collect();
        seen.retain(|id, _| live.contains(id));
        pass
    }

    async fn swap_one(
        self: &Arc<Self>,
        session: &Arc<Session>,
        memo: &mut HashMap<String, SwapSeen>,
        pass: &mut SwapPass,
    ) {
        let Some(child) = session.child.lock().await.clone() else { return };
        let Some(pid) = child.pid else { return };
        if !child.is_alive().await {
            return;
        }
        let meta = session.meta();
        if meta.remote_origin {
            return;
        }
        let kind = {
            let cfg = self.config.read().await;
            super::resolve::session_profile_for_meta(&cfg, &meta).map(|p| p.kind)
        };
        if kind != Ok(crate::config::HarnessKind::ClaudeStdio) {
            return;
        }
        let known = memo.get(&session.id).cloned();
        let config = match known.as_ref().filter(|k| k.generation == child.generation) {
            Some(k) => Some(k.config.clone()),
            None => tokio::task::spawn_blocking(move || harness_config(pid)).await.ok().flatten(),
        };
        let Some(config) = config else { return };
        let read = {
            let config = config.clone();
            tokio::task::spawn_blocking(move || {
                let modified = std::fs::metadata(&config).and_then(|m| m.modified()).ok();
                (modified, user_servers(&config))
            })
        };
        let Ok((modified, user)) = read.await else { return };
        let seen = SwapSeen { generation: child.generation, config, modified };
        if known.as_ref() == Some(&seen) {
            return;
        }
        let mut done = || {
            memo.insert(session.id.clone(), seen.clone());
        };
        if !user.values().any(by_url) {
            return done();
        }
        let params = json!({"sessionId": meta.agent_session_id});
        let status = match child.request_within(MCP_STATUS, params, STATUS_WITHIN).await {
            Some(Ok(status)) => status,
            Some(Err(e)) if e.code == RpcError::method_not_found(MCP_STATUS).code => {
                // A host before this build cannot swap: its chat restarts once quiet when a server
                // it started with is registered no more, and its resume reads the file again.
                let was = child.launch.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let kind = crate::config::HarnessKind::ClaudeStdio;
                let now = crate::sidecar_census::LaunchServers::read_live(
                    pid,
                    meta.cwd.clone(),
                    "claude".to_owned(),
                    kind,
                )
                .await;
                if was.zip(now).is_some_and(|(was, now)| was.dropped_from(&now)) {
                    tracing::info!(session = %session.id, "MCP server moved: restart once quiet");
                    self.respawn_when_quiet(session);
                    pass.old_hosts += 1;
                }
                return done();
            }
            // No answer in time, or Claude Code's error: the next pass asks again.
            _ => return,
        };
        let own = own_servers(&crate::config::home(), &session.id);
        let Some(plan) = plan(&status, &user, &own) else { return done() };
        let params = json!({"sessionId": meta.agent_session_id, "servers": plan.servers});
        let answer = match child.request_within(MCP_SET_SERVERS, params, SET_WITHIN).await {
            Some(Ok(answer)) => answer,
            Some(Err(e)) => {
                let reason = e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str);
                if reason == Some(MCP_SWAP_BUSY) {
                    pass.busy += 1;
                } else {
                    tracing::warn!(session = %session.id, "mcp_set_servers failed: {}", e.message);
                }
                return;
            }
            None => return,
        };
        // The same agent must still be the chat's: a replaced one's children are not this one's.
        if !session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &child)) {
            return;
        }
        let errors = answer.get("errors").and_then(Value::as_object);
        let mut failed = false;
        let mut ends = Vec::new();
        for (name, command, args) in plan.moved {
            if let Some(why) = errors.and_then(|e| e.get(&name)) {
                tracing::warn!(session = %session.id, server = %name, "mcp_set_servers did not take it: {why}");
                failed = true;
                continue;
            }
            tracing::info!(session = %session.id, server = %name, "MCP server moved onto its new registration");
            pass.swapped += 1;
            let mut argv = vec![command];
            argv.extend(args);
            ends.push(argv);
        }
        if !ends.is_empty() {
            let ended = tokio::task::spawn_blocking(move || end_shadowed(pid, &ends)).await;
            pass.ended += ended.unwrap_or(0);
        }
        if !failed {
            done();
        }
    }
}

/// Whether a registration reaches its server by URL (http, sse).
fn by_url(server: &Value) -> bool {
    server.get("url").and_then(Value::as_str).is_some_and(|u| !u.is_empty())
}

/// The `.claude.json` the harness `pid` reads: in its `CLAUDE_CONFIG_DIR`, else its `HOME`, from
/// the environment it was started with. None when that cannot be read (another user's process,
/// one that ended) or the process is not Claude Code's (its argv names no `claude`).
fn harness_config(pid: u32) -> Option<PathBuf> {
    let argv = crate::agent_host::tree::argv(pid)?;
    if !argv.iter().any(|a| a.contains("claude")) {
        return None;
    }
    let env = crate::agent_host::tree::environ(pid)?;
    let get = |k: &str| {
        env.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone()).filter(|v| !v.is_empty())
    };
    match get("CLAUDE_CONFIG_DIR") {
        Some(dir) => Some(PathBuf::from(dir).join(".claude.json")),
        None => get("HOME").map(|h| PathBuf::from(h).join(".claude.json")),
    }
}

/// The user-scope `mcpServers` of a `.claude.json`; empty when it is missing or does not parse.
pub(crate) fn user_servers(config: &Path) -> Map<String, Value> {
    std::fs::read(config)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.get("mcpServers").and_then(Value::as_object).cloned())
        .unwrap_or_default()
}

/// The names of acpmux's own servers for `session` (its `--mcp-config` file): never set here.
fn own_servers(home: &Path, session: &str) -> HashSet<String> {
    user_servers(&crate::agent_tools::mcp_config_path(home, session)).keys().cloned().collect()
}

/// What to set from `status` (Claude Code's `mcp_status` answer), given the user registrations
/// `user` now and acpmux's own server names `own`: every user server it runs over stdio that is
/// now registered by URL, plus each server set before (dynamic, not acpmux's) that still is. None
/// when nothing moves.
pub(crate) fn plan(
    status: &Value,
    user: &Map<String, Value>,
    own: &HashSet<String>,
) -> Option<SwapPlan> {
    let rows = status.get("mcpServers").and_then(Value::as_array)?;
    let mut out = SwapPlan::default();
    for row in rows {
        let Some(name) = row.get("name").and_then(Value::as_str) else { continue };
        let Some(now) = user.get(name).filter(|s| by_url(s)) else { continue };
        let scope = row.get("scope").and_then(Value::as_str);
        let config = row.get("config");
        let stdio = row.get("transport").and_then(Value::as_str) == Some("stdio")
            || config.and_then(|c| c.get("command")).is_some();
        match scope {
            Some("user") if stdio => {
                let Some(command) = config.and_then(|c| c.get("command")).and_then(Value::as_str)
                else {
                    continue;
                };
                let args = config
                    .and_then(|c| c.get("args"))
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                    .unwrap_or_default();
                out.moved.push((name.to_owned(), command.to_owned(), args));
                out.servers.insert(name.to_owned(), now.clone());
            }
            Some("dynamic") if !own.contains(name) => {
                out.servers.insert(name.to_owned(), now.clone());
            }
            _ => {}
        }
    }
    (!out.moved.is_empty()).then_some(out)
}

/// SIGTERM each direct child of `pid` whose argv is exactly one of `argvs`; how many.
fn end_shadowed(pid: u32, argvs: &[Vec<String>]) -> usize {
    let Some(under) = crate::agent_host::tree::under(pid) else { return 0 };
    let mut ended = 0;
    for p in under.iter().filter(|p| p.ppid == pid) {
        if crate::agent_host::tree::argv(p.pid).is_some_and(|a| argvs.contains(&a)) {
            // SAFETY: kill takes a pid and a signal; a pid that ended in between is ESRCH.
            if unsafe { libc::kill(p.pid as libc::pid_t, libc::SIGTERM) } == 0 {
                ended += 1;
            }
        }
    }
    ended
}

pub(super) async fn mcp_swap_loop_with<F, Fut>(
    weak: std::sync::Weak<Hub>,
    period: std::time::Duration,
    mut run_pass: F,
) where
    F: FnMut(Arc<Hub>, &mut HashMap<String, SwapSeen>) -> Fut,
    Fut: std::future::Future<Output = SwapPass>,
{
    let mut every = tokio::time::interval(period);
    every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut seen = HashMap::new();
    loop {
        let parked_wake = {
            let Some(hub) = weak.upgrade() else { return };
            if hub.stopping.load(Ordering::SeqCst) {
                return;
            }
            (!hub.has_live_sessions()).then(|| hub.live_session_wake.clone())
        };
        if let Some(wake) = parked_wake {
            let notified = wake.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let still_idle = {
                let Some(hub) = weak.upgrade() else { return };
                !hub.stopping.load(Ordering::SeqCst) && !hub.has_live_sessions()
            };
            if still_idle {
                seen.clear();
                notified.await;
                every.reset_immediately();
                continue;
            }
        }
        every.tick().await;
        let Some(hub) = weak.upgrade() else { return };
        if hub.stopping.load(Ordering::SeqCst) {
            return;
        }
        if !hub.has_live_sessions() {
            seen.clear();
            continue;
        }
        let pass = run_pass(hub, &mut seen).await;
        if pass != SwapPass::default() {
            tracing::info!(
                swapped = pass.swapped,
                ended = pass.ended,
                busy = pass.busy,
                old_hosts = pass.old_hosts,
                "live chats moved onto their MCP servers' new registrations"
            );
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "mcp_swap_tests.rs"]
mod tests;
