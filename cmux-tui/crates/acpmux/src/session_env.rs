//! Per-session env (`_meta.acpmux.env` on `session/new` and `session/fork`):
//! a few variables a client sets for ONE session, where a preset's env is
//! shared by every session started from it. The Chief gives each subagent
//! `CMUX_WORKSPACE_ID` of its own workspace this way (cx-ebm.40).
//!
//! Only the unix socket may send it (`remote_guard.rs` refuses every other
//! origin with `env.origin_refused`). Only keys in [`ALLOWED_KEYS`] pass
//! (`env.key_refused`, naming the key); there is no prefix rule, because some
//! `CMUX_` variables name sockets. It is merged over the preset env, recorded
//! in the session meta (so a restart and a respawn keep it), and never copied
//! to a fork or a handoff: those set it again or run without it. One key is
//! set by the daemon itself, never a client: a chat a peer daemon started here
//! records that Mac's answer to cmux's tools (`hub/cmux_tools_answer.rs`), and
//! its forks and sub-sessions keep it.

use std::collections::BTreeMap;

use serde_json::{Value, json};

use crate::rpc::RpcError;
use cmux_json::JsonSet as _;

/// The keys a session's env may set. Every key added here needs a comment
/// with its reason; never a variable that changes what runs or where it
/// connects (PATH, DYLD_*, LD_*, NODE_OPTIONS, *_BASE_URL, HOME,
/// CLAUDE_CONFIG_DIR, CODEX_HOME, sockets).
pub const ALLOWED_KEYS: &[&str] = &[
    // The cmux workspace this session's agent works in, so `cmux` calls and
    // agent hooks inside it target that workspace (the same variable a cmux
    // terminal carries). Validated as a workspace id.
    "CMUX_WORKSPACE_ID",
    // A terminal agent can be located even though its tab has no conversation.
    // The current and legacy tab identifiers are data only, never socket paths.
    "CMUX_TAB_ID",
    "CMUX_TUI_TERMINAL_ID",
    "CMUX_SURFACE_ID",
    // A Chief turn's seal (optchat-chief chief_profile.rs TURN_KEY_ENV): the
    // Chief host gives it to its own turn session only, never a subagent's,
    // so its tools socket answers the `chiefs` tool (make and edit other
    // Chiefs) to that turn alone. A secret, not a route: it changes nothing
    // about what runs or where it connects. Validated as 64 hex digits.
    "OPTCHAT_TURN_SEAL",
    // The Chief a stable Chief session relays to (`cmux chief acp`, which
    // posts each prompt into that Chief's conversation on the same cmux
    // daemon): a participant id, not a route; the session runs the same
    // CLI on the same socket whatever it names. Validated as `agent_` and
    // `[A-Za-z0-9_-]`.
    "CMUX_CHIEF_PARTICIPANT",
    // The hosted MCP servers a Cloud chat gets (`hosted_mcp_select.rs`; the
    // composer's Cloud options, sent by cmux-tui's `agent-session-start` on
    // the caller's own Cloud VM). It only narrows `cmux-hosted`'s tools: the
    // bridge still lists what the platform answers for this machine's own
    // sign-in, so no value reaches a server the account lacks. Validated as a
    // comma list of ids.
    crate::hosted_mcp_select::SESSION_SERVERS_ENV,
    // A Chief subagent's task, written to a file by the Chief host
    // (optchat-chief subagents.rs `write_task_file`), so the tools it runs
    // (`wt new`'s task-needs placement) read what the task must reach before
    // the work starts. A path to data the agent reads, never one it runs or
    // connects to. Validated as an absolute path with no `..` part.
    TASK_FILE,
];

/// The [`ALLOWED_KEYS`] entry naming a subagent's task file.
pub const TASK_FILE: &str = "CMUX_TASK_FILE";

/// An absolute path with no `..` part.
fn is_task_file(value: &str) -> bool {
    let path = std::path::Path::new(value);
    path.is_absolute()
        && path.components().all(|c| !matches!(c, std::path::Component::ParentDir))
}

/// The key the daemon itself sets on an ephemeral session (`server/ephemeral.rs`,
/// `session/new`), never a client: not in [`ALLOWED_KEYS`]. Its one-shot hooks read it, and
/// the summary's `ephemeral` ([`ephemeral`]) comes from it, so the mark survives a restart.
pub const EPHEMERAL: &str = "ACPMUX_SESSION_EPHEMERAL";

/// Whether `env` (a session's stored env) marks an ephemeral session.
pub fn ephemeral(env: &BTreeMap<String, String>) -> bool {
    env.get(EPHEMERAL).is_some_and(|v| v == "1")
}

/// Most keys one request may set.
pub const MAX_KEYS: usize = 8;
/// Longest value, in bytes.
pub const MAX_VALUE_BYTES: usize = 256;
/// Longest [`crate::hosted_mcp_select::SESSION_SERVERS_ENV`] value: 64 ids of at most 128 bytes, comma-joined.
pub const MAX_HOSTED_MCP_BYTES: usize = 64 * 129;

/// A hosted MCP server list: empty (none), or up to 64 comma-separated ids of 1 to 128 of `[A-Za-z0-9_.-]`.
pub(crate) fn is_hosted_mcp_list(value: &str) -> bool {
    value.is_empty()
        || (value.split(',').count() <= 64
            && value.split(',').all(|id| {
                (1..=128).contains(&id.len())
                    && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            }))
}

fn refusal(reason: &str, message: String, key: Option<&str>) -> RpcError {
    let mut data = json!({"reason": reason});
    if let Some(key) = key {
        data.set("key", json!(key));
    }
    RpcError::invalid_params(message).with_data(data)
}

/// The refusal for a session env sent over any connection but the unix socket.
pub fn origin_refused() -> RpcError {
    refusal(
        "env.origin_refused",
        "a session env is accepted only over the local unix socket".to_owned(),
        None,
    )
}

/// A Chief's participant id: `agent_` and at most 64 of `[A-Za-z0-9_-]`.
pub(crate) fn is_participant_id(value: &str) -> bool {
    value.len() <= 70
        && value.strip_prefix("agent_").is_some_and(|rest| {
            !rest.is_empty()
                && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
}

/// A workspace id: a UUID (8-4-4-4-12 hex digits, either case).
pub(crate) fn is_workspace_id(value: &str) -> bool {
    let groups: Vec<&str> = value.split('-').collect();
    groups.len() == 5
        && groups
            .iter()
            .zip([8, 4, 4, 4, 12])
            .all(|(g, n)| g.len() == n && g.bytes().all(|b| b.is_ascii_hexdigit()))
}

const TERMINAL_KEYS: [&str; 3] = ["CMUX_TAB_ID", "CMUX_TUI_TERMINAL_ID", "CMUX_SURFACE_ID"];

fn valid_placement(key: &str, value: &str) -> bool {
    if key == "CMUX_TUI_TERMINAL_ID" {
        return value
            .strip_prefix("term_")
            .is_some_and(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()));
    }
    crate::workspace_roster::tab_id(value) == Ok(value)
}

/// The placement inherited by a foreground terminal agent. Do not copy
/// other process variables, including socket paths or credentials.
pub(crate) fn terminal_placement(
    get: impl Fn(&str) -> Option<String>,
) -> Option<(String, String, String)> {
    let workspace = get("CMUX_WORKSPACE_ID").filter(|id| is_workspace_id(id))?;
    TERMINAL_KEYS.into_iter().find_map(|key| {
        let id = get(key).filter(|id| valid_placement(key, id))?;
        Some((workspace.clone(), key.to_owned(), id))
    })
}

/// The session env of `meta` (`_meta.acpmux.env`): empty when absent or
/// null, else every key allowed and every value valid.
pub fn parse(meta: Option<&Value>) -> Result<BTreeMap<String, String>, RpcError> {
    let raw = match meta.and_then(|m| m.get("env")) {
        None | Some(Value::Null) => return Ok(BTreeMap::new()),
        Some(Value::Object(map)) => map,
        Some(_) => {
            return Err(refusal(
                "env.value_refused",
                "env must be an object of strings".to_owned(),
                None,
            ));
        }
    };
    if raw.len() > MAX_KEYS {
        return Err(refusal(
            "env.value_refused",
            format!("env takes at most {MAX_KEYS} keys"),
            None,
        ));
    }
    let mut env = BTreeMap::new();
    for (key, value) in raw {
        if !ALLOWED_KEYS.contains(&key.as_str()) {
            return Err(refusal(
                "env.key_refused",
                format!(
                    "env key {key} is not one a session may set (allowed: {})",
                    ALLOWED_KEYS.join(", ")
                ),
                Some(key),
            ));
        }
        let Some(value) = value.as_str() else {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be a string"),
                Some(key),
            ));
        };
        let hosted_mcp = key == crate::hosted_mcp_select::SESSION_SERVERS_ENV;
        let max = if hosted_mcp { MAX_HOSTED_MCP_BYTES } else { MAX_VALUE_BYTES };
        if value.len() > max || value.contains(['\0', '\n', '\r']) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be at most {max} bytes with no NUL or newline"),
                Some(key),
            ));
        }
        if hosted_mcp && !is_hosted_mcp_list(value) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be a comma list of MCP server ids"),
                Some(key),
            ));
        }
        if key == "CMUX_WORKSPACE_ID" && !is_workspace_id(value) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be a workspace id (a UUID)"),
                Some(key),
            ));
        }
        if TERMINAL_KEYS.contains(&key.as_str()) && !valid_placement(key, value) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} has an invalid terminal or tab identifier"),
                Some(key),
            ));
        }
        if key == "OPTCHAT_TURN_SEAL"
            && !(value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit()))
        {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be 64 hex digits"),
                Some(key),
            ));
        }
        if key == TASK_FILE && !is_task_file(value) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be an absolute path with no `..`"),
                Some(key),
            ));
        }
        if key == "CMUX_CHIEF_PARTICIPANT" && !is_participant_id(value) {
            return Err(refusal(
                "env.value_refused",
                format!("env.{key} must be a Chief participant id (agent_...)"),
                Some(key),
            ));
        }
        env.insert(key.clone(), value.to_owned());
    }
    Ok(env)
}

/// The session's cmux workspace on `session/new` and `session/fork`
/// (cx-ncc.5), from the typed `_meta.acpmux.workspaceId` and the request's
/// session `env` (already [`parse`]d):
///
/// - `workspaceId` a UUID: that id, lowercased; anything else but null is
///   refused (`workspace.value_refused`).
/// - `workspaceId` absent or null: the env's `CMUX_WORKSPACE_ID` (validated
///   as a UUID by [`parse`]), lowercased, so a client that names the
///   workspace only there (the Chief's subagents) gets it too; `None` when
///   the env has none either (a fork then keeps its parent's).
/// - Both, naming two workspaces (after lowercasing): refused
///   (`workspace.mismatch`).
///
/// It picks the computer use display in per-workspace display mode
/// (`agent_displays.rs`); it is not env and reaches no agent process. Any
/// origin may send `workspaceId` (only the unix socket may send an env).
pub fn workspace_id(
    meta: Option<&Value>,
    env: &BTreeMap<String, String>,
) -> Result<Option<String>, RpcError> {
    let typed = match meta.and_then(|m| m.get("workspaceId")) {
        None | Some(Value::Null) => None,
        Some(Value::String(id)) if is_workspace_id(id) => Some(id.to_ascii_lowercase()),
        Some(_) => {
            return Err(refusal(
                "workspace.value_refused",
                "workspaceId must be a workspace id (a UUID)".to_owned(),
                None,
            ));
        }
    };
    let from_env = env.get("CMUX_WORKSPACE_ID").map(|id| id.to_ascii_lowercase());
    match (typed, from_env) {
        (Some(typed), Some(from_env)) if typed != from_env => Err(refusal(
            "workspace.mismatch",
            "workspaceId and env.CMUX_WORKSPACE_ID name different workspaces".to_owned(),
            None,
        )),
        (typed, from_env) => Ok(typed.or(from_env)),
    }
}

/// The env keys a session pool key never weighs (`hub/pool` `key_env`): the sr2 person mark says
/// who made the chat, and the workspace (`CMUX_WORKSPACE_ID`) where it shows, not what its agent
/// runs. A pooled agent starts before any chat names a workspace, and `cmux agents chat new` names
/// it where New Agent Chat sends `workspaceId`: counted, every Chief-started chat started cold
/// (cmux#74099).
pub const POOL_KEY_IGNORES: [&str; 2] = [crate::sr2_priority::PERSON_ENV, "CMUX_WORKSPACE_ID"];

/// `env` with no key the pool weighs but the workspace's ([`POOL_KEY_IGNORES`]).
fn weighed(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let ignored = |k: &str| k == "CMUX_WORKSPACE_ID";
    env.iter().filter(|(k, _)| !ignored(k)).map(|(k, v)| (k.clone(), v.clone())).collect()
}

/// Whether a chat's session env leaves it a plain pool shape: none but its workspace.
pub fn bare(env: &BTreeMap<String, String>) -> bool {
    weighed(env).is_empty()
}

/// Whether a chat's session env still fits a pooled agent: its workspace and a Claude auth choice
/// at most (`claude_cloud_auth::only_auth_choice`, which keys its own entry).
pub fn pool_shape_ok(env: &BTreeMap<String, String>) -> bool {
    crate::claude_cloud_auth::only_auth_choice(&weighed(env))
}

/// Keys whose value is a secret: never shown back (`_acpmux/info`).
const SECRET_KEYS: &[&str] = &["OPTCHAT_TURN_SEAL"];

/// The session env as `_acpmux/info` shows it: a secret's value is hidden.
pub fn shown(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    env.iter()
        .map(|(k, v)| {
            let v =
                if SECRET_KEYS.contains(&k.as_str()) { "(hidden)".to_owned() } else { v.clone() };
            (k.clone(), v)
        })
        .collect()
}

/// Whether a request carries a session env at all (any non-null `env`).
pub fn present(meta: Option<&Value>) -> bool {
    meta.and_then(|m| m.get("env")).is_some_and(|v| !v.is_null())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_env_roster_tests.rs"]
mod workspace_roster_tests;
