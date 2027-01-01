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
//! turn lock free), as surgery's swap; and as its agent starts (`rollover_at_start`), before the
//! process resumes the file: a chat whose next turn always started within [`AFTER_TURN`] was
//! never idle when looked at, so a relay coordinator skipped as "mid-turn" 1,364
//! times on one host and kept a 2.1 GB transcript. On for every Claude chat;
//! `ACPMUX_TRANSCRIPT_ROLLOVER_BYTES` in the daemon's environment sets the bound, `0` turns it
//! off.
//!
//! The id it bounds is the one Claude Code runs on. A process can move to another id under acpmux
//! (the `claude` wrapper resumes a transcript past `SR2_RESUME_FORK_MB` with `--fork-session`):
//! acpmux kept the old id, so it bounded a file nothing wrote any more, and each later start
//! forked the old file again, losing the turns of the fork before it (2026-12-09:
//! 1,136 records of one fork were in none that followed). After each turn the id Claude Code
//! reported in its `system/init` becomes the chat's (`adopt_reported_claude_id`), the old one
//! kept in its history, as a rollover's is.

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

/// Validates the transcript's bounded tail. With a new id, also prepares the rewritten
/// records. A preflight without an id neither writes a file nor serializes a continuation.
fn read_continuation(
    file: &Path,
    id: Option<&str>,
    tail: u64,
) -> anyhow::Result<(u64, Vec<String>)> {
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
            if let Some(id) = id {
                record["sessionId"] = Value::String(id.to_owned());
            }
        }
        if id.is_some() {
            lines.push(serde_json::to_string(&record)?);
        }
    }
    anyhow::ensure!(named, "no record names the session");
    anyhow::ensure!(open.is_empty(), "a tool call has no result yet: the turn is not over");
    Ok((len, lines))
}

fn preflight_claude(file: &Path, tail: u64) -> anyhow::Result<()> {
    read_continuation(file, None, tail).map(|_| ())
}

/// Copies `file` from its last compaction on to `<id>.jsonl` beside it, never over a file.
/// A refused continuation leaves the original intact. Even after a successful preflight,
/// validate the final transcript again: the exiting harness may have appended records.
pub fn continuation_claude(file: &Path, id: &str, tail: u64) -> anyhow::Result<Continuation> {
    let (len, lines) = read_continuation(file, Some(id), tail)?;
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

/// The transcript lookup is asynchronous. Its source must still be the same when the
/// turn lock is acquired, including the account/profile that selects the transcript store.
fn same_rollover_source(
    before: &crate::store::SessionMeta,
    now: &crate::store::SessionMeta,
) -> bool {
    before.agent_session_id == now.agent_session_id
        && before.agent_session_family == now.agent_session_family
        && before.harness == now.harness
        && before.preset == now.preset
        && before.credential_connection == now.credential_connection
        && before.claude_profile == now.claude_profile
        && before.chat_store == now.chat_store
        && before.session_env == now.session_env
        && before.cwd == now.cwd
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
        if !stored {
            return;
        }
        let (hub, session) = (Arc::clone(self), Arc::clone(session));
        // The hub's scope owns it: shutdown cancels the wait and joins it, so no rollover starts after the hub closes.
        self.scope.spawn_until_cancelled("transcript-rollover", async move {
            // Recording the id the process actually uses is a correctness fix, independent
            // of whether size-based rollover has been disabled.
            hub.adopt_reported_claude_id(&session).await;
            if bound().is_none() {
                return;
            }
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
        // A previous rollover or route switch may have completed during the lookup.
        // Recheck under the turn lock before detaching any child.
        if !session.read_meta(|now| same_rollover_source(&meta, now)) {
            return Ok(refused("transcript source changed"));
        }
        if session.turn().is_some()
            || !session.pending_permissions().is_empty()
            || self.holds_work_below(session)
        {
            return Ok(refused("mid-turn"));
        }
        let had_child = session.child.lock().await.is_some();
        if had_child {
            // Refuse an unusable continuation before disturbing the live harness. The turn
            // lock is held, and the preflight neither writes a copy nor changes session ids.
            let read = file.clone();
            let checked =
                tokio::task::spawn_blocking(move || preflight_claude(&read, TAIL_MAX_BYTES))
                    .await
                    .map_err(anyhow::Error::from)
                    .and_then(|r| r);
            if let Err(e) = checked {
                return Ok(refused(&e.to_string()));
            }
            // A route switch or another lifecycle operation may have changed the native id
            // while we read. Never roll over the old transcript in that case.
            if !session.read_meta(|now| same_rollover_source(&meta, now)) {
                return Ok(refused("transcript source changed"));
            }
            if self.shutting_down()
                || session.turn().is_some()
                || !session.pending_permissions().is_empty()
                || self.holds_work_below(session)
            {
                return Ok(refused("no longer idle"));
            }
            self.detach_child(session).await;
        }
        // Re-read the final transcript after the harness exits, including any last writes.
        // If the final copy is refused, the original conversation is still available.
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

/// The chat's id once its process reports `live`: `Some((from, to))` when a stored Claude chat
/// recorded `recorded` and its process runs on another bare id, else `None`.
pub(crate) fn adoption(
    family: Option<&str>,
    recorded: Option<&str>,
    live: Option<&str>,
) -> Option<(String, String)> {
    let (from, to) = (recorded?, live?);
    (matches!(family, None | Some("claude")) && crate::adopt::is_bare_id(to) && from != to)
        .then(|| (from.to_owned(), to.to_owned()))
}

/// What a start does with `file` (`len` bytes) under `bound`: `None` below it, else the
/// continuation under `id`, or why there is none (the original is then resumed).
pub(crate) fn continuation_at_start(
    file: &Path,
    len: u64,
    bound: u64,
    id: &str,
) -> Option<anyhow::Result<Continuation>> {
    (len >= bound).then(|| continuation_claude(file, id, TAIL_MAX_BYTES))
}

/// A rollover a chat's log records (a [`KIND`] record that was applied): the conversation it
/// left, the continuation it runs on since, and their files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Recorded {
    /// The conversation before the rollover.
    pub from: String,
    /// The continuation the chat runs on since.
    pub to: String,
    /// Made as the agent started (`rollover_at_start`), before the process resumed anything.
    pub at_start: bool,
    pub original: PathBuf,
    pub continuation: PathBuf,
    /// The continuation's size as written.
    pub bytes: u64,
}

/// The rollover a [`KIND`] record's payload records: `None` for one that was not applied, or
/// that does not name both conversations and files.
pub(crate) fn recorded(msg: &Value) -> Option<Recorded> {
    let text = |key: &str| msg.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    if msg.get("applied") != Some(&Value::Bool(true)) {
        return None;
    }
    Some(Recorded {
        from: text("previousAgentSessionId")?.to_owned(),
        to: text("agentSessionId")?.to_owned(),
        at_start: text("at") == Some("start"),
        original: PathBuf::from(text("original")?),
        continuation: PathBuf::from(text("continuation")?),
        bytes: msg.get("bytesAfter").and_then(Value::as_u64)?,
    })
}

/// Whether `now` is the continuation a chat recorded for conversation `asked`: one of its own
/// rollovers (`rollovers`) left `asked` for `now`. An id the chat did not record that way is
/// another conversation, however the chat came to run on it.
pub(crate) fn continues(rollovers: &[Recorded], asked: &str, now: &str) -> bool {
    rollovers.iter().any(|r| r.from == asked && r.to == now)
}

/// The copy a start that failed may remove, `None` to keep it: one made as the agent started,
/// still exactly as written (nothing was added to it, so the original holds all of it), a
/// file named for its id beside the original, and never the original.
pub(crate) fn unused_copy(r: &Recorded) -> Option<&Path> {
    let named = r.continuation.file_name().and_then(|n| n.to_str())
        == Some(format!("{}.jsonl", r.to).as_str());
    let beside =
        r.continuation.parent().is_some() && r.continuation.parent() == r.original.parent();
    let as_written =
        std::fs::symlink_metadata(&r.continuation).is_ok_and(|m| m.is_file() && m.len() == r.bytes);
    (r.at_start
        && crate::adopt::is_bare_id(&r.to)
        && r.from != r.to
        && named
        && beside
        && r.continuation != r.original
        && as_written)
        .then_some(r.continuation.as_path())
}

impl Hub {
    /// After a turn: the id Claude Code reported becomes the chat's when it is another
    /// (module docs). Answers the adopted id.
    pub(in crate::hub) async fn adopt_reported_claude_id(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) -> Option<String> {
        let child = session.child.lock().await.clone()?;
        let live = child.claude_state().await?.session_id;
        let (family, recorded) =
            session.read_meta(|m| (m.agent_session_family.clone(), m.agent_session_id.clone()));
        let (from, to) = adoption(family.as_deref(), recorded.as_deref(), live.as_deref())?;
        self.surgery_switch(session, Some(to.clone()), &from, "claude");
        self.append(
            session,
            "mux",
            "agent_session_adopted",
            json!({"agentSessionId": to, "previousAgentSessionId": from}),
        );
        tracing::info!(session = %session.id, from = %from, to = %to, "the Claude process runs on another conversation id: the chat records it");
        Some(to)
    }

    /// As `session`'s agent starts on `sid`, before anything resumes it: a transcript past the
    /// bound continues on a fresh one, recorded as the chat's id. Answers the id to resume.
    pub(in crate::hub) async fn rollover_at_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        sid: &str,
    ) -> Option<String> {
        let bound = bound()?;
        if !crate::adopt::is_bare_id(sid) {
            return None;
        }
        let meta = session.meta();
        let (is_claude, env) = self.harness_env(&meta).await;
        if !is_claude || !matches!(meta.agent_session_family.as_deref(), None | Some("claude")) {
            return None;
        }
        let root = self.harness_homes().with_env(&[&env]).claude.clone();
        let (look, id) = (sid.to_owned(), uuid::Uuid::now_v7().to_string());
        let (file, made) = tokio::task::spawn_blocking(move || {
            let file = crate::adopt::find_claude(&root, &look)?;
            let len = std::fs::metadata(&file).ok()?.len();
            continuation_at_start(&file, len, bound, &id).map(|made| (file, made))
        })
        .await
        .ok()
        .flatten()?;
        let c = match made {
            Ok(c) => c,
            Err(e) => {
                tracing::info!(session = %session.id, error = %e, "transcript rollover at start skipped: the original is resumed");
                return None;
            }
        };
        self.surgery_switch(session, Some(c.id.clone()), sid, "claude");
        self.append(
            session,
            "mux",
            KIND,
            json!({
                "applied": true,
                "at": "start",
                "agentSessionId": c.id,
                "previousAgentSessionId": sid,
                "original": file.display().to_string(),
                "continuation": c.path.display().to_string(),
                "bytesBefore": c.from_bytes,
                "bytesAfter": c.bytes,
                "records": c.records,
                "bound": bound,
            }),
        );
        tracing::info!(session = %session.id, before = c.from_bytes, after = c.bytes, "transcript rollover at start: continued on a fresh transcript");
        Some(c.id)
    }

    /// The rollovers `session`'s own log records, oldest first.
    pub(in crate::hub) fn rollovers(&self, session: &Session) -> Vec<Recorded> {
        let mut found = Vec::new();
        let _ = self.scan_events(&session.id, 0, &mut |e| {
            if e.dir == "mux" && e.kind == KIND {
                found.extend(recorded(&e.msg));
            }
            true
        });
        found
    }

    /// A start that failed leaves no copy behind: removes the continuations `rollovers` (the
    /// chat's own, read before it was removed, as its log goes with it) made as its agent
    /// started and nothing used since ([`unused_copy`]). Only once the chat is gone for good,
    /// and never a conversation a chat runs on. The original is never touched.
    pub(in crate::hub) fn remove_unused_continuations(
        &self,
        session: &Session,
        rollovers: &[Recorded],
    ) {
        if !session.purged.load(Ordering::SeqCst) {
            return;
        }
        for r in rollovers {
            let Some(file) = unused_copy(r) else { continue };
            let runs = self
                .sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .values()
                .any(|s| s.read_meta(|m| m.agent_session_id.as_deref() == Some(r.to.as_str())));
            if runs {
                continue;
            }
            match std::fs::remove_file(file) {
                Ok(()) => {
                    tracing::info!(session = %session.id, bytes = r.bytes, "transcript rollover at start: the start failed, its unused continuation is removed");
                }
                Err(e) => {
                    tracing::warn!(session = %session.id, error = %e, "transcript rollover at start: the start failed and its unused continuation stays");
                }
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transcript_rollover_tests.rs"]
mod tests;
