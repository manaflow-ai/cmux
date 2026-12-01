//! An Antigravity subagent's own work (`subagents_antigravity.rs`). agy runs the child in a
//! conversation of its own, and none of its updates reach the parent's ACP connection, so its
//! pane had nothing to draw. Two things agy keeps on disk give it back:
//!
//! - **Which conversation is the child.** agy's store keeps one SQLite file per conversation,
//!   `~/.gemini/antigravity-cli/conversations/<id>.db`. The parent's `invoke_subagent` result step
//!   (a protobuf blob in `steps.step_payload`) holds the call's id and the line
//!   `"conversationId": "<child id>"`; the ACP tool call carries neither. [`child_conversation`]
//!   finds that step by the call id and reads the child's id out of it.
//! - **What the child did.** `agy acp` answers `session/load` of the child's id by replaying its
//!   history as ordinary `session/update`s (its tool calls, thoughts and messages), with no model
//!   call. [`load_conversation`] runs one `agy acp` for that and ends it. A child still running
//!   replays only what it did so far, and a load streams nothing after: the hub loads each child
//!   once its turn ended (`hub/antigravity_children.rs`).
//!
//! Both read only. Every read is bounded: one store file, the steps naming one call, one child's
//! updates up to [`MAX_UPDATES`] and [`MAX_BYTES`], one process for at most [`LOAD_TIMEOUT`].

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// The most updates one child's load keeps; the rest are left out.
pub const MAX_UPDATES: usize = 4_000;
/// The most bytes (of JSON lines) one child's load reads.
pub const MAX_BYTES: usize = 8 * 1024 * 1024;
/// How long one load may take, from spawn to the load's answer.
pub const LOAD_TIMEOUT: Duration = Duration::from_secs(45);

/// Updates a child's load replays that its pane draws nothing of: its commands, models and
/// usage, and its prompt, which the subagent's spawn already says.
const LEFT_OUT: &[&str] = &[
    "available_commands_update",
    "usage_update",
    "config_option_update",
    "current_mode_update",
    "session_info_update",
    "user_message_chunk",
];

/// agy's conversation store under `home`.
pub fn conversations_dir(home: &Path) -> PathBuf {
    home.join(".gemini").join("antigravity-cli").join("conversations")
}

/// The child conversation agy's `invoke_subagent` call `call` of conversation `parent` started,
/// read from the parent's store file in `dir`; None when the file, its step or the id is not
/// there (yet), or `parent` is not a conversation id.
pub fn child_conversation(dir: &Path, parent: &str, call: &str) -> Option<String> {
    if !is_conversation_id(parent) || call.is_empty() {
        return None;
    }
    let path = dir.join(format!("{parent}.db"));
    let flags =
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = rusqlite::Connection::open_with_flags(&path, flags).ok()?;
    conn.busy_timeout(Duration::from_millis(500)).ok()?;
    let mut steps = conn
        .prepare("SELECT step_payload FROM steps WHERE instr(step_payload, ?1) > 0 ORDER BY idx")
        .ok()?;
    let payloads = steps.query_map([call.as_bytes()], |row| row.get::<_, Vec<u8>>(0)).ok()?;
    payloads.flatten().find_map(|payload| conversation_id_in(&payload))
}

/// The id after the first `"conversationId":` in `payload` (agy's JSON in a protobuf string).
fn conversation_id_in(payload: &[u8]) -> Option<String> {
    const KEY: &[u8] = b"\"conversationId\":";
    let at = payload.windows(KEY.len()).position(|w| w == KEY)?;
    let rest = payload.get(at.checked_add(KEY.len())?..)?;
    let rest = rest.get(rest.iter().position(|b| !b.is_ascii_whitespace())?..)?;
    let quoted = rest.strip_prefix(b"\"")?;
    let id = std::str::from_utf8(quoted.get(..36)?).ok()?;
    is_conversation_id(id).then(|| id.to_owned())
}

/// Whether `id` is a conversation id as agy writes them: a lowercase UUID.
pub fn is_conversation_id(id: &str) -> bool {
    id.len() == 36
        && id.char_indices().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == '-'
            } else {
                c.is_ascii_digit() || matches!(c, 'a'..='f')
            }
        })
}

/// Child conversation `id`'s history as `agy acp` replays it: the `update`s of its
/// `session/update`s, but those its pane draws nothing of ([`LEFT_OUT`]). `program` and `args`
/// start agy's ACP agent (the chat's harness command), in `cwd`.
pub async fn load_conversation(
    program: &str,
    args: &[String],
    cwd: &Path,
    id: &str,
) -> Result<Vec<Value>> {
    if !is_conversation_id(id) {
        bail!("{id:?} is not an Antigravity conversation id");
    }
    tokio::time::timeout(LOAD_TIMEOUT, load(program, args, cwd, id)).await.map_err(|_| {
        anyhow!("agy took longer than {}s to load conversation {id}", LOAD_TIMEOUT.as_secs())
    })?
}

async fn load(program: &str, args: &[String], cwd: &Path, id: &str) -> Result<Vec<Value>> {
    let mut child = tokio::process::Command::new(program)
        .args(args)
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("starting {program}"))?;
    let mut stdin = child.stdin.take().context("agy's stdin")?;
    let mut lines = BufReader::new(child.stdout.take().context("agy's stdout")?).lines();
    let initialize = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": 1,
        "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false}}});
    let load = json!({"jsonrpc": "2.0", "id": 2, "method": "session/load", "params": {
        "sessionId": id, "cwd": cwd, "mcpServers": []}});
    let mut updates = Vec::new();
    let mut read = 0usize;
    write_line(&mut stdin, &initialize).await?;
    let mut loading = false;
    while let Some(line) = lines.next_line().await? {
        read = read.saturating_add(line.len());
        if read > MAX_BYTES {
            break;
        }
        let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
        let answers = message.get("method").is_none() && message.get("id").is_some();
        match (answers, message.get("id").and_then(Value::as_u64)) {
            (true, Some(1)) if !loading => {
                if let Some(error) = message.get("error") {
                    bail!("agy refused initialize: {error}");
                }
                write_line(&mut stdin, &load).await?;
                loading = true;
            }
            (true, Some(2)) => {
                if let Some(error) = message.get("error") {
                    bail!("agy refused to load conversation {id}: {error}");
                }
                break;
            }
            _ if message.get("method").and_then(Value::as_str) == Some("session/update") => {
                let Some(update) = message.pointer("/params/update") else { continue };
                let kind = update.get("sessionUpdate").and_then(Value::as_str).unwrap_or_default();
                if !LEFT_OUT.contains(&kind) && updates.len() < MAX_UPDATES {
                    updates.push(update.clone());
                }
            }
            // A request of agy's (a replay asks nothing, but a newer agy might): refused, so it
            // never waits on an answer.
            _ if message.get("method").is_some() && message.get("id").is_some() => {
                let refusal = json!({"jsonrpc": "2.0", "id": message["id"],
                    "error": {"code": -32601, "message": "not answered while loading a subagent"}});
                write_line(&mut stdin, &refusal).await?;
            }
            _ => {}
        }
    }
    drop(stdin);
    let _ = child.kill().await;
    Ok(updates)
}

async fn write_line(stdin: &mut tokio::process::ChildStdin, message: &Value) -> Result<()> {
    let mut line = serde_json::to_vec(message)?;
    line.push(b'\n');
    stdin.write_all(&line).await?;
    stdin.flush().await?;
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "antigravity_children_tests.rs"]
mod tests;
