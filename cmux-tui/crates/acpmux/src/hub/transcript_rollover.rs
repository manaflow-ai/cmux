//! Part of `Hub`; see `hub/mod.rs` (declared in `surgery.rs`, whose swap it uses). A Claude chat's transcript stays under a size bound: past
//! [`ROLLOVER_BYTES`] (256 MiB) the chat moves to a fresh continuation transcript (Leo
//! 2026-12-07: "wait but why is that in cmux-infra and not in cmux?").
//!
//! Claude Code appends every record of a conversation to `<sid>.jsonl` and never lets go of one,
//! so a long-lived chat's file grows without end: files of 2 GB, 1.2 GB and 861 MB were seen.
//! Its `--resume` reads and parses the whole file, so each restart of such a chat's agent (an
//! update, a route switch, a wake from hibernation) pays for all of it, in time and memory.
//!
//! What the model sees of a transcript starts at its last `compact_boundary` record: Claude Code
//! sends nothing before it. The continuation ([`continuation_claude`]) is that part only, copied
//! under a new session id beside the original (`<new id>.jsonl`), each record's `sessionId`
//! rewritten and nothing else: the agent resumes with the same context it had, with no model
//! call. The original is never changed or deleted.
//!
//! The chat stays one conversation: the switch is surgery's ([`Hub::surgery_switch`]), so the
//! old id goes to `previous_agent_session_ids` and the chat's scrollback pages on past the
//! continuation's first record into the original (`native_history_chain.rs`).
//!
//! Bounded: finding the boundary reads only the file's newest [`TAIL_MAX_BYTES`] (64 MiB), so a
//! 2 GB transcript costs what a 64 MiB one does. A transcript with no compaction in that tail, or
//! a tool call with no result yet, keeps its file (logged, retried after the next turn).
//!
//! When: after a turn ends, once the chat is idle (no turn, permission or work below it, the
//! turn lock free), as surgery's swap. On for every Claude chat;
//! `ACPMUX_TRANSCRIPT_ROLLOVER_BYTES` in the daemon's environment sets the bound, `0` turns it
//! off.

use super::*;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

/// The size past which a chat moves to a continuation transcript.
pub const ROLLOVER_BYTES: u64 = 256 << 20;
/// The daemon environment's bound, in bytes; `0` (or `off`) turns rollover off.
pub const BYTES_ENV: &str = "ACPMUX_TRANSCRIPT_ROLLOVER_BYTES";
/// How far back from a transcript's end its last compaction is looked for, and the most a
/// continuation copies.
pub const TAIL_MAX_BYTES: u64 = 64 << 20;
/// The mux record a rollover leaves in the chat's log.
pub const KIND: &str = "transcript_rollover";
/// How long after a turn ends the rollover looks: the queued next turn, if any, goes first.
const AFTER_TURN: std::time::Duration = std::time::Duration::from_secs(2);

/// The bound `env` (the environment's [`BYTES_ENV`]) sets: None when off.
pub(crate) fn bound_with(env: Option<&str>) -> Option<u64> {
    let Some(raw) = env.map(str::trim).filter(|v| !v.is_empty()) else {
        return Some(ROLLOVER_BYTES);
    };
    match raw.to_ascii_lowercase().as_str() {
        "0" | "off" | "false" => None,
        v => Some(v.parse::<u64>().ok().filter(|&n| n > 0).unwrap_or(ROLLOVER_BYTES)),
    }
}

fn bound() -> Option<u64> {
    bound_with(std::env::var(BYTES_ENV).ok().as_deref())
}

/// A continuation transcript, written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Continuation {
    pub id: String,
    pub path: PathBuf,
    /// The original's size when copied, and the continuation's.
    pub from_bytes: u64,
    pub bytes: u64,
    pub records: usize,
}

fn is_boundary(record: &Value) -> bool {
    record.get("type").and_then(Value::as_str) == Some("system")
        && record.get("subtype").and_then(Value::as_str) == Some("compact_boundary")
}

/// The byte offset of the last `compact_boundary` line of `file` (`len` bytes) within its newest
/// `tail` bytes. Reads only those bytes.
fn last_boundary(file: &mut std::fs::File, len: u64, tail: u64) -> std::io::Result<Option<u64>> {
    let start = len.saturating_sub(tail);
    file.seek(SeekFrom::Start(start))?;
    let mut reader = BufReader::new((&mut *file).take(len - start));
    let mut at = start;
    let mut line = Vec::new();
    let mut found = None;
    // A read that starts mid-file starts mid-line: that partial line is skipped.
    let mut partial = start > 0;
    loop {
        line.clear();
        let n = reader.read_until(b'\n', &mut line)?;
        if n == 0 {
            break;
        }
        let here = at;
        at += n as u64;
        if std::mem::take(&mut partial) {
            continue;
        }
        // Most lines are not one: a substring test first, the parse only for a likely one.
        if memchr::memmem::find(&line, b"compact_boundary").is_some()
            && serde_json::from_slice::<Value>(&line).is_ok_and(|r| is_boundary(&r))
        {
            found = Some(here);
        }
    }
    Ok(found)
}

/// Copies `file` from its last compaction on to `<id>.jsonl` beside it (module docs), never
/// over a file. An error keeps the chat on `file`: no compaction in its newest `tail` bytes, a
/// line that does not parse, a tool call with no result yet, no record that names the session.
pub fn continuation_claude(file: &Path, id: &str, tail: u64) -> anyhow::Result<Continuation> {
    let mut input = std::fs::File::open(file)?;
    let len = input.metadata()?.len();
    let Some(from) = last_boundary(&mut input, len, tail)? else {
        anyhow::bail!("no compaction in the newest {} MiB", tail >> 20);
    };
    input.seek(SeekFrom::Start(from))?;
    // No further than the file was when looked at: what the harness appends meanwhile is not
    // half copied.
    let reader = BufReader::new((&mut input).take(len - from));
    let mut lines = Vec::new();
    let mut open: std::collections::HashSet<String> = Default::default();
    let mut named = false;
    for line in reader.lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let mut record: Value = serde_json::from_str(&line)?;
        let sidechain = record.get("isSidechain").and_then(Value::as_bool) == Some(true);
        if let Some(Value::Array(blocks)) = record.pointer("/message/content") {
            for b in blocks {
                match b.get("type").and_then(Value::as_str) {
                    Some("tool_use") if !sidechain => {
                        if let Some(call) = b.get("id").and_then(Value::as_str) {
                            open.insert(call.to_owned());
                        }
                    }
                    Some("tool_result") => {
                        if let Some(call) = b.get("tool_use_id").and_then(Value::as_str) {
                            open.remove(call);
                        }
                    }
                    _ => {}
                }
            }
        }
        if record.get("sessionId").is_some_and(Value::is_string) {
            named = true;
            record["sessionId"] = Value::String(id.to_owned());
        }
        lines.push(serde_json::to_string(&record)?);
    }
    anyhow::ensure!(named, "no record names the session");
    anyhow::ensure!(open.is_empty(), "a tool call has no result yet: the turn is not over");
    let path = file.with_file_name(format!("{id}.jsonl"));
    let mut out =
        crate::home_fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
    let mut bytes = 0u64;
    for line in &lines {
        writeln!(out, "{line}")?;
        bytes += line.len() as u64 + 1;
    }
    out.sync_all()?;
    Ok(Continuation { id: id.to_owned(), path, from_bytes: len, bytes, records: lines.len() })
}

fn refused(reason: &str) -> Value {
    json!({"applied": false, "reason": reason})
}

impl Hub {
    /// After a turn of `session` ends: once it is idle, roll its transcript over if it passed the
    /// bound. Spawned; never holds the turn that called it.
    pub(in crate::hub) fn rollover_after_turn(self: &Arc<Self>, session: &Arc<Session>) {
        let stored = session.read_meta(|m| {
            m.agent_session_id.is_some()
                && matches!(m.agent_session_family.as_deref(), None | Some("claude"))
        });
        if bound().is_none() || !stored {
            return;
        }
        let (hub, session) = (Arc::clone(self), Arc::clone(session));
        // The hub's scope owns it: shutdown cancels the wait and joins it, so no rollover starts after the hub closes.
        self.scope.spawn_until_cancelled("transcript-rollover", async move {
            tokio::time::sleep(AFTER_TURN).await;
            match hub.transcript_rollover(&session, bound()).await {
                Ok(v) if v["applied"] == true => {}
                Ok(v) if v["reason"] == "under the bound" || v["reason"] == "off" => {}
                outcome => {
                    tracing::info!(session = %session.id, outcome = ?outcome.map_err(|e| e.message), "transcript rollover skipped")
                }
            }
        });
    }

    /// Moves `session` to a continuation of its Claude transcript when the transcript is `bound`
    /// bytes or more (module docs). Answers `{applied, ...}`; a chat it may not touch now answers
    /// `applied: false` with the reason, and keeps its transcript.
    pub(crate) async fn transcript_rollover(
        self: &Arc<Self>,
        session: &Arc<Session>,
        bound: Option<u64>,
    ) -> Result<Value, RpcError> {
        let Some(bound) = bound else { return Ok(refused("off")) };
        if self.shutting_down() {
            return Err(crate::hub::shutdown::shutting_down_error());
        }
        let meta = session.meta();
        let (is_claude, env) = self.harness_env(&meta).await;
        if !is_claude || !matches!(meta.agent_session_family.as_deref(), None | Some("claude")) {
            return Ok(refused("not a stored Claude conversation"));
        }
        let Some(sid) = meta.agent_session_id.clone().filter(|s| crate::adopt::is_bare_id(s))
        else {
            return Ok(refused("not a stored Claude conversation"));
        };
        let homes = self.harness_homes().with_env(&[&env]);
        let root = homes.claude.clone();
        let look = sid.clone();
        let found = tokio::task::spawn_blocking(move || {
            let file = crate::adopt::find_claude(&root, &look)?;
            let len = std::fs::metadata(&file).ok()?.len();
            Some((file, len))
        })
        .await
        .ok()
        .flatten();
        let Some((file, len)) = found else { return Ok(refused("no transcript")) };
        if len < bound {
            return Ok(refused("under the bound"));
        }
        let idle = session.turn().is_none()
            && session.pending_permissions().is_empty()
            && !self.holds_work_below(session);
        let Some(_turn) = idle.then(|| session.turn_lock.try_lock().ok()).flatten() else {
            return Ok(refused("mid-turn"));
        };
        // The harness ends first, so nothing it still writes is lost from the copy; with no
        // copy it starts again on the original.
        let had_child = session.child.lock().await.is_some();
        if had_child {
            self.detach_child(session).await;
        }
        let id = uuid::Uuid::now_v7().to_string();
        let read = file.clone();
        let made =
            tokio::task::spawn_blocking(move || continuation_claude(&read, &id, TAIL_MAX_BYTES))
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r);
        let c = match made {
            Ok(c) => c,
            Err(e) => {
                if had_child {
                    let _ = self.child_for(session).await;
                }
                return Ok(refused(&e.to_string()));
            }
        };
        self.surgery_switch(session, Some(c.id.clone()), &sid, "claude");
        if had_child && let Err(e) = self.child_for(session).await {
            // Fail open: back on the original conversation.
            tracing::warn!(session = %session.id, error = %e.message, "transcript rollover: the continuation did not start; back on the original");
            self.surgery_switch(session, Some(sid.clone()), &c.id, "claude");
            let _ = self.child_for(session).await;
            return Ok(refused(&format!("resume failed: {}", e.message)));
        }
        let report = json!({
            "applied": true,
            "agentSessionId": c.id,
            "previousAgentSessionId": sid,
            "original": file.display().to_string(),
            "continuation": c.path.display().to_string(),
            "bytesBefore": c.from_bytes,
            "bytesAfter": c.bytes,
            "records": c.records,
            "bound": bound,
        });
        self.append(session, "mux", KIND, report.clone());
        tracing::info!(session = %session.id, before = c.from_bytes, after = c.bytes, "transcript rollover: continued on a fresh transcript");
        Ok(report)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transcript_rollover_tests.rs"]
mod tests;
