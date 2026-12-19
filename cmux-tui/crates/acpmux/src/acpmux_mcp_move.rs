//! The `acpmux` MCP server's `move_chat` tool: lets an agent move itself (or a child/named chat)
//! to another paired Mac/SSH peer, `auto`, `local`, or `cloud` while keeping its GUI view stitched
//! on one Mac.
//!
//! Safety & anti-deadlock design:
//! - Always runs synchronous preflight (`--dry-run --json`) first for peer/auto moves so
//!   unreachable hosts, missing harnesses, `transfer.auth` (signed-out destination), or invalid
//!   checkouts fail immediately inside the tool call without freezing or disturbing the session.
//! - Never copies OAuth credentials (enforced by `acpmux session move` and `cmux-git::secrets`).
//! - When an agent moves ITSELF (`self_move == true`, `dryRun == false`), waiting synchronously
//!   for `--after-turn` would deadlock because the running turn is waiting for this tool call to
//!   return. After preflight passes, self-move schedules the `--after-turn` move on a scoped
//!   background task and returns `{"status": "scheduled", "afterTurn": true, ...}` immediately so
//!   the agent finishes its turn cleanly and hands off without interruption.

use super::guest::{CliError, run_bounded};
use super::{CLI_WAIT, run_acpmux, word};
use crate::acpmux_mcp::{arg, error_result, ok};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::Duration;

pub(super) const NAME: &str = "move_chat";

/// Upper bound for a background `--after-turn` self-move handoff (matches `session move` timeout
/// plus copy time).
const HANDOFF_WAIT: Duration = Duration::from_secs(20 * 60);
/// Upper bound for read-only `--dry-run` preflight inside an MCP tool call.
const PREFLIGHT_WAIT: Duration = Duration::from_secs(45);

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Move this chat (default) or another chat to a paired Mac/SSH peer, auto, local, or cloud while keeping its view stitched. Carries edits by default; never copies OAuth tokens. Self-moves preflight then schedule --after-turn.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Peer machine, auto, local, or cloud."},
                "chat": {"type": "string", "description": "Name, id, or HOST/CHAT (default: this chat)."},
                "from": {"type": "string", "description": "Source peer when pulling back."},
                "dryRun": {"type": "boolean", "description": "Preflight only (auth, disk, checkout)."},
                "carryChanges": {"type": "boolean", "description": "Carry dirty edits (default true)."},
                "interrupt": {"type": "boolean", "description": "Cut running turn (other chats only)."},
                "cwd": {"type": "string", "description": "Destination folder."}
            },
            "required": ["target"]
        }
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct MovePlan {
    pub chat: String,
    pub target: String,
    pub from: Option<String>,
    pub cwd: Option<String>,
    pub dry_run: bool,
    pub carry_changes: bool,
    pub interrupt: bool,
    pub self_move: bool,
}

#[derive(Clone, Debug, Default)]
pub(super) struct CallerIdentity {
    pub id: Option<String>,
    pub name: Option<String>,
}

impl CallerIdentity {
    fn from_env() -> Self {
        let scoped: HashMap<String, String> = crate::tool_env::scoped().into_iter().collect();
        let read = |key: &str| {
            scoped
                .get(key)
                .cloned()
                .or_else(|| std::env::var(key).ok())
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty())
        };
        Self { id: read(crate::acpmux_mcp_names::SESSION_ENV), name: read("ACPMUX_SESSION_NAME") }
    }

    fn own_key(&self) -> Option<&str> {
        self.id.as_deref().or(self.name.as_deref())
    }

    fn is_self(&self, chat: &str) -> bool {
        self.id.as_deref() == Some(chat) || self.name.as_deref() == Some(chat)
    }
}

pub(super) fn normalize_target(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("target is required".to_owned());
    }
    if trimmed.starts_with("-") {
        return Err("target may not start with -".to_owned());
    }
    match trimmed.to_ascii_lowercase().as_str() {
        "here" | "local" | "this-machine" | "this-mac" => Ok("local".to_owned()),
        "auto" | "any" | "best" => Ok("auto".to_owned()),
        "cloud" => Ok("cloud".to_owned()),
        _ => Ok(trimmed.to_owned()),
    }
}

pub(super) fn parse_plan(args: &Value, caller: &CallerIdentity) -> Result<MovePlan, String> {
    let raw_target = arg(args, "target")
        .or_else(|| arg(args, "on"))
        .ok_or_else(|| "target is required".to_owned())?;
    let target = normalize_target(raw_target)?;
    let explicit_chat = word(args, "chat")?.map(str::to_owned);
    let from = word(args, "from")?.map(str::to_owned);
    let cwd = word(args, "cwd")?.map(str::to_owned);
    let dry_run = args.get("dryRun").and_then(Value::as_bool).unwrap_or(false);
    let carry_changes = args.get("carryChanges").and_then(Value::as_bool).unwrap_or(true);
    let interrupt = args.get("interrupt").and_then(Value::as_bool).unwrap_or(false);
    let (chat, self_move) = match explicit_chat {
        Some(chat) => {
            let is_self = from.is_none() && caller.is_self(&chat);
            (chat, is_self)
        }
        None => {
            let own = caller.own_key().ok_or_else(|| {
                "chat is required when move_chat runs outside a session".to_owned()
            })?;
            (own.to_owned(), from.is_none())
        }
    };
    Ok(MovePlan { chat, target, from, cwd, dry_run, carry_changes, interrupt, self_move })
}

pub(super) fn uses_cmux_cloud_route(target: &str, from: Option<&str>) -> bool {
    target == "cloud" || (target == "local" && from.is_none())
}

pub(super) fn acpmux_move_argv(plan: &MovePlan, dry_run: bool, after_turn: bool) -> Vec<String> {
    let mut argv = vec![
        "--json".to_owned(),
        "session".to_owned(),
        "move".to_owned(),
        plan.chat.clone(),
        "--machine".to_owned(),
        plan.target.clone(),
    ];
    if let Some(from) = &plan.from {
        argv.extend(["--from".to_owned(), from.clone()]);
    }
    if let Some(cwd) = &plan.cwd {
        argv.extend(["--cwd".to_owned(), cwd.clone()]);
    }
    if plan.carry_changes {
        argv.push("--carry-changes".to_owned());
    } else {
        argv.push("--leave-dirty".to_owned());
    }
    if dry_run {
        argv.push("--dry-run".to_owned());
    } else if after_turn {
        argv.push("--after-turn".to_owned());
    } else if plan.interrupt {
        argv.push("--interrupt".to_owned());
    }
    argv
}

pub(super) fn cmux_cloud_argv(plan: &MovePlan, dry_run: bool) -> Vec<String> {
    let mut argv = vec![
        "chat".to_owned(),
        "move".to_owned(),
        plan.chat.clone(),
        "--to".to_owned(),
        plan.target.clone(),
        "--json".to_owned(),
    ];
    if dry_run {
        argv.push("--dry-run".to_owned());
    } else if !plan.self_move && plan.interrupt {
        argv.push("--interrupt".to_owned());
    }
    argv
}

fn carried_files_count(carried: &Value) -> u64 {
    if carried.is_null() {
        return 0;
    }
    if let Some(count) = carried.get("files").and_then(Value::as_u64) {
        return count;
    }
    let staged = carried.get("staged").and_then(Value::as_u64).unwrap_or(0);
    let unstaged = carried.get("unstaged").and_then(Value::as_u64).unwrap_or(0);
    let untracked = carried.get("untracked").and_then(Value::as_u64).unwrap_or(0);
    staged + unstaged + untracked
}

/// Parses the first move row from `acpmux --json session move`.
pub(super) fn extract_move_row(raw: &str) -> Result<Value, String> {
    let parsed: Value = serde_json::from_str(raw.trim())
        .map_err(|_| format!("unexpected session move output: {}", raw.trim()))?;
    if let Some(row) = parsed.get("moves").and_then(Value::as_array).and_then(|rows| rows.first()) {
        if let Some(err) = row.get("error").and_then(Value::as_str) {
            let code = row.get("errorCode").and_then(Value::as_str);
            return Err(match code {
                Some(code) if !err.starts_with(code) => format!("{code}: {err}"),
                _ => err.to_owned(),
            });
        }
        return Ok(row.clone());
    }
    if let Some(msg) = parsed.pointer("/error/message").and_then(Value::as_str) {
        return Err(msg.to_owned());
    }
    Ok(parsed)
}

pub(super) fn format_preflight_result(plan: &MovePlan, row: &Value) -> Value {
    let session_id = row.get("sessionId").and_then(Value::as_str).unwrap_or(&plan.chat);
    let host = row.get("host").and_then(Value::as_str).unwrap_or(&plan.target);
    let cwd = row.get("cwd").and_then(Value::as_str).unwrap_or_default();
    let dirty = row.pointer("/preflight/dirty").and_then(Value::as_bool);
    let env_lacking = row.get("envLacking").cloned().unwrap_or_else(|| json!([]));
    let mut structured = json!({
        "dryRun": true,
        "wouldMove": true,
        "selfMove": plan.self_move,
        "sessionId": session_id,
        "movedTo": host,
        "host": host,
        "cwd": cwd,
        "carryChanges": plan.carry_changes,
        "envLacking": env_lacking,
        "seamRestored": true,
    });
    if let Some(dirty) = dirty {
        structured.set("dirty", json!(dirty));
    }
    ok(format!("Preflight ok: {session_id} would move to {host} ({cwd})."), structured)
}

pub(super) fn format_scheduled_self_move(plan: &MovePlan, preflight_row: &Value) -> Value {
    let session_id = preflight_row.get("sessionId").and_then(Value::as_str).unwrap_or(&plan.chat);
    let host = preflight_row.get("host").and_then(Value::as_str).unwrap_or(&plan.target);
    let cwd = preflight_row.get("cwd").and_then(Value::as_str).unwrap_or_default();
    let env_lacking = preflight_row.get("envLacking").cloned().unwrap_or_else(|| json!([]));
    let structured = json!({
        "status": "scheduled",
        "selfMove": true,
        "afterTurn": true,
        "sessionId": session_id,
        "movedTo": host,
        "host": host,
        "cwd": cwd,
        "carryChanges": plan.carry_changes,
        "envLacking": env_lacking,
        "seamRestored": true,
    });
    ok(
        format!(
            "Scheduled self-move of {session_id} to {host} ({cwd}) after this turn finishes. \
             Wrap up this reply now; the view stays stitched on one Mac."
        ),
        structured,
    )
}

pub(super) fn format_moved_result(plan: &MovePlan, row: &Value) -> Value {
    let session_id = row.get("sessionId").and_then(Value::as_str).unwrap_or(&plan.chat);
    let host = row.get("host").and_then(Value::as_str).unwrap_or(&plan.target);
    let cwd = row.get("cwd").and_then(Value::as_str).unwrap_or_default();
    let carried = row.get("carried").cloned().unwrap_or(Value::Null);
    let carried_files = carried_files_count(&carried);
    let reachable = row.get("reachable").and_then(Value::as_bool).unwrap_or(true);
    let target_session_id =
        row.get("targetSessionId").and_then(Value::as_str).unwrap_or(session_id);
    let env_lacking = row.get("envLacking").cloned().unwrap_or_else(|| json!([]));
    let structured = json!({
        "status": "moved",
        "moved": true,
        "selfMove": plan.self_move,
        "sessionId": session_id,
        "targetSessionId": target_session_id,
        "movedTo": host,
        "host": host,
        "cwd": cwd,
        "carried": carried,
        "carriedFiles": carried_files,
        "reachable": reachable,
        "envLacking": env_lacking,
        "seamRestored": true,
    });
    ok(
        format!(
            "Moved {session_id} to {host} ({cwd}; carriedFiles={carried_files}, reachable={reachable})."
        ),
        structured,
    )
}

fn spawn_after_turn_handoff(argv: Vec<String>, chat: String, target: String) {
    let env: HashMap<String, String> = crate::tool_env::scoped().into_iter().collect();
    static SELF_MOVES: OnceLock<cmux_scope::Scope> = OnceLock::new();
    let scope = SELF_MOVES.get_or_init(|| cmux_scope::Scope::new("mcp self moves"));
    let _task = scope.spawn_named("mcp self move", async move {
        let fut = run_acpmux(&argv, None, HANDOFF_WAIT, None);
        match crate::tool_env::scope(env, fut).await {
            Ok(_) => tracing::info!(chat, target, "mcp self-move handoff completed"),
            Err(CliError::Failed(why)) => {
                tracing::warn!(chat, target, "mcp self-move handoff failed: {why}");
            }
            Err(CliError::Late) => {
                tracing::warn!(chat, target, "mcp self-move handoff exceeded wait bound");
            }
        }
    });
}

async fn run_cloud_move(plan: &MovePlan) -> Value {
    let argv = cmux_cloud_argv(plan, plan.dry_run);
    let cmux = crate::login_env::cmux_cli_or(crate::tool_env::var("CMUX_BIN"));
    let mut command = cmux_process::Command::new(cmux);
    command.args(crate::tool_env::chief_move_args(&argv));
    crate::tool_env::bounded_child(&mut command);
    match run_bounded(command, "cmux", &argv, None, CLI_WAIT).await {
        Ok(out) => {
            let record = serde_json::from_str::<Value>(out.trim()).unwrap_or_else(|_| json!({}));
            let status = record.get("status").and_then(Value::as_str).unwrap_or(if plan.dry_run {
                "dry_run"
            } else {
                "moved"
            });
            let structured = json!({
                "status": status,
                "dryRun": plan.dry_run,
                "selfMove": plan.self_move,
                "sessionId": plan.chat,
                "movedTo": plan.target,
                "host": plan.target,
                "seamRestored": true,
                "record": record,
            });
            ok(format!("move_chat ({status}): {} -> {}", plan.chat, plan.target), structured)
        }
        Err(CliError::Late) => ok(
            format!(
                "move_chat is still moving {} to {} (over {} s); check info once it lands.",
                plan.chat,
                plan.target,
                CLI_WAIT.as_secs()
            ),
            json!({
                "status": "moving",
                "sessionId": plan.chat,
                "movedTo": plan.target,
                "host": plan.target,
                "seamRestored": true,
            }),
        ),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

pub(super) async fn call(args: &Value) -> Value {
    call_with_caller(&CallerIdentity::from_env(), args).await
}

/// Runs `move_chat` on behalf of `session` (used by `subsession_mcp` for peer Mac / `dryRun`
/// targets while preserving legacy `on: local|cloud|auto` semantics).
pub(crate) async fn call_for_session(session: &str, args: &Value) -> Value {
    let mut caller = CallerIdentity::from_env();
    if caller.id.is_none() && !session.trim().is_empty() {
        caller.id = Some(session.trim().to_owned());
    }
    call_with_caller(&caller, args).await
}

async fn call_with_caller(caller: &CallerIdentity, args: &Value) -> Value {
    let plan = match parse_plan(args, caller) {
        Ok(plan) => plan,
        Err(why) => return error_result(why),
    };
    if uses_cmux_cloud_route(&plan.target, plan.from.as_deref()) {
        return run_cloud_move(&plan).await;
    }
    // Always run read-only preflight first so unreachable hosts, signed-out harnesses
    // (`transfer.auth`), or invalid checkouts fail cleanly without freezing or mutating state.
    let preflight_argv = acpmux_move_argv(&plan, true, false);
    let preflight_row = match run_acpmux(&preflight_argv, None, PREFLIGHT_WAIT, None).await {
        Ok(out) => match extract_move_row(&out) {
            Ok(row) => row,
            Err(why) => return error_result(why),
        },
        Err(CliError::Late) => {
            return error_result(format!(
                "preflight for moving {} to {} timed out after {} s",
                plan.chat,
                plan.target,
                PREFLIGHT_WAIT.as_secs()
            ));
        }
        Err(CliError::Failed(why)) => return error_result(why),
    };
    if plan.dry_run {
        return format_preflight_result(&plan, &preflight_row);
    }
    if plan.self_move {
        let mut scheduled_plan = plan.clone();
        // Pin `auto` to the preflighted host so the background handoff lands where preflight
        // verified auth, disk, and checkout plan.
        if scheduled_plan.target == "auto"
            && let Some(picked) = preflight_row.get("host").and_then(Value::as_str)
        {
            scheduled_plan.target = picked.to_owned();
        }
        let argv = acpmux_move_argv(&scheduled_plan, false, true);
        spawn_after_turn_handoff(argv, scheduled_plan.chat.clone(), scheduled_plan.target.clone());
        return format_scheduled_self_move(&scheduled_plan, &preflight_row);
    }
    let move_argv = acpmux_move_argv(&plan, false, false);
    match run_acpmux(&move_argv, None, CLI_WAIT, None).await {
        Ok(out) => match extract_move_row(&out) {
            Ok(row) => format_moved_result(&plan, &row),
            Err(why) => error_result(why),
        },
        Err(CliError::Late) => ok(
            format!(
                "Moving {} to {} is still in flight (over {} s); check info once it lands.",
                plan.chat,
                plan.target,
                CLI_WAIT.as_secs()
            ),
            json!({
                "status": "moving",
                "sessionId": plan.chat,
                "movedTo": plan.target,
                "host": plan.target,
                "seamRestored": true,
            }),
        ),
        Err(CliError::Failed(why)) => error_result(why),
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_move_tests.rs"]
mod tests;
