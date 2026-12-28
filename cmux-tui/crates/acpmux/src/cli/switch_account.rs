//! `acpmux switch-account` / `cmux agent switch-account`: manual, ToS-kosher account switching
//! and baton-passing across Claude, Codex/ChatGPT, and Antigravity/Gemini (including owner-forwarded
//! peer and Cloud V3 chats).
//!
//! 100% manual / caller-initiated: never switches accounts automatically in the background.
//! Uses only cmux's official `_acpmux/chat/route.set`, `acp.session.fork`, `session/prompt`,
//! and cmux app tab actions (`agent.openSessionTab`, `tab.close`).

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use anyhow::{Context as _, Result, anyhow, bail};
use clap::Args;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::cli::accounts::{self, AccountEntry};
use crate::cli::output::{HELD_IN_INBOX, PromptId, print_json, queue_prompt};
use crate::client::{Client, DaemonError};
use crate::rpc::method;

/// Daemon feature advertised when `_acpmux/chat/route.set` accepts `stopWork: true`.
pub const CHAT_ROUTE_STOP_WORK_FEATURE: &str = "chatRouteStopWork";
/// Wire error reason returned by `_acpmux/chat/route.set` when switching across isolated account homes.
pub const ACCOUNT_HOME_MISMATCH_REASON: &str = "route.account_home_mismatch";
/// Wire error reason returned when a connected peer runs an older build without `peerAccounts`.
const PEER_ACCOUNTS_UNSUPPORTED_REASON: &str = "peer.accounts_unsupported";

/// Arguments for `acpmux switch-account` / `cmux agent switch-account`.
#[derive(Args, Debug, Clone, Default, PartialEq, Eq)]
pub struct SwitchAccountArgs {
    /// Sessions to switch (ids, names, handles, `@`, or `HOST/SESSION` for peer / Cloud V3 chats).
    /// Omit when selecting sessions via `--from`, `--pane`, or `--only-quota-blocked`.
    pub sessions: Vec<String>,
    /// Target account (`routeId`, email, or label; or `default` to clear a chat override).
    #[arg(long, value_name = "ROUTE_ID|EMAIL")]
    pub to: String,
    /// When a switch forks across isolated account homes, open the new session in the old tab's
    /// pane and close the old tab without stealing focus.
    #[arg(long)]
    pub replace_tab: bool,
    /// Wake the switched/forked session immediately so it resumes without waiting in an inbox hold.
    #[arg(long)]
    pub wake: bool,
    /// Custom resume prompt text to send with `--wake`.
    #[arg(long, value_name = "TEXT", requires = "wake")]
    pub wake_prompt: Option<String>,
    /// Select or filter live sessions currently running on this account (`routeId`, email, or label).
    #[arg(long, value_name = "ROUTE|EMAIL")]
    pub from: Option<String>,
    /// Select live chat sessions open in this pane id (and use as fallback pane for `--replace-tab`).
    #[arg(long, value_name = "PANE")]
    pub pane: Option<String>,
    /// Only switch sessions currently blocked on a provider usage/quota limit or disabled account.
    #[arg(long)]
    pub only_quota_blocked: bool,
    /// Apply the switch after any running turn ends instead of cancelling/stopping work immediately.
    #[arg(long)]
    pub after_turn: bool,
    /// Scope batch selection or target account lookup to a connected peer / Cloud V3 machine.
    #[arg(long, value_name = "PEER")]
    pub peer: Option<String>,
}

/// One open conversation tab discovered in the cmux app snapshot/topology.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConversationTab {
    pub tab_id: String,
    pub pane_id: Option<String>,
    pub workspace_id: Option<String>,
    pub session_id: String,
}

impl ConversationTab {
    /// Whether this tab shows `routed_session_id` (matching bare IDs, `acp:` prefixes, or `peer/id`).
    pub fn matches_session(&self, routed_session_id: &str) -> bool {
        let tab_sid = strip_acp_prefix(&self.session_id);
        let want = strip_acp_prefix(routed_session_id);
        if tab_sid == want {
            return true;
        }
        if let Some((_, bare)) = want.split_once('/')
            && tab_sid == bare
        {
            return true;
        }
        if let Some((_, bare)) = tab_sid.split_once('/')
            && bare == want
        {
            return true;
        }
        false
    }
}

/// Result of switching one session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchItemResult {
    pub old_session_id: String,
    pub session_id: String,
    pub new_session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub to_route_id: Option<String>,
    /// `"in_place"` or `"forked"`.
    pub mode: String,
    pub applied: String,
    pub tab_replaced: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub opened_tab_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub closed_tab_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tab_warning: Option<String>,
    pub woken: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wake_prompt_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wake_state: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wake_warning: Option<String>,
}

/// One per-session failure recorded during switch-account execution.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchItemError {
    pub session_id: String,
    pub error: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// Overall report returned by `switch-account` (CLI `--json` and MCP).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchAccountReport {
    pub to: String,
    pub matched: usize,
    pub succeeded: usize,
    pub failed: usize,
    pub results: Vec<SwitchItemResult>,
    pub errors: Vec<SwitchItemError>,
}

/// App tab operations needed by `--pane` and `--replace-tab`.
pub trait TabOps {
    fn conversation_tabs(&self) -> Result<Vec<ConversationTab>>;
    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> Result<Option<String>>;
    fn close_tab(&self, tab_id: &str) -> Result<()>;
}

/// Default `TabOps` for `acpmux` CLI: delegates to the installed `cmux` CLI.
pub struct CmuxCliTabOps;

const TAB_OP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

impl CmuxCliTabOps {
    fn run_cmux_json(args: &[&str]) -> Result<Value> {
        let binary = crate::login_env::cmux_cli();
        let out = cmux_process::Command::new(&binary)
            .arg("--json")
            .args(args)
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::piped())
            .output_within(TAB_OP_TIMEOUT)
            .with_context(|| format!("cannot run {} {}", binary.display(), args.join(" ")))?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        if !out.status.success() {
            let msg = stderr.trim();
            let msg = if msg.is_empty() { stdout.trim() } else { msg };
            bail!("cmux {} failed: {msg}", args.join(" "));
        }
        stdout
            .lines()
            .rev()
            .find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
            .ok_or_else(|| anyhow!("cmux {} returned non-JSON output", args.join(" ")))
    }
}

impl TabOps for CmuxCliTabOps {
    fn conversation_tabs(&self) -> Result<Vec<ConversationTab>> {
        let snapshot = Self::run_cmux_json(&["agents", "snapshot"])?;
        Ok(parse_conversation_tabs(&snapshot))
    }

    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> Result<Option<String>> {
        let mut args = vec!["agent", "open-tab", session, "--target", pane];
        if let Some(host) = host {
            args.extend(["--host", host]);
        }
        let reply = Self::run_cmux_json(&args)?;
        Ok(extract_opened_tab_id(&reply))
    }

    fn close_tab(&self, tab_id: &str) -> Result<()> {
        Self::run_cmux_json(&["tab", tab_id, "close"])?;
        Ok(())
    }
}

/// Abstract daemon transport so the full switch/fork/wake/batch flow is unit-tested hermetically.
pub trait SwitchTransport {
    fn daemon_lists(&self, feature: &str) -> bool;
    fn request<'a>(
        &'a self,
        method: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>>;
    fn resolve_session<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>>;
    fn wake_session<'a>(
        &'a self,
        session_id: &'a str,
        text: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>>;
}

/// Real daemon transport backed by `Arc<Client>`.
pub struct DaemonSwitchTransport {
    pub client: Arc<Client>,
}

impl SwitchTransport for DaemonSwitchTransport {
    fn daemon_lists(&self, feature: &str) -> bool {
        self.client.daemon_lists(feature)
    }

    fn request<'a>(
        &'a self,
        method: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        Box::pin(async move { self.client.request(method, params).await })
    }

    fn resolve_session<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>> {
        Box::pin(async move {
            let info = crate::cli::run::session_info(&self.client, key, true).await?;
            let id = crate::resolve::routed_id(&info)?;
            Ok((id, info))
        })
    }

    fn wake_session<'a>(
        &'a self,
        session_id: &'a str,
        text: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>> {
        Box::pin(async move {
            // `class: "block"` has deadline_ms() == 0 so the daemon wakes the chat immediately
            // instead of holding the resume prompt in a 15m result inbox window.
            let mut prompt = PromptId::new(None);
            prompt.class = Some("block".to_owned());
            let prompt_id = prompt.id.clone();
            let accepted =
                queue_prompt(self.client.clone(), session_id, text, false, None, &prompt).await?;
            Ok((prompt_id, accepted))
        })
    }
}

/// Extract open conversation tabs from either a composed `agents snapshot` or raw `snapshot.get`.
pub fn parse_conversation_tabs(snapshot: &Value) -> Vec<ConversationTab> {
    let mut tabs = Vec::new();
    let mut seen = HashSet::new();

    // 1. Flat `tabs[]` array produced by `cmux agents snapshot`.
    for tab in snapshot.get("tabs").and_then(Value::as_array).into_iter().flatten() {
        let Some(tab_id) = non_empty(tab, "id") else { continue };
        let Some(session_id) = non_empty(tab, "agent_session") else { continue };
        if seen.insert(tab_id.to_owned()) {
            tabs.push(ConversationTab {
                tab_id: tab_id.to_owned(),
                pane_id: non_empty(tab, "pane_id").map(str::to_owned),
                workspace_id: non_empty(tab, "workspace_id").map(str::to_owned),
                session_id: strip_acp_prefix(session_id).to_owned(),
            });
        }
    }

    // 2. Nested `topology` produced by `snapshot.get` (`workspaces -> panes -> tabs`).
    let topology = snapshot.get("topology").unwrap_or(snapshot);
    visit_topology_tabs(topology, None, None, &mut seen, &mut tabs);
    tabs
}

fn visit_topology_tabs(
    value: &Value,
    workspace_id: Option<&str>,
    pane_id: Option<&str>,
    seen: &mut HashSet<String>,
    out: &mut Vec<ConversationTab>,
) {
    match value {
        Value::Object(obj) => {
            let ws = obj
                .get("workspace_id")
                .and_then(Value::as_str)
                .or_else(|| {
                    obj.get("id").and_then(Value::as_str).filter(|id| id.starts_with("ws_"))
                })
                .or(workspace_id);
            let pane = obj
                .get("pane_id")
                .and_then(Value::as_str)
                .or_else(|| {
                    obj.get("id").and_then(Value::as_str).filter(|id| id.starts_with("pane_"))
                })
                .or(pane_id);
            if let (Some(tab_id), Some(session_id)) = (
                obj.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()),
                obj.get("agent_session").and_then(Value::as_str).filter(|s| !s.is_empty()),
            ) && seen.insert(tab_id.to_owned())
            {
                out.push(ConversationTab {
                    tab_id: tab_id.to_owned(),
                    pane_id: pane.map(str::to_owned),
                    workspace_id: ws.map(str::to_owned),
                    session_id: strip_acp_prefix(session_id).to_owned(),
                });
            }
            for child in obj.values() {
                visit_topology_tabs(child, ws, pane, seen, out);
            }
        }
        Value::Array(items) => {
            for item in items {
                visit_topology_tabs(item, workspace_id, pane_id, seen, out);
            }
        }
        _ => {}
    }
}

/// Extract the opened tab id from `agent.openSessionTab` / `cmux agent open-tab --json`.
pub fn extract_opened_tab_id(reply: &Value) -> Option<String> {
    for ptr in [
        "/tab_id",
        "/tabId",
        "/tab",
        "/value/tab_id",
        "/value/tabId",
        "/result/tab_id",
        "/result/tabId",
    ] {
        if let Some(id) = reply.pointer(ptr).and_then(Value::as_str).filter(|s| !s.is_empty()) {
            return Some(id.to_owned());
        }
    }
    None
}

/// Inspect a `DaemonError` for `data.reason` and optional `data.targetRouteId`.
fn daemon_error_parts(err: &anyhow::Error) -> (Option<String>, Option<Option<String>>) {
    let Some(daemon) = err.downcast_ref::<DaemonError>() else {
        return (None, None);
    };
    let Some(data) = daemon.0.data.as_ref() else {
        return (None, None);
    };
    let reason = data.get("reason").and_then(Value::as_str).map(str::to_owned);
    let target_route = data
        .as_object()
        .and_then(|o| o.get("targetRouteId"))
        .map(|v| v.as_str().filter(|s| !s.is_empty()).map(str::to_owned));
    (reason, target_route)
}

fn strip_acp_prefix(s: &str) -> &str {
    s.strip_prefix("acp:").unwrap_or(s)
}

fn non_empty<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

/// Extract the owning peer (if any) and normalized routed session id (`PEER/ID` for peer chats).
fn session_peer_and_routed_id(sid: &str, info: &Value) -> (Option<String>, String) {
    if let Some((peer, _)) = sid.split_once('/')
        && !peer.is_empty()
    {
        return (Some(peer.to_owned()), sid.to_owned());
    }
    if let Some(peer) = non_empty(info, "peer").or_else(|| non_empty(info, "host")) {
        return (Some(peer.to_owned()), format!("{peer}/{sid}"));
    }
    (None, sid.to_owned())
}

enum PeerAccountsFetch {
    Ok(Value),
    Unsupported,
    Err { message: String, reason: Option<String> },
}

async fn fetch_peer_accounts<'a>(
    cache: &'a mut HashMap<String, PeerAccountsFetch>,
    transport: &dyn SwitchTransport,
    peer_name: &str,
) -> &'a PeerAccountsFetch {
    if !cache.contains_key(peer_name) {
        let entry = match transport.request(method::MUX_ACCOUNTS, json!({"peer": peer_name})).await
        {
            Ok(reply) => PeerAccountsFetch::Ok(reply),
            Err(err) => {
                let (reason, _) = daemon_error_parts(&err);
                if reason.as_deref() == Some(PEER_ACCOUNTS_UNSUPPORTED_REASON) {
                    PeerAccountsFetch::Unsupported
                } else {
                    PeerAccountsFetch::Err { message: err.to_string(), reason }
                }
            }
        };
        cache.insert(peer_name.to_owned(), entry);
    }
    &cache[peer_name]
}

fn resolve_from_account(
    accounts: &[AccountEntry],
    from_query: &str,
    to_query: &str,
) -> Result<AccountEntry> {
    let to_family_hint =
        accounts::resolve_account(accounts, to_query, None).ok().map(|a| a.family.clone());
    accounts::resolve_account(accounts, from_query, to_family_hint.as_deref())
        .or_else(|_| accounts::resolve_account(accounts, from_query, None))
        .cloned()
}

/// Resolve `--to` into `(routeId_or_none_for_default, display_label)`.
///
/// When `peer_name` is `Some(peer)`, errors name that peer and the resolved account must be
/// enabled and signed in on that peer (strictly fail-closed).
fn resolve_target_route(
    accounts: &[AccountEntry],
    to: &str,
    family_hint: Option<&str>,
    peer_name: Option<&str>,
) -> Result<(Option<String>, String)> {
    let trimmed = to.trim();
    if trimmed.is_empty() {
        bail!("--to cannot be empty");
    }
    match accounts::resolve_account(accounts, trimmed, family_hint) {
        Ok(acct) => {
            if let Some(peer) = peer_name {
                if !acct.enabled {
                    bail!("account {:?} is disabled on peer {peer:?}", acct.route_id);
                }
                if !acct.signed_in {
                    bail!(
                        "account {:?} is not signed in on peer {peer:?}; sign it in on {peer:?} before switching",
                        acct.route_id
                    );
                }
            }
            Ok((Some(acct.route_id.clone()), acct.route_id.clone()))
        }
        Err(_) if trimmed.eq_ignore_ascii_case("default") => {
            if let Some(peer) = peer_name
                && let Some(fam) = family_hint
                && let Some(default_acct) = accounts.iter().find(|a| a.family == fam && a.default)
            {
                if !default_acct.enabled {
                    bail!(
                        "default {fam} account {:?} is disabled on peer {peer:?}",
                        default_acct.route_id
                    );
                }
                if !default_acct.signed_in {
                    bail!(
                        "default {fam} account {:?} is not signed in on peer {peer:?}; sign it in on {peer:?} before switching",
                        default_acct.route_id
                    );
                }
            }
            Ok((None, "default".to_owned()))
        }
        Err(err) => {
            if let Some(peer) = peer_name {
                bail!("on peer {peer:?}: {err}");
            }
            Err(err)
        }
    }
}

/// Execute `switch-account` with injected transport and tab operations.
pub async fn execute_with_ops(
    transport: &dyn SwitchTransport,
    tab_ops: &dyn TabOps,
    args: &SwitchAccountArgs,
) -> Result<SwitchAccountReport> {
    if args.to.trim().is_empty() {
        bail!("--to <ROUTE_ID|EMAIL> is required");
    }
    let explicit_peer = match &args.peer {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                bail!("--peer must be a non-empty peer name");
            }
            Some(trimmed.to_owned())
        }
        None => None,
    };
    if args.sessions.is_empty()
        && args.from.is_none()
        && args.pane.is_none()
        && !args.only_quota_blocked
    {
        bail!(
            "specify one or more SESSIONs, or a batch filter (--from, --pane, --only-quota-blocked)"
        );
    }

    // Load local accounts/routes/sessions up front for local resolution and batch filtering.
    let sessions_reply = transport
        .request(method::MUX_SESSIONS, json!({"excludeStatus": ["closed"]}))
        .await
        .unwrap_or_else(|_| json!({"sessions": []}));
    let (local_accounts, local_bindings) = match (
        transport.request(method::MUX_ACCOUNTS, json!({})).await,
        transport.request(method::MUX_ROUTE_LIST, json!({})).await,
    ) {
        (Ok(accts), Ok(routes)) => {
            let bindings = routes.get("bindings").cloned().unwrap_or(Value::Null);
            let entries = accounts::collect_local_accounts(&accts, &routes, &sessions_reply, None);
            (entries, bindings)
        }
        _ => (Vec::new(), Value::Null),
    };

    fn load_tabs<'a>(
        cache: &'a mut Option<Result<Vec<ConversationTab>, String>>,
        tab_ops: &dyn TabOps,
    ) -> Result<&'a [ConversationTab], String> {
        match cache.get_or_insert_with(|| tab_ops.conversation_tabs().map_err(|e| e.to_string())) {
            Ok(tabs) => Ok(tabs.as_slice()),
            Err(err) => Err(err.clone()),
        }
    }

    // Load open conversation tabs lazily when `--pane` or `--replace-tab` is requested.
    let mut tabs_cache: Option<Result<Vec<ConversationTab>, String>> = None;
    // Cache `_acpmux/accounts {"peer": peer}` per peer during one execution.
    let mut peer_accounts_cache: HashMap<String, PeerAccountsFetch> = HashMap::new();

    // Build the candidate list of `(routed_session_id, session_summary)`.
    let mut candidates: Vec<(String, Value)> = Vec::new();
    let mut seen_ids = HashSet::new();

    if !args.sessions.is_empty() {
        for raw_key in &args.sessions {
            let lookup_key = match &explicit_peer {
                Some(p) if !raw_key.contains('/') => format!("{p}/{raw_key}"),
                _ => raw_key.clone(),
            };
            let (raw_id, info) = transport.resolve_session(&lookup_key).await?;
            let (session_peer, routed_id) = session_peer_and_routed_id(&raw_id, &info);
            if let Some(want_peer) = &explicit_peer
                && session_peer.as_deref() != Some(want_peer.as_str())
            {
                match session_peer {
                    Some(other) => {
                        bail!("session {routed_id:?} is on peer {other:?}, not {want_peer:?}")
                    }
                    None => bail!("session {routed_id:?} is local, not on peer {want_peer:?}"),
                }
            }
            if seen_ids.insert(routed_id.clone()) {
                candidates.push((routed_id, info));
            }
        }
    } else {
        for session in
            sessions_reply.get("sessions").and_then(Value::as_array).into_iter().flatten()
        {
            if session.get("status").and_then(Value::as_str) == Some("closed") {
                continue;
            }
            if session.get("ephemeral").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let Some(raw_id) = non_empty(session, "sessionId").or_else(|| non_empty(session, "id"))
            else {
                continue;
            };
            let (peer, routed) = session_peer_and_routed_id(raw_id, session);
            if let Some(want_peer) = &explicit_peer
                && peer.as_deref() != Some(want_peer.as_str())
            {
                continue;
            }
            if seen_ids.insert(routed.clone()) {
                candidates.push((routed, session.clone()));
            }
        }
    }

    // Filter by `--pane` when specified (and when selecting sessions or filtering positional ones).
    if let Some(pane_selector) = &args.pane
        && args.sessions.is_empty()
    {
        let tabs = load_tabs(&mut tabs_cache, tab_ops)
            .map_err(|e| anyhow!("--pane {pane_selector:?} could not read open tabs: {e}"))?;
        let pane_tabs: Vec<&ConversationTab> = tabs
            .iter()
            .filter(|t| {
                t.pane_id.as_deref() == Some(pane_selector.as_str())
                    || t.tab_id == pane_selector.as_str()
            })
            .collect();
        candidates.retain(|(sid, _)| pane_tabs.iter().any(|t| t.matches_session(sid)));
    }

    // Filter by `--only-quota-blocked`.
    if args.only_quota_blocked {
        candidates.retain(|(_, info)| accounts::is_quota_blocked(info));
    }

    // Filter by `--from` (resolving against the peer's accounts for peer chats, local accounts for
    // local chats).
    if let Some(from_query) = &args.from {
        if let Some(peer_name) = &explicit_peer {
            let peer_entries =
                match fetch_peer_accounts(&mut peer_accounts_cache, transport, peer_name).await {
                    PeerAccountsFetch::Ok(reply) => Some(accounts::collect_accounts_for_host(
                        reply,
                        &Value::Null,
                        &sessions_reply,
                        Some(peer_name),
                        None,
                    )),
                    PeerAccountsFetch::Unsupported => None,
                    PeerAccountsFetch::Err { message, .. } => bail!("{message}"),
                };
            let peer_from = match &peer_entries {
                Some(entries) => Some(
                    resolve_from_account(entries, from_query, &args.to)
                        .map_err(|err| anyhow!("on peer {peer_name:?}: {err}"))?,
                ),
                None => None,
            };
            let mut filtered = Vec::new();
            for (sid, info) in candidates {
                let fam = accounts::session_family(&info);
                if let Some(from_acct) = &peer_from
                    && !fam.is_empty()
                    && fam != from_acct.family
                {
                    continue;
                }
                let Ok(peer_routes) =
                    transport.request(method::MUX_ROUTE_LIST, json!({"sessionId": sid})).await
                else {
                    continue;
                };
                let target_from = match &peer_from {
                    Some(acct) => Some(acct.clone()),
                    None => {
                        let fallback = accounts::collect_peer_accounts(
                            &peer_routes,
                            &sessions_reply,
                            peer_name,
                            None,
                        );
                        resolve_from_account(&fallback, from_query, &args.to).ok()
                    }
                };
                let Some(from_acct) = target_from else { continue };
                let active_route = peer_routes
                    .pointer("/active/routeId")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                if active_route.as_deref() == Some(from_acct.route_id.as_str()) {
                    filtered.push((sid, info));
                }
            }
            candidates = filtered;
        } else {
            let has_peer_candidate =
                candidates.iter().any(|(sid, info)| session_peer_and_routed_id(sid, info).0.is_some());
            let local_from = resolve_from_account(&local_accounts, from_query, &args.to);
            if !has_peer_candidate {
                let from_acct = local_from?;
                let mut filtered = Vec::new();
                for (sid, info) in candidates {
                    let fam = accounts::session_family(&info);
                    if !fam.is_empty() && fam != from_acct.family {
                        continue;
                    }
                    let fast = accounts::session_route_id(&info, &local_bindings, &local_accounts);
                    let active_route = if fast.as_deref() == Some(from_acct.route_id.as_str()) {
                        fast
                    } else {
                        transport
                            .request(method::MUX_ROUTE_LIST, json!({"sessionId": sid}))
                            .await
                            .ok()
                            .and_then(|r| {
                                r.pointer("/active/routeId")
                                    .and_then(Value::as_str)
                                    .map(str::to_owned)
                            })
                            .or(fast)
                    };
                    if active_route.as_deref() == Some(from_acct.route_id.as_str()) {
                        filtered.push((sid, info));
                    }
                }
                candidates = filtered;
            } else {
                let mut any_resolved = local_from.is_ok();
                let mut filtered = Vec::new();
                for (sid, info) in candidates {
                    let (peer_opt, _) = session_peer_and_routed_id(&sid, &info);
                    if let Some(peer_name) = peer_opt {
                        let peer_accts_opt = match fetch_peer_accounts(
                            &mut peer_accounts_cache,
                            transport,
                            &peer_name,
                        )
                        .await
                        {
                            PeerAccountsFetch::Ok(reply) => Some(reply.clone()),
                            PeerAccountsFetch::Unsupported => None,
                            PeerAccountsFetch::Err { .. } => continue,
                        };
                        let Ok(peer_routes) = transport
                            .request(method::MUX_ROUTE_LIST, json!({"sessionId": sid}))
                            .await
                        else {
                            continue;
                        };
                        let peer_entries = match &peer_accts_opt {
                            Some(reply) => accounts::collect_accounts_for_host(
                                reply,
                                &peer_routes,
                                &sessions_reply,
                                Some(&peer_name),
                                None,
                            ),
                            None => accounts::collect_peer_accounts(
                                &peer_routes,
                                &sessions_reply,
                                &peer_name,
                                None,
                            ),
                        };
                        let Ok(from_acct) =
                            resolve_from_account(&peer_entries, from_query, &args.to)
                        else {
                            continue;
                        };
                        any_resolved = true;
                        let fam = accounts::session_family(&info);
                        if !fam.is_empty() && fam != from_acct.family {
                            continue;
                        }
                        let active_route = peer_routes
                            .pointer("/active/routeId")
                            .and_then(Value::as_str)
                            .map(str::to_owned);
                        if active_route.as_deref() == Some(from_acct.route_id.as_str()) {
                            filtered.push((sid, info));
                        }
                    } else if let Ok(from_acct) = &local_from {
                        let fam = accounts::session_family(&info);
                        if !fam.is_empty() && fam != from_acct.family {
                            continue;
                        }
                        let fast =
                            accounts::session_route_id(&info, &local_bindings, &local_accounts);
                        let active_route = if fast.as_deref() == Some(from_acct.route_id.as_str()) {
                            fast
                        } else {
                            transport
                                .request(method::MUX_ROUTE_LIST, json!({"sessionId": sid}))
                                .await
                                .ok()
                                .and_then(|r| {
                                    r.pointer("/active/routeId")
                                        .and_then(Value::as_str)
                                        .map(str::to_owned)
                                })
                                .or(fast)
                        };
                        if active_route.as_deref() == Some(from_acct.route_id.as_str()) {
                            filtered.push((sid, info));
                        }
                    }
                }
                if !any_resolved {
                    local_from?;
                }
                candidates = filtered;
            }
        }
    }

    let matched = candidates.len();
    let mut results = Vec::new();
    let mut errors = Vec::new();

    for (raw_sid, info) in candidates {
        let (peer, sid) = session_peer_and_routed_id(&raw_sid, &info);
        let family_from_info = {
            let f = accounts::session_family(&info);
            (!f.is_empty()).then_some(f)
        };

        // Resolve target route against peer's accounts/routes (for peer / Cloud V3 chats) or
        // local accounts (for local chats). Peer chats strictly check accounts on THAT peer via
        // `_acpmux/accounts {"peer": peer}` and never fall back to local accounts.
        let resolved_target = if let Some(peer_name) = &peer {
            let peer_accts_opt =
                match fetch_peer_accounts(&mut peer_accounts_cache, transport, peer_name).await {
                    PeerAccountsFetch::Ok(reply) => Some(reply.clone()),
                    PeerAccountsFetch::Unsupported => None,
                    PeerAccountsFetch::Err { message, reason } => {
                        errors.push(SwitchItemError {
                            session_id: sid,
                            error: message.clone(),
                            reason: reason.clone(),
                        });
                        continue;
                    }
                };
            match transport.request(method::MUX_ROUTE_LIST, json!({"sessionId": sid})).await {
                Ok(peer_routes) => {
                    let peer_family = peer_routes
                        .get("family")
                        .and_then(Value::as_str)
                        .map(accounts::normalize_family)
                        .or_else(|| family_from_info.clone());
                    let peer_accounts = match &peer_accts_opt {
                        Some(reply) => accounts::collect_accounts_for_host(
                            reply,
                            &peer_routes,
                            &sessions_reply,
                            Some(peer_name),
                            None,
                        ),
                        None => accounts::collect_peer_accounts(
                            &peer_routes,
                            &sessions_reply,
                            peer_name,
                            None,
                        ),
                    };
                    resolve_target_route(
                        &peer_accounts,
                        &args.to,
                        peer_family.as_deref(),
                        Some(peer_name),
                    )
                    .map(|(rid, label)| (rid, label, peer_family))
                }
                Err(err) => Err(err),
            }
        } else {
            // Confirm family from `_acpmux/route/list` if session summary lacked it.
            let family = if family_from_info.is_some() {
                family_from_info.clone()
            } else {
                transport
                    .request(method::MUX_ROUTE_LIST, json!({"sessionId": sid}))
                    .await
                    .ok()
                    .and_then(|r| {
                        r.get("family").and_then(Value::as_str).map(accounts::normalize_family)
                    })
            };
            resolve_target_route(&local_accounts, &args.to, family.as_deref(), None)
                .map(|(rid, label)| (rid, label, family))
        };

        let (target_route_id, target_label, session_family) = match resolved_target {
            Ok(v) => v,
            Err(err) => {
                let (reason, _) = daemon_error_parts(&err);
                errors.push(SwitchItemError { session_id: sid, error: err.to_string(), reason });
                continue;
            }
        };

        // Step 1: Attempt in-place switch via `_acpmux/chat/route.set`.
        let when = if args.after_turn { "after-turn" } else { "now" };
        let mut set_params = json!({
            "sessionId": sid,
            "routeId": target_route_id,
            "when": when,
        });
        if !args.after_turn && transport.daemon_lists(CHAT_ROUTE_STOP_WORK_FEATURE) {
            set_params["stopWork"] = json!(true);
        }

        let switched = match transport.request(method::MUX_CHAT_ROUTE_SET, set_params).await {
            Ok(reply) => {
                let applied =
                    reply.get("applied").and_then(Value::as_str).unwrap_or(when).to_owned();
                Ok((sid.clone(), "in_place".to_owned(), applied, target_route_id.clone()))
            }
            Err(err) => {
                let (reason, mismatch_target) = daemon_error_parts(&err);
                if reason.as_deref() == Some(ACCOUNT_HOME_MISMATCH_REASON) {
                    // Step 2: Isolated account home — baton-pass via live `acp.session.fork`.
                    let fork_route = mismatch_target.unwrap_or_else(|| target_route_id.clone());
                    let fork_params = json!({
                        "sessionId": sid,
                        "live": true,
                        "routeId": fork_route,
                    });
                    match transport.request(method::ACP_SESSION_FORK, fork_params).await {
                        Ok(fork_reply) => {
                            let Some(raw_new_id) =
                                fork_reply.get("sessionId").and_then(Value::as_str)
                            else {
                                errors.push(SwitchItemError {
                                    session_id: sid,
                                    error: "acp.session.fork returned no sessionId".to_owned(),
                                    reason: None,
                                });
                                continue;
                            };
                            let reply_peer = fork_reply
                                .get("peer")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned)
                                .or_else(|| peer.clone());
                            let routed_new_id = match &reply_peer {
                                Some(p) if !raw_new_id.starts_with(&format!("{p}/")) => {
                                    format!("{p}/{raw_new_id}")
                                }
                                _ => raw_new_id.to_owned(),
                            };
                            Ok((
                                routed_new_id,
                                "forked".to_owned(),
                                "forked".to_owned(),
                                fork_route,
                            ))
                        }
                        Err(fork_err) => Err(fork_err),
                    }
                } else {
                    Err(err)
                }
            }
        };

        let (new_sid, mode, applied, effective_route_id) = match switched {
            Ok(v) => v,
            Err(err) => {
                let (reason, _) = daemon_error_parts(&err);
                errors.push(SwitchItemError { session_id: sid, error: err.to_string(), reason });
                continue;
            }
        };

        // Step 3: Optional `--replace-tab` (on forked switches, swap tab in old pane without stealing focus).
        let mut tab_replaced = false;
        let mut pane_id = None;
        let mut opened_tab_id = None;
        let mut closed_tab_id = None;
        let mut tab_warning = None;

        if args.replace_tab && mode == "forked" {
            match load_tabs(&mut tabs_cache, tab_ops) {
                Ok(tabs) => {
                    let old_tab = tabs.iter().find(|t| t.matches_session(&sid));
                    let target_pane =
                        old_tab.and_then(|t| t.pane_id.clone()).or_else(|| args.pane.clone());
                    let old_tab_id = old_tab.map(|t| t.tab_id.clone());
                    if let Some(pane) = target_pane {
                        let bare_new_id = match &peer {
                            Some(p) => new_sid.strip_prefix(&format!("{p}/")).unwrap_or(&new_sid),
                            None => &new_sid,
                        };
                        match tab_ops.open_session_tab(bare_new_id, &pane, peer.as_deref()) {
                            Ok(new_tab) => {
                                pane_id = Some(pane);
                                opened_tab_id = new_tab.clone();
                                if let Some(old_tid) = old_tab_id {
                                    if new_tab.as_deref() != Some(old_tid.as_str()) {
                                        match tab_ops.close_tab(&old_tid) {
                                            Ok(()) => {
                                                closed_tab_id = Some(old_tid);
                                                tab_replaced = true;
                                            }
                                            Err(close_err) => {
                                                tab_warning = Some(format!(
                                                    "opened new tab, but closing old tab {old_tid} failed: {close_err}"
                                                ));
                                            }
                                        }
                                    } else {
                                        tab_replaced = true;
                                    }
                                } else {
                                    tab_replaced = true;
                                }
                            }
                            Err(open_err) => {
                                tab_warning = Some(format!(
                                    "could not open replacement tab in pane {pane}: {open_err}"
                                ));
                            }
                        }
                    } else {
                        tab_warning = Some(format!(
                            "no open tab found for {sid} and no --pane provided; skipped tab replacement"
                        ));
                    }
                }
                Err(snap_err) => {
                    tab_warning =
                        Some(format!("could not read app tabs for --replace-tab: {snap_err}"));
                }
            }
        }

        // Step 4: Optional `--wake` (urgent wake so the session resumes immediately without 15m inbox hold).
        let mut woken = false;
        let mut wake_prompt_id = None;
        let mut wake_state = None;
        let mut wake_warning = None;

        if args.wake {
            let text = args.wake_prompt.clone().unwrap_or_else(|| {
                let route_name = effective_route_id.as_deref().unwrap_or(&target_label);
                format!("Account switched to {route_name} — please continue where you left off.")
            });
            match transport.wake_session(&new_sid, &text).await {
                Ok((pid, accepted)) => {
                    woken = true;
                    wake_prompt_id = Some(pid);
                    wake_state = Some(if accepted.get(HELD_IN_INBOX) == Some(&json!(true)) {
                        "held".to_owned()
                    } else if accepted.get("steer") == Some(&json!(true)) {
                        "steered".to_owned()
                    } else {
                        "queued".to_owned()
                    });
                }
                Err(wake_err) => {
                    wake_warning = Some(format!("failed to wake {new_sid}: {wake_err}"));
                }
            }
        }

        results.push(SwitchItemResult {
            old_session_id: sid,
            session_id: new_sid.clone(),
            new_session_id: new_sid,
            peer,
            family: session_family,
            to_route_id: effective_route_id,
            mode,
            applied,
            tab_replaced,
            pane_id,
            opened_tab_id,
            closed_tab_id,
            tab_warning,
            woken,
            wake_prompt_id,
            wake_state,
            wake_warning,
        });
    }

    Ok(SwitchAccountReport {
        to: args.to.clone(),
        matched,
        succeeded: results.len(),
        failed: errors.len(),
        results,
        errors,
    })
}

/// Format human-readable summary lines for `switch-account`.
pub fn format_report(report: &SwitchAccountReport) -> Vec<String> {
    if report.matched == 0 {
        return vec!["No matching sessions to switch.".to_owned()];
    }
    let mut lines = Vec::new();
    for r in &report.results {
        let route = r.to_route_id.as_deref().unwrap_or("default");
        let mut line = if r.mode == "forked" {
            format!("{} -> {} on {route} (forked)", r.old_session_id, r.new_session_id)
        } else {
            format!("{} -> {route} (in-place, {})", r.old_session_id, r.applied)
        };
        if r.tab_replaced {
            if let Some(pane) = &r.pane_id {
                line.push_str(&format!(" [tab replaced in {pane}]"));
            } else {
                line.push_str(" [tab replaced]");
            }
        }
        if r.woken {
            line.push_str(" [woken]");
        }
        lines.push(line);
        if let Some(w) = &r.tab_warning {
            lines.push(format!("  warning: {w}"));
        }
        if let Some(w) = &r.wake_warning {
            lines.push(format!("  warning: {w}"));
        }
    }
    for e in &report.errors {
        lines.push(format!("error ({}): {}", e.session_id, e.error));
    }
    lines
}

/// CLI entrypoint for `acpmux switch-account` / `cmux agent switch-account`.
pub async fn run(args: SwitchAccountArgs, json_out: bool) -> Result<()> {
    let client = crate::daemon::connect(true).await?;
    let transport = DaemonSwitchTransport { client };
    let report = execute_with_ops(&transport, &CmuxCliTabOps, &args).await?;
    if json_out {
        print_json(&serde_json::to_value(&report)?);
    } else {
        for line in format_report(&report) {
            println!("{line}");
        }
    }
    if report.failed > 0 {
        if report.succeeded == 0 && report.errors.len() == 1 {
            bail!("{}", report.errors[0].error);
        }
        bail!("{} of {} session(s) failed to switch account", report.failed, report.matched);
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "switch_account_tests.rs"]
mod tests;
