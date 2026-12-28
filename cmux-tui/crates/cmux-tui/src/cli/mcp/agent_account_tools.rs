//! `agent_accounts` and `agent_switch_account`: unified MCP wrappers for inspecting
//! multi-account usage and manually switching/baton-passing agent chats across Claude,
//! ChatGPT/Codex, and Gemini/Antigravity (including owner-connected peer / Cloud V3 chats).
//!
//! 100% manual / caller-initiated (never auto-switches in the background) and 100% ToS-kosher
//! (delegates exclusively to acpmux's official account/route/fork RPCs and cmux's official
//! `agent.openSessionTab` / `tab.close` actions).

#[cfg(unix)]
use std::time::Duration;

use serde_json::{Map, Value, json};

#[cfg(unix)]
use crate::cli::app::{self, ActionName};
#[cfg(unix)]
use crate::cli::command::{RequestPlan, ResponseView, WireOperation};
use crate::cli::mcp::{Backend, envelope, success, tool_error, v2_tools};
#[cfg(unix)]
use cmux_tui_core::resource::ResourceOperation;

pub(super) const ACCOUNTS: &str = "agent_accounts";
pub(super) const SWITCH_ACCOUNT: &str = "agent_switch_account";

#[cfg(unix)]
const ACCOUNTS_TIMEOUT: Duration = Duration::from_secs(30);
#[cfg(unix)]
const SWITCH_TIMEOUT: Duration = Duration::from_secs(90);

pub(super) fn descriptors() -> Vec<Value> {
    vec![
        json!({
            "name": ACCOUNTS,
            "title": "List agent accounts and usage",
            "description": "List all configured routes/accounts across Claude, Codex/ChatGPT, \
                and Antigravity/Gemini (`cmux agent accounts` / `acpmux accounts`) with routeId, \
                family, label, email, default/active status, live chat count, quota-blocked chat \
                count, and optional cached/current 5h + weekly usage % and reset time (usage: \
                true). Pass peer to inspect accounts and usage on a connected peer / Cloud V3 \
                machine, or session (including HOST/SESSION) to inspect accounts available to a \
                specific chat. Read-only; never switches accounts.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "family": {
                        "type": "string",
                        "description": "Optional harness family filter: claude, codex, or antigravity (also accepts chatgpt, gemini, agy, openai, anthropic).",
                    },
                    "usage": {
                        "type": "boolean",
                        "default": false,
                        "description": "Include 5h and weekly usage % and reset times for signed-in accounts.",
                    },
                    "cached": {
                        "type": "boolean",
                        "default": false,
                        "description": "With usage: true, return cached/kept usage numbers only without running live probes.",
                    },
                    "peer": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional connected peer / Cloud V3 machine name to inspect accounts and usage on that peer (read-only).",
                    },
                    "session": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional session id/name (or HOST/SESSION) to inspect routes for a specific local or peer/Cloud V3 chat.",
                    },
                },
                "additionalProperties": false,
            },
            "annotations": {
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            },
        }),
        json!({
            "name": SWITCH_ACCOUNT,
            "title": "Switch agent chat account",
            "description": "Manually switch or baton-pass one or more agent chats onto another \
                configured account route across Claude, Codex/ChatGPT, and Antigravity/Gemini \
                (`cmux agent switch-account` / `acpmux switch-account`). Resolves `to` by exact \
                routeId, email, or label (unambiguous match). Uses `_acpmux/chat/route.set` for \
                in-place switches and automatically forks live (`acp.session.fork`) on \
                `AccountHomeMismatch` (isolated homes like Antigravity or isolated Claude/Codex \
                homes). Optionally swaps the tab in-place without stealing focus (`replace_tab`), \
                wakes the session immediately (`wake`), or batch-selects chats via `from`, \
                `pane`, and `only_quota_blocked`. Works for local and owner-connected peer / \
                Cloud V3 chats. Only invoke when explicitly requested by the user.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Single session id/name (or HOST/SESSION) to switch.",
                    },
                    "sessions": {
                        "type": "array",
                        "items": {"type": "string", "minLength": 1},
                        "description": "Multiple session ids/names (or HOST/SESSION) to switch.",
                    },
                    "to": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Target account routeId, email, or label (or \"default\" to clear a chat override).",
                    },
                    "peer": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional connected peer / Cloud V3 machine name to scope batch selection or target account lookup.",
                    },
                    "from": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional batch filter: select live chats currently on this routeId, email, or label.",
                    },
                    "pane": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional pane id (`pane_...`) to select open chat tabs from, and/or fallback target pane for replace_tab.",
                    },
                    "only_quota_blocked": {
                        "type": "boolean",
                        "default": false,
                        "description": "Only switch chats currently blocked on a usage/quota limit or disabled account.",
                    },
                    "replace_tab": {
                        "type": "boolean",
                        "default": false,
                        "description": "On forked switches, open the new session tab in the old tab's pane and close the old tab without stealing focus.",
                    },
                    "wake": {
                        "type": "boolean",
                        "default": false,
                        "description": "Wake the switched/forked chat immediately so it resumes without sitting in a 15m inbox hold.",
                    },
                    "wake_prompt": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional custom resume message sent when wake is true.",
                    },
                    "after_turn": {
                        "type": "boolean",
                        "default": false,
                        "description": "Apply the switch after any running turn ends instead of stopping work now.",
                    },
                    "idempotency_key": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Optional caller idempotency key.",
                    },
                },
                "required": ["to"],
                "additionalProperties": false,
            },
            "annotations": {
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false,
            },
        }),
    ]
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct ParsedAccountsArgs {
    pub family: Option<String>,
    pub usage: bool,
    pub cached: bool,
    pub session: Option<String>,
    pub peer: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct ParsedSwitchArgs {
    pub sessions: Vec<String>,
    pub to: String,
    pub peer: Option<String>,
    pub from: Option<String>,
    pub pane: Option<String>,
    pub only_quota_blocked: bool,
    pub replace_tab: bool,
    pub wake: bool,
    pub wake_prompt: Option<String>,
    pub after_turn: bool,
}

fn check_allowed(
    name: &str,
    arguments: &Map<String, Value>,
    allowed: &[&str],
) -> Result<(), String> {
    if let Some(key) = arguments.keys().find(|k| !allowed.contains(&k.as_str())) {
        return Err(format!("{name} has no argument {key:?}"));
    }
    Ok(())
}

fn opt_string(arguments: &Map<String, Value>, key: &str) -> Result<Option<String>, String> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                Err(format!("{key} must be a non-empty string"))
            } else {
                Ok(Some(trimmed.to_owned()))
            }
        }
        Some(_) => Err(format!("{key} must be a string")),
    }
}

fn opt_bool(arguments: &Map<String, Value>, key: &str) -> Result<bool, String> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(b)) => Ok(*b),
        Some(_) => Err(format!("{key} must be a boolean")),
    }
}

pub(super) fn parse_accounts_args(
    arguments: &Map<String, Value>,
) -> Result<ParsedAccountsArgs, String> {
    check_allowed(ACCOUNTS, arguments, &["family", "usage", "cached", "session", "peer"])?;
    let family = opt_string(arguments, "family")?;
    let usage = opt_bool(arguments, "usage")?;
    let cached = opt_bool(arguments, "cached")?;
    if cached && !usage {
        return Err("cached requires usage: true".to_owned());
    }
    let session = opt_string(arguments, "session")?;
    let peer = opt_string(arguments, "peer")?;
    Ok(ParsedAccountsArgs { family, usage, cached, session, peer })
}

pub(super) fn parse_switch_args(
    arguments: &Map<String, Value>,
) -> Result<ParsedSwitchArgs, String> {
    check_allowed(
        SWITCH_ACCOUNT,
        arguments,
        &[
            "session",
            "sessions",
            "to",
            "peer",
            "from",
            "pane",
            "only_quota_blocked",
            "replace_tab",
            "wake",
            "wake_prompt",
            "after_turn",
            "idempotency_key",
        ],
    )?;
    let to = opt_string(arguments, "to")?.ok_or_else(|| "to is required".to_owned())?;
    let peer = opt_string(arguments, "peer")?;
    let mut sessions = Vec::new();
    if let Some(single) = opt_string(arguments, "session")? {
        sessions.push(single);
    }
    if let Some(list) = arguments.get("sessions").filter(|v| !v.is_null()) {
        let Some(items) = list.as_array() else {
            return Err("sessions must be an array of non-empty strings".to_owned());
        };
        for item in items {
            let Some(s) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                return Err("sessions entries must be non-empty strings".to_owned());
            };
            sessions.push(s.to_owned());
        }
    }
    let from = opt_string(arguments, "from")?;
    let pane = opt_string(arguments, "pane")?;
    let only_quota_blocked = opt_bool(arguments, "only_quota_blocked")?;
    let replace_tab = opt_bool(arguments, "replace_tab")?;
    let wake = opt_bool(arguments, "wake")?;
    let wake_prompt = opt_string(arguments, "wake_prompt")?;
    if wake_prompt.is_some() && !wake {
        return Err("wake_prompt requires wake: true".to_owned());
    }
    let after_turn = opt_bool(arguments, "after_turn")?;
    if sessions.is_empty() && from.is_none() && pane.is_none() && !only_quota_blocked {
        return Err("provide session/sessions, or a batch filter (from, pane, only_quota_blocked)"
            .to_owned());
    }
    Ok(ParsedSwitchArgs {
        sessions,
        to,
        peer,
        from,
        pane,
        only_quota_blocked,
        replace_tab,
        wake,
        wake_prompt,
        after_turn,
    })
}

pub(super) fn call(
    backend: &dyn Backend,
    name: &str,
    arguments: &Map<String, Value>,
) -> Option<Value> {
    match name {
        ACCOUNTS => Some(call_accounts(arguments)),
        SWITCH_ACCOUNT => Some(call_switch_account(backend, arguments)),
        _ => None,
    }
}

fn call_accounts(arguments: &Map<String, Value>) -> Value {
    let parsed = match parse_accounts_args(arguments) {
        Ok(parsed) => parsed,
        Err(message) => {
            return tool_error(envelope(v2_tools::invalid(message), "not_run", None));
        }
    };
    #[cfg(unix)]
    {
        crate::acp::configure_home();
        let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
            Ok(rt) => rt,
            Err(error) => {
                return failed("acpmux.unavailable", &error.to_string(), "not_run");
            }
        };
        let args = acpmux::cli::accounts::AccountsArgs {
            family: parsed.family,
            usage: parsed.usage,
            cached: parsed.cached,
            session: parsed.session,
            peer: parsed.peer,
        };
        let result = crate::block_on::run(&runtime, async {
            let client = acpmux::daemon::connect(true).await?;
            tokio::time::timeout(ACCOUNTS_TIMEOUT, acpmux::cli::accounts::execute(&client, &args))
                .await
                .map_err(|_| {
                    anyhow::anyhow!("accounts timed out after {}s", ACCOUNTS_TIMEOUT.as_secs())
                })?
        });
        accounts_response(result)
    }
    #[cfg(not(unix))]
    {
        let _ = parsed;
        failed("acpmux.unavailable", "agent_accounts is unavailable on this platform", "not_run")
    }
}

#[cfg(unix)]
pub(super) struct BackendTabOps<'a> {
    pub backend: &'a dyn Backend,
}

#[cfg(unix)]
impl acpmux::cli::switch_account::TabOps for BackendTabOps<'_> {
    fn conversation_tabs(
        &self,
    ) -> anyhow::Result<Vec<acpmux::cli::switch_account::ConversationTab>> {
        let snap = self
            .backend
            .app("snapshot.get", json!({}), app::READ_TIMEOUT, None, false)
            .map_err(|f| anyhow::anyhow!("{}", f.error))?;
        Ok(acpmux::cli::switch_account::parse_conversation_tabs(&snap))
    }

    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> anyhow::Result<Option<String>> {
        let mut params = app::action_run_params("agent.openSessionTab", ActionName::Any, "mcp");
        params.insert("target".into(), json!(format!("pane:{pane}")));
        let mut args = Map::new();
        args.insert("session".into(), json!(session));
        if let Some(host) = host {
            args.insert("host".into(), json!(host));
        }
        params.insert("args".into(), Value::Object(args));
        params.insert("background".into(), json!(true));
        let reply = self
            .backend
            .app("action.run", Value::Object(params), app::WAITING_RUN_TIMEOUT, None, true)
            .map_err(|f| anyhow::anyhow!("{}", f.error))?;
        Ok(acpmux::cli::switch_account::extract_opened_tab_id(&reply))
    }

    fn close_tab(&self, tab_id: &str) -> anyhow::Result<()> {
        let plan = RequestPlan {
            operation: WireOperation::Typed(ResourceOperation::TabClose),
            params: json!({
                "machine": "current",
                "session": "current",
                "tab": tab_id,
            }),
            idempotency_key: None,
            stream: false,
            resolve: Vec::new(),
            view: ResponseView::Full,
            filter: Default::default(),
        };
        self.backend.resource(None, plan, &[]).map_err(|f| anyhow::anyhow!("{}", f.error))?;
        Ok(())
    }
}

fn call_switch_account(backend: &dyn Backend, arguments: &Map<String, Value>) -> Value {
    let parsed = match parse_switch_args(arguments) {
        Ok(parsed) => parsed,
        Err(message) => {
            return tool_error(envelope(v2_tools::invalid(message), "not_run", None));
        }
    };
    #[cfg(unix)]
    {
        crate::acp::configure_home();
        let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
            Ok(rt) => rt,
            Err(error) => {
                return failed("acpmux.unavailable", &error.to_string(), "not_run");
            }
        };
        let args = acpmux::cli::switch_account::SwitchAccountArgs {
            sessions: parsed.sessions,
            to: parsed.to,
            replace_tab: parsed.replace_tab,
            wake: parsed.wake,
            wake_prompt: parsed.wake_prompt,
            from: parsed.from,
            pane: parsed.pane,
            only_quota_blocked: parsed.only_quota_blocked,
            after_turn: parsed.after_turn,
            peer: parsed.peer,
        };
        let tab_ops = BackendTabOps { backend };
        let result = crate::block_on::run(&runtime, async {
            let client = acpmux::daemon::connect(true).await?;
            let transport = acpmux::cli::switch_account::DaemonSwitchTransport { client };
            tokio::time::timeout(
                SWITCH_TIMEOUT,
                acpmux::cli::switch_account::execute_with_ops(&transport, &tab_ops, &args),
            )
            .await
            .map_err(|_| {
                anyhow::anyhow!("switch-account timed out after {}s", SWITCH_TIMEOUT.as_secs())
            })?
        });
        match result {
            Ok(report) => {
                let value = serde_json::to_value(&report).unwrap_or_else(|_| json!({}));
                if report.failed > 0 && report.succeeded == 0 {
                    let message = report
                        .errors
                        .first()
                        .map(|e| e.error.clone())
                        .unwrap_or_else(|| "switch-account failed".to_owned());
                    let error = json!({
                        "code": "acpmux.switch_account_failed",
                        "message": message,
                        "details": value,
                        "retryable": false,
                    });
                    tool_error(envelope(error, "rejected", None))
                } else {
                    success(value, report.succeeded > 0)
                }
            }
            Err(error) => failed("acpmux.switch_account_failed", &error.to_string(), "rejected"),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (backend, parsed);
        failed(
            "acpmux.unavailable",
            "agent_switch_account is unavailable on this platform",
            "not_run",
        )
    }
}

#[cfg(unix)]
pub(super) fn accounts_response(result: anyhow::Result<Value>) -> Value {
    match result {
        Ok(value) => success(value, false),
        Err(error) => failed("acpmux.accounts_failed", &error.to_string(), "rejected"),
    }
}

#[cfg(unix)]
pub(super) fn call_accounts_with_transport(
    transport: &dyn acpmux::cli::accounts::AccountsTransport,
    arguments: &Map<String, Value>,
) -> Value {
    let parsed = match parse_accounts_args(arguments) {
        Ok(parsed) => parsed,
        Err(message) => {
            return tool_error(envelope(v2_tools::invalid(message), "not_run", None));
        }
    };
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(error) => {
            return failed("acpmux.unavailable", &error.to_string(), "not_run");
        }
    };
    let args = acpmux::cli::accounts::AccountsArgs {
        family: parsed.family,
        usage: parsed.usage,
        cached: parsed.cached,
        session: parsed.session,
        peer: parsed.peer,
    };
    let result = crate::block_on::run(
        &runtime,
        acpmux::cli::accounts::execute_with_transport(transport, &args),
    );
    accounts_response(result)
}

fn failed(code: &str, message: &str, state: &str) -> Value {
    let error = json!({"code": code, "message": message, "details": {}, "retryable": false});
    tool_error(envelope(error, state, None))
}

#[cfg(test)]
#[path = "agent_account_tools_tests.rs"]
mod tests;
