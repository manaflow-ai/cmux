//! `_acpmux/subagent_transcript`: one subagent's transcript, a page at a time, read from the
//! files Claude Code writes for one of this daemon's chats. A workflow's agents never stream into
//! the chat, and a run can have a thousand, so the pane pulls the one a person opens instead of
//! acpmux pushing them all into the chat's log. The reply goes to the caller only: no page is
//! ever written to the chat's log.
//!
//! Where: the chat's Claude store (its profile's `CLAUDE_CONFIG_DIR`, else `~/.claude`) holds its
//! session as `projects/<project>/<session>.jsonl` (`adopt::find_claude`) and its subagents
//! under `projects/<project>/<session>/subagents`: a workflow agent's as
//! `workflows/<runId>/agent-<agentId>.jsonl`, a background agent's as `agent-<agentId>.jsonl`.
//!
//! A caller may name the Agent tool call instead (`toolUseId`, a `toolu_…` id): the transcript is
//! then the one whose sibling `agent-<id>.meta.json` names that call. A background agent's file
//! name is not the `agentId` its parent's tool result reports (Claude Code 2.1.337: the result
//! says `a0a9c2a310e4ed870`, every line inside says it too, the file is
//! `agent-a0a9c2a310e4ed870.jsonl`), so the call id is the one link a pane always has. With both,
//! the `agentId` file is tried first and the call's when it is missing. The folder scan is bounded
//! (`META_SCAN` names, `META_BYTES` of each meta) and every file is opened as the transcript is.
//! Only this chat's recorded Claude session folders and readable fork ancestors are tried.
//! Neither a workflow index nor a sibling session folder grants access.
//!
//! A transcript the host's disk hygiene compressed in place (`agent-<agentId>.jsonl.zst`, zstd up
//! to `--long=31`, host tooling) is read the same way, decompressed: on
//! most subagent transcripts on a long-running host were `.zst` (2026-12-10), and every one of
//! them answered `transcript.missing`, so the pane showed nothing for most past agents.
//!
//! The caller names plain ids, never a path, and nothing the harness says becomes one: the
//! project folder comes from the store, and the file is opened below it one component at a time
//! without following a link or crossing a mount (`media_read::open_regular_below`).
//!
//! The store is the one the chat's agent runs with: its profile's env as the spawn builds it
//! (defaults, preset, chat store and session env, `~` expanded: `Hub::spawn_profile_for`).
//!
//! A page is the lines before `before` (the end when absent), or with `after` the lines from it
//! on (a live view's next lines): at most `limit` lines and about `PAGE_BYTES` of updates, with
//! at least one line. `start` and `end` are the cursors of the next older and newer pages. A
//! transcript over `FILE_BYTES` is read from its last `FILE_BYTES` (`truncated`), and its line
//! numbers count from there. Up to `REPLAY_BEFORE` lines before a page are replayed with it,
//! off the runtime, so its calls pair with their results.

use super::Hub;
use super::media_read::refused;
use crate::block_on::BlockOnErased as _;
use crate::rpc::RpcError;
use serde_json::{Value, json};
use std::ffi::OsString;
use std::fs::File;
use std::path::PathBuf;

/// Lines a page holds unless the request asks for fewer, and the most it may ask for.
const PAGE_LINES: usize = 200;
const MAX_LINES: usize = 500;
/// The most of a transcript read.
const FILE_BYTES: u64 = 32 << 20;
/// About the most a page's updates hold, serialized; one line's past it go as an `omitted` stub.
const PAGE_BYTES: usize = 4 << 20;
/// The most of a transcript parsed for one page, the page and the lines replayed before it.
const PARSE_BYTES: usize = 16 << 20;
/// The most lines indexed: a transcript of more is read from its last ones (`truncated`).
const INDEXED_LINES: usize = 1 << 20;

/// Lines before a page replayed with it, so a call there pairs with its result on the page.
const REPLAY_BEFORE: usize = 1000;

/// The most names of a subagents folder looked at for a `toolUseId`, and the most of one
/// `agent-<id>.meta.json` read.
const META_SCAN: usize = 4096;
const META_BYTES: u64 = 64 << 10;

/// Transcript reads running at once on this daemon: each replays a transcript, which is CPU work.
static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

/// The `initialize` feature of a daemon that serves `_acpmux/subagent_transcript`; a peer that
/// does not list it is never sent one (`peer_forward.rs`).
pub const FEATURE: &str = "subagentTranscript";

/// The `initialize` feature of a daemon whose `_acpmux/subagent_transcript` takes `toolUseId`.
pub const TOOL_USE_FEATURE: &str = "subagentTranscriptToolUse";

pub(crate) async fn handle(hub: &std::sync::Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(params)?)?;
    if session.purged.load(std::sync::atomic::Ordering::SeqCst) {
        return Err(RpcError::invalid_params("no such chat"));
    }
    let meta = session.meta();
    // The store the chat's agent runs with, from its profile's env as the spawn builds it.
    let (profile, defaults) = {
        let cfg = hub.config.read().await;
        let profile = super::resolve::session_profile_for_meta(&cfg, &meta)
            .map_err(RpcError::invalid_params)?;
        (profile, cfg.defaults_for(&meta.harness))
    };
    let profile = hub.read_profile_for(&meta, &profile, &defaults.env).await?;
    let is_antigravity = super::stream::is_antigravity_meta(&meta)
        || crate::config::derive_family(&meta.harness, &profile) == "antigravity";
    if is_antigravity {
        return handle_antigravity(hub, &session, params).await;
    }
    if profile.kind != crate::config::HarnessKind::ClaudeStdio {
        return Err(refused(
            "transcript.harness",
            "only Claude Code and Antigravity chats have subagent transcripts",
        ));
    }
    let text = |key: &str| params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    let plain = |key: &str| match text(key) {
        Some(id) if plain_id(id) => Ok(Some(id.to_owned())),
        Some(_) => Err(refused("transcript.id", &format!("{key} must be a plain id"))),
        None => Ok(None),
    };
    let (agent, tool_use) = (plain("agentId")?, plain("toolUseId")?);
    if agent.is_none() && tool_use.is_none() {
        return Err(refused("transcript.id", "agentId or toolUseId must be a plain id"));
    }
    let run = match text("runId") {
        Some(run) if run.strip_prefix("wf_").is_some_and(plain_id) => Some(run.to_owned()),
        Some(_) => return Err(refused("transcript.id", "runId must be a workflow run id (wf_…)")),
        None => None,
    };
    let home = crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[&profile.env])
        .ok_or_else(|| refused("transcript.none", "the chat's Claude store is not known"))?;
    let _turn = READS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
    let sessions = readable_claude_sessions(hub, meta, home).await;
    let number =
        |key: &str| params.get(key).and_then(Value::as_u64).and_then(|v| usize::try_from(v).ok());
    let limit = number("limit").unwrap_or(PAGE_LINES).clamp(1, MAX_LINES);
    let (before, after) = (number("before"), number("after"));
    let (text, truncated) = tokio::task::spawn_blocking(move || {
        find(&sessions, run.as_deref(), agent.as_deref(), tool_use.as_deref())
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))??;
    let total = text.lines.len();
    let (start, end) = window(total, limit, before, after);
    let (start, end, from) = text.bounded(start, end, after.is_some());
    // Parsed and replayed off the runtime: a page and the lines before it are CPU work. A line
    // over `PAGE_BYTES` is never parsed: it goes as an `omitted` stub (`fit`).
    let per_line = tokio::task::spawn_blocking(move || {
        let replayed: Vec<Value> = (from..end).map(|at| text.message(at)).collect();
        let huge: Vec<Option<usize>> =
            (start..end).map(|at| Some(text.len_of(at)).filter(|n| *n > PAGE_BYTES)).collect();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .build()
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let mut per_line = runtime.block_on_erased(crate::claude_stdio::agent_transcript::replay(
            &replayed,
            start - from,
            from == 0 && !truncated,
        ));
        for (updates, bytes) in per_line.iter_mut().zip(huge) {
            if let Some(bytes) = bytes {
                *updates = vec![omitted(bytes)];
            }
        }
        Ok::<_, RpcError>(per_line)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))??;
    let (start, end, updates) = fit(per_line, start, end, after.is_some());
    Ok(json!({"updates": updates, "lines": total, "start": start, "end": end,
        "truncated": truncated}))
}

/// `_acpmux/subagent_transcript` for an Antigravity (`agy acp`) chat: resolves a child
/// `conversationId` owned by this chat (or a verified fork ancestor) from `agentId` or
/// `toolUseId`, opens `<antigravity_home>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`
/// safely below the store root, and replays the requested page into ACP updates.
async fn handle_antigravity(
    hub: &std::sync::Arc<Hub>,
    session: &std::sync::Arc<super::Session>,
    params: &Value,
) -> Result<Value, RpcError> {
    let text = |key: &str| params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    let plain = |key: &str| match text(key) {
        Some(id) if plain_id(id) => Ok(Some(id.to_owned())),
        Some(_) => Err(refused("transcript.id", &format!("{key} must be a plain id"))),
        None => Ok(None),
    };
    let (agent, tool_use) = (plain("agentId")?, plain("toolUseId")?);
    if agent.is_none() && tool_use.is_none() {
        return Err(refused("transcript.id", "agentId or toolUseId must be a plain id"));
    }
    if let Some(run) = text("runId")
        && !run.strip_prefix("wf_").is_some_and(plain_id)
    {
        return Err(refused("transcript.id", "runId must be a workflow run id (wf_…)"));
    }
    let _turn = READS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
    let conv_id =
        readable_antigravity_conversation(hub, session, agent.as_deref(), tool_use.as_deref())
            .await
            .ok_or_else(|| refused("transcript.missing", "no such transcript"))?;
    let homes = hub.antigravity_homes_for(session).await;
    let number =
        |key: &str| params.get(key).and_then(Value::as_u64).and_then(|v| usize::try_from(v).ok());
    let limit = number("limit").unwrap_or(PAGE_LINES).clamp(1, MAX_LINES);
    let (before, after) = (number("before"), number("after"));
    let (text, truncated) = tokio::task::spawn_blocking(move || read_antigravity(&homes, &conv_id))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
    let total = text.lines.len();
    let (start, end) = window(total, limit, before, after);
    let (start, end, from) = text.bounded(start, end, after.is_some());
    let per_line = tokio::task::spawn_blocking(move || {
        let replayed: Vec<Value> = (from..end).map(|at| text.json_line(at)).collect();
        let huge: Vec<Option<usize>> =
            (start..end).map(|at| Some(text.len_of(at)).filter(|n| *n > PAGE_BYTES)).collect();
        let mut per_line = crate::antigravity_transcript::replay(&replayed, start - from);
        for (updates, bytes) in per_line.iter_mut().zip(huge) {
            if let Some(bytes) = bytes {
                *updates = vec![omitted(bytes)];
            }
        }
        Ok::<_, RpcError>(per_line)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))??;
    let (start, end, updates) = fit(per_line, start, end, after.is_some());
    Ok(json!({"updates": updates, "lines": total, "start": start, "end": end,
        "truncated": truncated}))
}

async fn readable_antigravity_conversation(
    hub: &std::sync::Arc<Hub>,
    session: &std::sync::Arc<super::Session>,
    agent: Option<&str>,
    tool_use: Option<&str>,
) -> Option<String> {
    const MAX_FORK_DEPTH: usize = 64;
    let mut current = std::sync::Arc::clone(session);
    let mut visited = std::collections::HashSet::new();
    for _ in 0..MAX_FORK_DEPTH {
        let meta = current.meta();
        if !visited.insert(meta.id.clone()) {
            break;
        }
        let found = current
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .antigravity_conversation_for(agent, tool_use);
        if found.is_some() {
            return found;
        }
        let parent = meta.parent_id.as_ref().filter(|_| meta.fork_seq.is_some())?;
        let ancestor = hub.session_get(parent)?;
        if ancestor.purged.load(std::sync::atomic::Ordering::SeqCst) {
            break;
        }
        if !super::fork_transcript_auth::verified_parent(hub, &meta, &ancestor).await {
            break;
        }
        current = ancestor;
    }
    None
}

fn read_antigravity(homes: &[PathBuf], conv_id: &str) -> Result<(Text, bool), RpcError> {
    for home in homes {
        let mut parts: Vec<OsString> = vec![
            "brain".into(),
            conv_id.into(),
            ".system_generated".into(),
            "logs".into(),
            "transcript.jsonl".into(),
        ];
        if let Ok(file) = super::media_read::open_regular_below(home, &parts) {
            return lines_of(file);
        }
        parts.pop();
        parts.push("transcript.jsonl.zst".into());
        if let Ok(file) = super::media_read::open_regular_below(home, &parts) {
            return lines_of_zst(file);
        }
    }
    Err(refused("transcript.missing", "no such transcript"))
}

/// Bound corrupted/imported ancestry as well as cycles. Forks clear `lineage`; only their
/// explicit parent IDs grant ancestry. Exact local IDs also enforce the peer-origin contract:
/// a peer (including a paired device) gains no local ancestor access from a remote cached chat.
/// No name/prefix resolution, peer forwarding, event payload or workflow index participates.
async fn readable_claude_sessions(
    hub: &std::sync::Arc<Hub>,
    mut meta: crate::store::SessionMeta,
    home: PathBuf,
) -> Vec<(PathBuf, String)> {
    const MAX_FORK_DEPTH: usize = 64;
    let mut home = Some(home);
    let mut visited = std::collections::HashSet::new();
    let mut folders = std::collections::HashSet::new();
    let mut allowed = Vec::new();
    for _ in 0..MAX_FORK_DEPTH {
        if !visited.insert(meta.id.clone()) {
            break;
        }
        if let Some(home) = home {
            for id in meta.claude_session_ids().filter(|id| plain_id(id)) {
                let folder = (home.clone(), id.to_owned());
                if folders.insert(folder.clone()) {
                    allowed.push(folder);
                }
            }
        }
        let Some(parent) = meta.parent_id.as_ref().filter(|_| meta.fork_seq.is_some()) else {
            break;
        };
        // An evicted ancestor comes back (`evict.rs`): the chain reads on through it.
        let ancestor = hub.session_get(parent);
        let Some(ancestor) = ancestor else { break };
        if ancestor.purged.load(std::sync::atomic::Ordering::SeqCst) {
            break;
        }
        if !super::fork_transcript_auth::verified_parent(hub, &meta, &ancestor).await {
            break;
        }
        meta = ancestor.meta();
        // Each ancestor uses its own configured store. An unreadable or non-Claude ancestor
        // contributes no folders; walking its parent still permits a readable grandparent.
        home = ancestor_claude_home(hub, &meta).await;
    }
    allowed
}

/// The Claude store a chat's agent runs with (its profile's env as the spawn builds it); none
/// for a chat that is not a Claude Code one. `hub/native_history.rs` reads a chat's own
/// transcript from it.
pub(super) async fn claude_home(hub: &Hub, meta: &crate::store::SessionMeta) -> Option<PathBuf> {
    ancestor_claude_home(hub, meta).await
}

async fn ancestor_claude_home(hub: &Hub, meta: &crate::store::SessionMeta) -> Option<PathBuf> {
    let (claude, env) = hub.launch_env(meta).await?;
    if !claude {
        return None;
    }
    crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[&env])
}

/// An id that names one folder or file and nothing else: ASCII letters, digits, `-` and `_`.
pub(super) fn plain_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// A transcript as read: its bytes and the byte range of each of its lines, so only the lines a
/// page needs are ever parsed.
struct Text {
    bytes: Vec<u8>,
    /// Each line's start and length in `bytes`: a 32 MiB read fits `u32`.
    lines: Vec<(u32, u32)>,
}

impl Text {
    fn len_of(&self, at: usize) -> usize {
        self.lines.get(at).map_or(0, |(_, len)| *len as usize)
    }

    /// Line `at` parsed as JSON when within `PAGE_BYTES`, else `Value::Null`.
    fn json_line(&self, at: usize) -> Value {
        let line = self
            .lines
            .get(at)
            .filter(|(_, len)| *len as usize <= PAGE_BYTES)
            .and_then(|(start, len)| self.bytes.get(*start as usize..(*start + *len) as usize));
        line.and_then(|line| serde_json::from_slice::<Value>(line).ok()).unwrap_or(Value::Null)
    }

    /// Line `at` as the replay reads it: a `user` or `assistant` message, else null (the replay
    /// passes over it). A line over `PAGE_BYTES` is never parsed.
    fn message(&self, at: usize) -> Value {
        let line = self
            .lines
            .get(at)
            .filter(|(_, len)| *len as usize <= PAGE_BYTES)
            .and_then(|(start, len)| self.bytes.get(*start as usize..(*start + *len) as usize));
        line.and_then(|line| serde_json::from_slice::<Value>(line).ok())
            .filter(|line| {
                matches!(line.get("type").and_then(Value::as_str), Some("user" | "assistant"))
            })
            .unwrap_or(Value::Null)
    }

    /// The page `start..end` cut to `PARSE_BYTES` of source (a forward page keeps its first lines,
    /// one read back its last, at least one), and where its replay starts: up to `REPLAY_BEFORE`
    /// lines before it, within the same budget.
    fn bounded(&self, mut start: usize, mut end: usize, forward: bool) -> (usize, usize, usize) {
        let mut bytes: usize = (start..end).map(|at| self.len_of(at)).sum();
        while bytes > PARSE_BYTES && end - start > 1 {
            if forward {
                end -= 1;
                bytes -= self.len_of(end);
            } else {
                bytes -= self.len_of(start);
                start += 1;
            }
        }
        let mut from = start;
        while from > 0
            && start - from < REPLAY_BEFORE
            && bytes + self.len_of(from - 1) <= PARSE_BYTES
        {
            from -= 1;
            bytes += self.len_of(from);
        }
        (start, end, from)
    }
}

/// The transcript of agent `agent`, and whether only its end was read (it was longer than
/// `FILE_BYTES`, or had more than `INDEXED_LINES` lines). Blocking.
#[cfg(all(test, acpmux_tests_hub))]
fn read(
    sessions: &[(PathBuf, String)],
    run: Option<&str>,
    agent: &str,
) -> Result<(Text, bool), RpcError> {
    find(sessions, run, Some(agent), None)
}

/// The transcript named by `agent`, else by the Agent tool call `tool_use` (the agent whose
/// `agent-<id>.meta.json` names it), in the readable sessions in order. Blocking.
fn find(
    sessions: &[(PathBuf, String)],
    run: Option<&str>,
    agent: Option<&str>,
    tool_use: Option<&str>,
) -> Result<(Text, bool), RpcError> {
    let folders: Vec<(PathBuf, Vec<OsString>)> = sessions
        .iter()
        .filter_map(|(home, session)| {
            let own = crate::adopt::find_claude(home, session)?;
            let mut parts: Vec<OsString> = vec![session.into(), "subagents".into()];
            if let Some(run) = run {
                parts.extend(["workflows".into(), run.into()]);
            }
            Some((own.parent()?.to_path_buf(), parts))
        })
        .collect();
    if let Some(agent) = agent {
        for (project, folder) in &folders {
            if let Some(found) = open_agent(project, folder, agent) {
                return found;
            }
        }
    }
    if let Some(tool_use) = tool_use {
        for (project, folder) in &folders {
            for agent in agents_of_call(project, folder, tool_use) {
                if let Some(found) = open_agent(project, folder, &agent) {
                    return found;
                }
            }
        }
    }
    Err(refused("transcript.missing", "no such transcript"))
}

/// `agent-<agent>.jsonl` in `folder` below `project`, or its `.zst` sibling; none when neither
/// opens.
fn open_agent(
    project: &std::path::Path,
    folder: &[OsString],
    agent: &str,
) -> Option<Result<(Text, bool), RpcError>> {
    let mut parts = folder.to_vec();
    parts.push(format!("agent-{agent}.jsonl").into());
    if let Ok(file) = super::media_read::open_regular_below(project, &parts) {
        return Some(lines_of(file));
    }
    // Compressed in place by disk hygiene: the same transcript, byte for byte.
    parts.pop();
    parts.push(format!("agent-{agent}.jsonl.zst").into());
    let file = super::media_read::open_regular_below(project, &parts).ok()?;
    Some(lines_of_zst(file))
}

/// The agents in `folder` whose `agent-<id>.meta.json` names the Agent tool call `tool_use`, in
/// name order. Only the folder's names are listed by path; each meta is opened as a transcript is
/// (no link, no other mount, one name), so a listed name from a linked folder opens nothing.
fn agents_of_call(project: &std::path::Path, folder: &[OsString], tool_use: &str) -> Vec<String> {
    use std::io::Read;
    let dir = folder.iter().fold(project.to_path_buf(), |dir, part| dir.join(part));
    let Ok(entries) = std::fs::read_dir(&dir) else { return Vec::new() };
    let mut agents: Vec<String> = entries
        .take(META_SCAN)
        .filter_map(|entry| {
            let name = entry.ok()?.file_name();
            let agent = name.to_str()?.strip_prefix("agent-")?.strip_suffix(".meta.json")?;
            plain_id(agent).then(|| agent.to_owned())
        })
        .filter(|agent| {
            let mut parts = folder.to_vec();
            parts.push(format!("agent-{agent}.meta.json").into());
            let Ok(file) = super::media_read::open_regular_below(project, &parts) else {
                return false;
            };
            let mut bytes = Vec::new();
            if file.take(META_BYTES).read_to_end(&mut bytes).is_err() {
                return false;
            }
            serde_json::from_slice::<Value>(&bytes)
                .ok()
                .is_some_and(|meta| meta.get("toolUseId").and_then(Value::as_str) == Some(tool_use))
        })
        .collect();
    agents.sort();
    agents
}

/// The opened transcript's lines, from its last `FILE_BYTES` when it is longer and its last
/// `INDEXED_LINES` lines when it has more, and whether either cut it. A line the byte cut fell
/// inside is left out; one it fell just before is kept.
fn lines_of(mut file: File) -> Result<(Text, bool), RpcError> {
    use std::io::{Read, Seek, SeekFrom};
    let unreadable = |_| refused("transcript.unreadable", "the transcript could not be read");
    let size = file.metadata().map_err(unreadable)?.len();
    let truncated = size > FILE_BYTES;
    // One byte before the window says whether its first line is whole.
    let lead = u64::from(truncated);
    if truncated {
        file.seek(SeekFrom::Start(size - FILE_BYTES - lead)).map_err(unreadable)?;
    }
    let mut bytes = Vec::new();
    file.take(FILE_BYTES + lead).read_to_end(&mut bytes).map_err(unreadable)?;
    Ok(index(bytes, truncated))
}

/// `lines_of` for a transcript compressed with zstd: decompressed as a stream, keeping only its
/// last `FILE_BYTES` (and the byte before them), so memory stays bounded whatever it holds.
fn lines_of_zst(file: File) -> Result<(Text, bool), RpcError> {
    use std::io::Read;
    let unreadable = |_| refused("transcript.unreadable", "the transcript could not be read");
    let mut decoder = zstd::stream::read::Decoder::new(file).map_err(unreadable)?;
    // Disk hygiene may compress with `--long=31`: a 2 GiB window the default decoder refuses.
    decoder.window_log_max(31).map_err(unreadable)?;
    let keep = usize::try_from(FILE_BYTES + 1).unwrap_or(usize::MAX);
    let (mut bytes, mut chunk) = (Vec::new(), vec![0u8; 1 << 20]);
    let mut cut = false;
    loop {
        let n = decoder.read(&mut chunk).map_err(unreadable)?;
        let Some(got) = chunk.get(..n).filter(|got| !got.is_empty()) else { break };
        bytes.extend_from_slice(got);
        if bytes.len() > 2 * keep {
            bytes.drain(..bytes.len() - keep);
            cut = true;
        }
    }
    if bytes.len() > keep {
        bytes.drain(..bytes.len() - keep);
        cut = true;
    }
    Ok(index(bytes, cut))
}

/// The line index of a transcript's bytes. When `truncated`, `bytes` starts one byte before the
/// window, which says whether the window's first line is whole; a line the cut fell inside is left
/// out. At most the last `INDEXED_LINES` lines are kept.
fn index(bytes: Vec<u8>, truncated: bool) -> (Text, bool) {
    let mut at = 0;
    if truncated {
        at = match bytes.first() {
            Some(b'\n') => 1,
            _ => bytes.iter().position(|b| *b == b'\n').map_or(bytes.len(), |end| end + 1),
        };
    }
    // The last `INDEXED_LINES` lines at most: a file of millions of short lines keeps a bounded index.
    let mut lines = std::collections::VecDeque::new();
    let mut dropped = false;
    while at < bytes.len() {
        let end = bytes.get(at..).and_then(|rest| rest.iter().position(|b| *b == b'\n'));
        let end = end.map_or(bytes.len(), |n| at + n);
        if end > at {
            let (start, len) = (u32::try_from(at), u32::try_from(end - at));
            if let (Ok(start), Ok(len)) = (start, len) {
                lines.push_back((start, len));
            }
            if lines.len() > INDEXED_LINES {
                lines.pop_front();
                dropped = true;
            }
        }
        at = end + 1;
    }
    (Text { bytes, lines: lines.into() }, truncated || dropped)
}

/// The stub a line goes as when no reply could carry it: what it left out, and how much.
fn omitted(bytes: usize) -> Value {
    json!({"sessionUpdate": "omitted",
        "_meta": {"acpmux": {"omitted": {"bytes": bytes, "reason": "too_large"}}}})
}

/// The lines a page holds of `total`: `limit` from `after` on, else `limit` before `before`.
fn window(
    total: usize,
    limit: usize,
    before: Option<usize>,
    after: Option<usize>,
) -> (usize, usize) {
    match after {
        Some(after) => (after.min(total), after.saturating_add(limit).min(total)),
        None => {
            let end = before.unwrap_or(total).min(total);
            (end.saturating_sub(limit), end)
        }
    }
}

/// The page cut to about `PAGE_BYTES` of updates, at least one line: a page read forward
/// (`after`) keeps its first lines, one read back its last, so neither cursor skips a line. A line
/// whose updates alone pass `PAGE_BYTES` goes as one `omitted` stub saying how much it held, so a
/// reply always fits a message and its cursors always move on.
fn fit(
    per_line: Vec<Vec<Value>>,
    start: usize,
    end: usize,
    forward: bool,
) -> (usize, usize, Vec<Value>) {
    let per_line: Vec<Vec<Value>> = per_line
        .into_iter()
        .map(|updates| {
            let bytes: usize = updates.iter().map(|u| u.to_string().len()).sum();
            if bytes <= PAGE_BYTES { updates } else { vec![omitted(bytes)] }
        })
        .collect();
    let sizes: Vec<usize> =
        per_line.iter().map(|ups| ups.iter().map(|u| u.to_string().len()).sum()).collect();
    let mut kept = 0;
    let mut size = 0;
    let order: Box<dyn Iterator<Item = &usize>> =
        if forward { Box::new(sizes.iter()) } else { Box::new(sizes.iter().rev()) };
    for line in order {
        if kept > 0 && size + line > PAGE_BYTES {
            break;
        }
        size += line;
        kept += 1;
    }
    let (start, end, skip) =
        if forward { (start, start + kept, 0) } else { (end - kept, end, per_line.len() - kept) };
    let updates = per_line.into_iter().skip(skip).take(kept).flatten().collect();
    (start, end, updates)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subagent_transcript_tests.rs"]
mod tests;
