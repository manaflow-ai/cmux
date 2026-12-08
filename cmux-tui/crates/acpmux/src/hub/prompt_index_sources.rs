//! Authorized native transcript chain resolution and O(1) direct-seek window reader (`j1:` marks
//! on `_acpmux/native_history`). Nested under [`super`] (`prompt_index_service.rs`).

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::prompt_index_scan::{TranscriptFamily, read_codex_forked_from_id};
use super::{find_native_seed_before, native_prompt_id};
use crate::adopt_replay::{Fold, PAGE_MAX_BYTES, PastTurn};
use crate::hub::native_history::{file_identity, mark as native_mark, transcript, turn_records};
use crate::hub::native_history_chain as chain;
use crate::hub::{Hub, Session};
use crate::rpc::{MAX_MESSAGE_BYTES, RpcError};
use crate::store::now_ms;

/// Target number of turns returned by a single O(1) rail seek window.
const SEEK_WINDOW_TURNS: usize = 10;
/// Soft byte cap once the window already holds at least one complete turn.
const SEEK_SOFT_BYTES: u64 = 4 << 20;
/// Same one MiB JSON-RPC envelope room used by `native_history.rs`.
const REPLY_BYTES: usize = MAX_MESSAGE_BYTES - (1 << 20);
/// Prefix for O(1) direct-seek cursors passed via `_acpmux/native_history`'s `mark` parameter.
const SEEK_PREFIX: &str = "j1:";

/// One native transcript file segment to index (`[0 .. target_len)`).
#[derive(Debug, Clone)]
pub(super) struct NativeSourceSpec {
    pub(super) family: TranscriptFamily,
    pub(super) cache_key: String,
    pub(super) depth: u32,
    pub(super) path: PathBuf,
    pub(super) dev: u64,
    pub(super) ino: u64,
    pub(super) target_len: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct SeekMark {
    pub(crate) family: TranscriptFamily,
    pub(crate) depth: u32,
    pub(crate) offset: u64,
}

/// Parses a `j1:<family>:<depth>:<offset>` direct-seek mark, or returns `None` for normal cursors.
pub(crate) fn parse_seek_mark(mark: &str) -> Option<SeekMark> {
    let rest = mark.strip_prefix(SEEK_PREFIX)?;
    let (fam, rest) = rest.split_once(':')?;
    let (depth, offset) = rest.split_once(':')?;
    let family = TranscriptFamily::parse(fam)?;
    let depth = depth.parse::<u32>().ok().filter(|&d| d <= chain::MAX_DEPTH)?;
    let offset = offset.parse::<u64>().ok()?;
    Some(SeekMark { family, depth, offset })
}

fn stale() -> RpcError {
    RpcError::invalid_params("the transcript changed since this history cursor was read")
        .with_data(json!({"reason": "transcriptRead.stale"}))
}

/// Finds a Codex rollout across `sessions/` and `archived_sessions/`, matching both `.jsonl` and
/// `.jsonl.zst` compressed rollouts (older than 7 days).
fn find_codex_rollout_any(root: &Path, id: &str) -> Option<PathBuf> {
    if !crate::adopt::is_bare_id(id) {
        return None;
    }
    let suffix_plain = format!("-{id}.jsonl");
    let suffix_zst = format!("-{id}.jsonl.zst");
    let mut dirs = vec![(root.join("sessions"), 0u8), (root.join("archived_sessions"), 3u8)];
    while let Some((dir, depth)) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() && depth < 3 {
                dirs.push((path, depth + 1));
            } else if kind.is_file()
                && path.file_name().and_then(|n| n.to_str()).is_some_and(|n| {
                    n.starts_with("rollout-")
                        && (n.ends_with(&suffix_plain) || n.ends_with(&suffix_zst))
                })
            {
                return Some(path);
            }
        }
    }
    None
}

/// Resolves a Codex session's full rollout chain (depth 0 newest -> depth N oldest), following
/// `previous_agent_session_ids` and on-disk `session_meta.payload.forked_from_id` links across
/// both `sessions/` and `archived_sessions/` (`.jsonl` and `.jsonl.zst`).
async fn resolve_codex_chain(
    hub: &Arc<Hub>,
    meta: &crate::store::SessionMeta,
) -> Vec<NativeSourceSpec> {
    let watched = meta.watching.as_ref().filter(|w| w.family == "codex").map(|w| w.file.clone());
    let is_codex = watched.is_some()
        || meta.agent_session_family.as_deref() == Some("codex")
        || meta.family.as_deref() == Some("codex")
        || meta.harness.eq_ignore_ascii_case("codex")
        || meta.harness.to_ascii_lowercase().starts_with("codex-");
    if !is_codex {
        return Vec::new();
    }
    let seed_id =
        meta.agent_session_id.clone().filter(|id| crate::hub::subagent_transcript::plain_id(id));
    let launch_codex_home = hub
        .launch_env(meta)
        .await
        .and_then(|(_, env)| crate::harness_config::config_dir("CODEX_HOME", ".codex", &[&env]));
    let fallback_codex_home =
        hub.harness_homes.lock().unwrap_or_else(|e| e.into_inner()).codex.clone();
    let prev_ids = meta.previous_agent_session_ids.clone();

    tokio::task::spawn_blocking(move || {
        let find_id = |id: &str| -> Option<PathBuf> {
            if let Some(home) = launch_codex_home.as_deref()
                && let Some(found) = find_codex_rollout_any(home, id)
            {
                return Some(found);
            }
            find_codex_rollout_any(&fallback_codex_home, id)
        };

        let mut specs = Vec::new();
        let mut seen_ids: HashSet<String> = HashSet::new();
        let mut seen_inos: HashSet<(u64, u64)> = HashSet::new();
        let mut pending_ids: Vec<String> = Vec::new();

        // Depth 0: current Codex rollout file.
        let root_path = watched.or_else(|| seed_id.as_deref().and_then(find_id));
        if let Some(path) = root_path
            && let Ok(fs_meta) = std::fs::metadata(&path)
            && fs_meta.len() > 0
        {
            let (dev, ino) = file_identity(&fs_meta);
            seen_inos.insert((dev, ino));
            if let Some(id) = seed_id.as_deref() {
                seen_ids.insert(id.to_owned());
            }
            if let Some(parent) = read_codex_forked_from_id(&path)
                && seen_ids.insert(parent.clone())
            {
                pending_ids.push(parent);
            }
            let cache_key = seed_id
                .clone()
                .map(|id| format!("codex:{id}"))
                .unwrap_or_else(|| format!("codex-watched:{dev}:{ino}"));
            specs.push(NativeSourceSpec {
                family: TranscriptFamily::Codex,
                cache_key,
                depth: 0,
                path,
                dev,
                ino,
                target_len: fs_meta.len(),
            });
        }

        for id in prev_ids.into_iter().rev() {
            if crate::hub::subagent_transcript::plain_id(&id) && seen_ids.insert(id.clone()) {
                pending_ids.push(id);
            }
        }

        let mut idx = 0usize;
        while idx < pending_ids.len() && specs.len() <= chain::MAX_DEPTH as usize {
            let id = pending_ids[idx].clone();
            idx += 1;
            let Some(path) = find_id(&id) else {
                continue;
            };
            let Ok(fs_meta) = std::fs::metadata(&path) else {
                continue;
            };
            let len = fs_meta.len();
            if len == 0 {
                continue;
            }
            let (dev, ino) = file_identity(&fs_meta);
            if !seen_inos.insert((dev, ino)) {
                continue;
            }
            if let Some(parent) = read_codex_forked_from_id(&path)
                && seen_ids.insert(parent.clone())
            {
                pending_ids.push(parent);
            }
            let depth = specs.len() as u32;
            specs.push(NativeSourceSpec {
                family: TranscriptFamily::Codex,
                cache_key: format!("codex:{id}"),
                depth,
                path,
                dev,
                ino,
                target_len: len,
            });
        }

        specs.sort_by(|a, b| b.depth.cmp(&a.depth));
        specs
    })
    .await
    .unwrap_or_default()
}

/// Resolves multiple Claude transcript IDs in O(1) per ID in the chat's cwd project folder first,
/// falling back to a single shared scan of `projects/` for any remaining IDs.
fn find_claude_batch(home: &Path, cwd: &Path, ids: &[String]) -> HashMap<String, PathBuf> {
    let mut found = HashMap::with_capacity(ids.len());
    let mut missing: HashMap<String, String> = HashMap::new();
    let scoped_dir = home.join("projects").join(crate::adopt::project_dir_name(cwd));
    for id in ids {
        if !crate::hub::subagent_transcript::plain_id(id) {
            continue;
        }
        let file_name = format!("{id}.jsonl");
        let direct = scoped_dir.join(&file_name);
        if direct.is_file() {
            found.insert(id.clone(), direct);
        } else {
            missing.insert(file_name, id.clone());
        }
    }
    if missing.is_empty() {
        return found;
    }
    if let Ok(projects) = std::fs::read_dir(home.join("projects")) {
        for project in projects.flatten() {
            if missing.is_empty() {
                break;
            }
            let dir = project.path();
            let hit_keys: Vec<String> =
                missing.keys().filter(|name| dir.join(name.as_str()).is_file()).cloned().collect();
            for name in hit_keys {
                if let Some(id) = missing.remove(&name) {
                    found.insert(id, dir.join(name));
                }
            }
        }
    }
    found
}

/// Resolves the ordered list of native transcript segments to index, oldest first (`depth = N..0`).
pub(super) async fn resolve_native_sources(
    hub: &Arc<Hub>,
    session: &Session,
    meta: &crate::store::SessionMeta,
    seed_before: Option<u64>,
) -> Vec<NativeSourceSpec> {
    if let Some(seed_before) = seed_before {
        let mut specs = Vec::new();
        let home = crate::hub::subagent_transcript::claude_home(hub, meta).await;
        let watched = meta.watching.as_ref().is_some_and(|w| w.family == "claude");
        let seed_id = if watched {
            None
        } else {
            meta.agent_session_id
                .clone()
                .filter(|_| meta.agent_session_family.as_deref().is_none_or(|f| f == "claude"))
        };

        if let Some(path) = transcript(hub, session).await
            && let Ok(fs_meta) = std::fs::metadata(&path)
        {
            let (dev, ino) = file_identity(&fs_meta);
            let target_len = seed_before.min(fs_meta.len());
            if target_len > 0 {
                let cache_key = seed_id.clone().unwrap_or_else(|| format!("watched:{dev}:{ino}"));
                specs.push(NativeSourceSpec {
                    family: TranscriptFamily::Claude,
                    cache_key,
                    depth: 0,
                    path,
                    dev,
                    ino,
                    target_len,
                });
            }
        }

        let older_ids = chain::older_ids(meta, seed_id.as_deref());
        let cwd = meta.cwd.clone();
        if let Some(home) = home
            && !older_ids.is_empty()
        {
            let chained = tokio::task::spawn_blocking(move || {
                let capped: Vec<String> =
                    older_ids.into_iter().take(chain::MAX_DEPTH as usize).collect();
                let resolved = find_claude_batch(&home, &cwd, &capped);
                let mut out = Vec::with_capacity(resolved.len());
                for (idx, id) in capped.into_iter().enumerate() {
                    let depth = (idx + 1) as u32;
                    let Some(path) = resolved.get(&id).cloned() else {
                        continue;
                    };
                    let Ok(fs_meta) = std::fs::metadata(&path) else {
                        continue;
                    };
                    let len = fs_meta.len();
                    if len == 0 {
                        continue;
                    }
                    let (dev, ino) = file_identity(&fs_meta);
                    out.push(NativeSourceSpec {
                        family: TranscriptFamily::Claude,
                        cache_key: id,
                        depth,
                        path,
                        dev,
                        ino,
                        target_len: len,
                    });
                }
                out
            })
            .await
            .unwrap_or_default();
            specs.extend(chained);
        }

        specs.sort_by(|a, b| b.depth.cmp(&a.depth));
        return specs;
    }

    resolve_codex_chain(hub, meta).await
}

/// One parsed native turn paired with its prompt line's exact `(offset, end)` byte span.
pub(super) struct SeekTurn {
    pub(super) turn: PastTurn,
    pub(super) offset: u64,
    pub(super) end: u64,
}

fn read_seek_window_reader<R: Read>(
    family: TranscriptFamily,
    input: R,
    start_offset: u64,
    max_end: u64,
) -> (Vec<SeekTurn>, u64) {
    let mut reader = BufReader::with_capacity(64 << 10, input);
    let mut line = Vec::with_capacity(4096);
    let mut pos = start_offset;
    let mut read_bytes = 0u64;

    if family == TranscriptFamily::Pi {
        let mut turns: Vec<SeekTurn> = Vec::new();
        while pos < max_end {
            line.clear();
            let Ok(n) = reader.read_until(b'\n', &mut line) else { break };
            if n == 0 {
                break;
            }
            let line_start = pos;
            pos += n as u64;
            read_bytes += n as u64;
            let Ok(val) = serde_json::from_slice::<Value>(&line) else { continue };
            if val.get("type").and_then(Value::as_str) != Some("message") {
                continue;
            }
            let Some(msg) = val.get("message") else { continue };
            let role = msg.get("role").and_then(Value::as_str);
            let at = val
                .get("timestamp")
                .and_then(Value::as_str)
                .and_then(cmux_chat_index::time::parse_rfc3339_ms)
                .and_then(|ms| u64::try_from(ms).ok());
            let text =
                msg.get("content").and_then(crate::adopt_replay::text_of).unwrap_or_default();
            match role {
                Some("user") => {
                    if turns.len() >= SEEK_WINDOW_TURNS
                        || (!turns.is_empty() && read_bytes >= SEEK_SOFT_BYTES)
                    {
                        break;
                    }
                    let prompt =
                        if text.trim().is_empty() { "[attachment]".to_owned() } else { text };
                    turns.push(SeekTurn {
                        turn: PastTurn { prompt, prompt_at: at, ..Default::default() },
                        offset: line_start,
                        end: pos,
                    });
                }
                Some("assistant") => {
                    if let Some(last) = turns.last_mut()
                        && !text.is_empty()
                    {
                        let stop = msg.get("stopReason").and_then(Value::as_str);
                        let commentary = stop == Some("toolUse");
                        last.turn.texts.push(crate::adopt_replay::PastText {
                            text: text.clone(),
                            at,
                            after_tools: last.turn.tools.len(),
                            commentary,
                        });
                        if !last.turn.answer.is_empty() {
                            last.turn.answer.push('\n');
                        }
                        last.turn.answer.push_str(&text);
                        last.turn.answer_at = at.or(last.turn.answer_at);
                    }
                }
                _ => {}
            }
            if read_bytes >= PAGE_MAX_BYTES {
                break;
            }
        }
        return (turns, read_bytes);
    }

    let fold_family = if family == TranscriptFamily::Codex { "codex" } else { "claude" };
    let mut fold = Fold::new(fold_family, true);
    let mut turn_spans: Vec<(u64, u64, bool)> = Vec::new();
    let mut item_spans: Vec<(u64, u64, bool)> = Vec::new();
    let mut logical_turns = 0usize;
    let mut prev_logical_from_event: Option<bool> = None;

    let mut broke_on_lookahead = false;
    while pos < max_end {
        line.clear();
        let Ok(n) = reader.read_until(b'\n', &mut line) else { break };
        if n == 0 {
            break;
        }
        let line_start = pos;
        pos += n as u64;
        read_bytes += n as u64;

        let prev_turns = fold.turns_seen();
        let prev_items = fold.items_seen();
        fold.line(&line);
        let is_codex_event = family == TranscriptFamily::Codex && fold.last_from_event_msg();
        let mut next_turns = fold.turns_seen();
        let next_items = fold.items_seen();

        if next_turns > prev_turns {
            for _ in prev_turns..next_turns {
                turn_spans.push((line_start, pos, is_codex_event));
            }
        }
        if next_items > prev_items {
            for _ in prev_items..next_items {
                item_spans.push((line_start, pos, false));
            }
        }
        // When a mid-file Codex direct seek lands on an unannotated `response_item`, promote it
        // into `turns` immediately so a later annotated item or `event_msg` in the window cannot
        // discard the clicked target turn in `Fold::finish()`.
        if family == TranscriptFamily::Codex
            && turn_spans.is_empty()
            && next_turns == 0
            && next_items > 0
        {
            fold.promote_codex_items_to_turns();
            turn_spans.append(&mut item_spans);
            next_turns = fold.turns_seen();
        }

        let started_new = next_turns > prev_turns || next_items > prev_items;
        let mut started_non_dup = false;
        if started_new {
            let mut is_cross_stream_dup = false;
            if family == TranscriptFamily::Codex && next_turns > prev_turns {
                let (_, held) = fold.held(false);
                if held.len() >= 2 && prev_logical_from_event == Some(!is_codex_event) {
                    let prev_t = &held[held.len() - 2];
                    let curr_t = &held[held.len() - 1];
                    if prev_t.prompt.trim() == curr_t.prompt.trim()
                        && (prev_t.prompt_at.is_none()
                            || curr_t.prompt_at.is_none()
                            || (prev_t.prompt_at.unwrap_or(0) / 1000)
                                .abs_diff(curr_t.prompt_at.unwrap_or(0) / 1000)
                                <= 5)
                    {
                        is_cross_stream_dup = true;
                    }
                }
            }
            if !is_cross_stream_dup {
                logical_turns += 1;
                started_non_dup = true;
                prev_logical_from_event = Some(is_codex_event);
            }
        }
        // Only break on a genuinely new logical turn past `SEEK_WINDOW_TURNS` (never on the paired
        // cross-stream duplicate of the last turn, which carries that turn's tools/reply).
        if (started_non_dup && logical_turns > SEEK_WINDOW_TURNS)
            || (started_non_dup && logical_turns > 1 && read_bytes >= SEEK_SOFT_BYTES)
        {
            broke_on_lookahead = true;
            break;
        }
        if read_bytes >= PAGE_MAX_BYTES {
            break;
        }
    }

    let used_turns = fold.turns_seen() > 0;
    let spans = if used_turns { turn_spans } else { item_spans };
    let mut raw_turns = fold.finish();
    // Trim the incomplete lookahead turn that triggered stopping past SEEK_WINDOW_TURNS or SEEK_SOFT_BYTES.
    if broke_on_lookahead && raw_turns.len() > 1 {
        raw_turns.pop();
    }

    let mut out: Vec<SeekTurn> = Vec::with_capacity(raw_turns.len().min(SEEK_WINDOW_TURNS));
    let mut last_from_event: Option<bool> = None;
    for (turn, (offset, end, from_event)) in raw_turns.into_iter().zip(spans.into_iter()) {
        // Match `prompt_index_scan`: skip hidden harness-queued / auto-resume turns (except if
        // somehow sought directly as the first line with no other turn).
        if offset > start_offset
            && (crate::hub::paging::is_auto_resume_prompt_text(&turn.prompt)
                || (family == TranscriptFamily::Claude
                    && crate::adopt_replay::harness_queued(&turn.prompt)))
        {
            continue;
        }
        // Match `prompt_index_scan_codex`: deduplicate consecutive cross-stream dual emissions
        // (`event_msg/user_message` + annotated `response_item`) for the same turn within 5 s,
        // folding any tools/answer from the duplicate onto the primary turn.
        if family == TranscriptFamily::Codex
            && last_from_event == Some(!from_event)
            && let Some(prev) = out.last_mut()
            && prev.turn.prompt.trim() == turn.prompt.trim()
            && (prev.turn.prompt_at.is_none()
                || turn.prompt_at.is_none()
                || (prev.turn.prompt_at.unwrap_or(0) / 1000)
                    .abs_diff(turn.prompt_at.unwrap_or(0) / 1000)
                    <= 5)
        {
            if !turn.tools.is_empty() {
                prev.turn.tools.extend(turn.tools);
            }
            if !turn.harness.is_empty() {
                prev.turn.harness.extend(turn.harness);
            }
            if !turn.answer.is_empty() && prev.turn.answer.trim() != turn.answer.trim() {
                if !prev.turn.answer.is_empty() {
                    prev.turn.answer.push_str("\n\n");
                }
                prev.turn.answer.push_str(&turn.answer);
                prev.turn.answer_at = turn.answer_at.or(prev.turn.answer_at);
            }
            continue;
        }
        if out.len() >= SEEK_WINDOW_TURNS {
            break;
        }
        last_from_event = Some(from_event);
        out.push(SeekTurn { turn, offset, end });
    }
    (out, read_bytes)
}

pub(super) fn read_seek_window(
    spec: &NativeSourceSpec,
    offset: u64,
) -> Result<(Vec<SeekTurn>, u64), RpcError> {
    let is_zst = spec.path.extension().is_some_and(|e| e == "zst");
    let mut file = File::open(&spec.path).map_err(|_| stale())?;
    if is_zst {
        let mut decoder =
            zstd::stream::read::Decoder::new(BufReader::with_capacity(64 << 10, file))
                .map_err(|_| stale())?;
        // Advance streaming zstd decoder to `offset` in constant memory.
        let mut skipped = 0u64;
        let mut discard = [0u8; 32 << 10];
        while skipped < offset {
            let want = ((offset - skipped) as usize).min(discard.len());
            let n = decoder.read(&mut discard[..want]).map_err(|_| stale())?;
            if n == 0 {
                return Err(stale());
            }
            skipped += n as u64;
        }
        return Ok(read_seek_window_reader(spec.family, decoder, offset, u64::MAX));
    }

    let file_len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let max_end = spec.target_len.min(file_len);
    if offset >= max_end {
        return Err(stale());
    }
    file.seek(SeekFrom::Start(offset)).map_err(|_| stale())?;
    Ok(read_seek_window_reader(spec.family, file.take(max_end - offset), offset, max_end))
}

/// O(1) direct-seek handler for `_acpmux/native_history` when `mark` is `j1:<family>:<depth>:<offset>`.
/// Authorizes the target strictly against the session's own [`resolve_native_sources`] list.
pub(crate) async fn handle_seek(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    meta: &crate::store::SessionMeta,
    seek: SeekMark,
) -> Result<Value, RpcError> {
    let seed_before = find_native_seed_before(hub, &session.id);
    let sources = resolve_native_sources(hub, session, meta, seed_before).await;
    let Some(spec) = sources.into_iter().find(|s| s.family == seek.family && s.depth == seek.depth)
    else {
        return Err(stale());
    };
    let home = if seek.family == TranscriptFamily::Claude {
        crate::hub::subagent_transcript::claude_home(hub, meta).await
    } else {
        None
    };
    let seed_id = if meta.watching.as_ref().is_some_and(|w| w.family == "claude") {
        None
    } else {
        meta.agent_session_id
            .clone()
            .filter(|_| meta.agent_session_family.as_deref().is_none_or(|f| f == "claude"))
    };
    let older = if seek.family == TranscriptFamily::Claude {
        chain::older_ids(meta, seed_id.as_deref())
    } else {
        Vec::new()
    };
    let session = Arc::clone(session);
    tokio::task::spawn_blocking(move || {
        let (mut seek_turns, read_bytes) = read_seek_window(&spec, seek.offset)?;
        if seek_turns.is_empty() {
            return Err(stale());
        }

        // Compute the older-paging cursor before `seek.offset` so scrolling up past the seeked
        // window continues seamlessly via normal `_acpmux/native_history`.
        let (prev_before, prev_mark, hop) = if seek.family == TranscriptFamily::Claude {
            if seek.offset > 0 {
                let mut f = File::open(&spec.path).map_err(|_| stale())?;
                let inner = native_mark(&mut f, seek.offset);
                let chained = match (spec.depth, inner) {
                    (1.., Some(m)) => Some(chain::chain_mark(spec.depth, &spec.cache_key, &m)),
                    (_, m) => m,
                };
                (seek.offset, chained, None)
            } else {
                let h = chain::hop(home.as_deref(), &older, spec.depth);
                (0, None, Some(h))
            }
        } else {
            (0, None, None)
        };

        let agent_sid = session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_default();
        loop {
            let reply = build_seek_reply(
                &session,
                &agent_sid,
                &spec,
                &seek_turns,
                prev_before,
                prev_mark.clone(),
                hop.as_ref(),
                read_bytes,
            );
            let bytes = serde_json::to_string(&reply).map_or(usize::MAX, |s| s.len());
            if bytes <= REPLY_BYTES || seek_turns.len() <= 1 {
                let mut out = reply;
                crate::hub::fit_reply(&mut out);
                return Ok(out);
            }
            let next_len = seek_turns.len().div_ceil(2).max(1);
            seek_turns.truncate(next_len);
        }
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?
}

#[allow(clippy::too_many_arguments)]
fn build_seek_reply(
    session: &Session,
    agent_sid: &str,
    spec: &NativeSourceSpec,
    seek_turns: &[SeekTurn],
    prev_before: u64,
    prev_mark: Option<String>,
    hop: Option<&chain::Hop>,
    read_bytes: u64,
) -> Value {
    let first_at = seek_turns.iter().find_map(|t| t.turn.prompt_at.or(t.turn.answer_at));
    let mut at = first_at.unwrap_or_else(now_ms);
    let mut events = Vec::new();
    let mut prev_seq = i64::MIN;

    for st in seek_turns {
        let prompt_id = native_prompt_id(spec.family, spec.depth, st.offset);
        let turn_id = format!("native-seek-{}-{}-{}", spec.family.as_str(), spec.depth, st.offset);
        let mut turn_seq = 0i64;
        for (k, record) in
            turn_records(&st.turn, agent_sid, &turn_id, &prompt_id).into_iter().enumerate()
        {
            let raw_seq = chain::seq(spec.depth, st.end, k);
            let seq = if raw_seq <= prev_seq { prev_seq + 1 } else { raw_seq };
            prev_seq = seq;
            let mut msg = record.msg;
            if record.names_turn {
                msg.set("turnSeq", json!(turn_seq));
            }
            if record.kind == "turn_started" {
                turn_seq = seq;
            }
            crate::hub::tool_paths::add_canonical_paths(session, record.kind, &mut msg);
            at = record.at.unwrap_or(at);
            events.push(json!({
                "sessionId": session.id,
                "seq": seq,
                "at": at,
                "dir": record.dir,
                "kind": record.kind,
                "msg": msg,
            }));
        }
    }

    let turns = seek_turns.len();
    match hop.and_then(|h| h.next.as_ref()) {
        Some(next) => json!({
            "events": events,
            "before": next.before,
            "mark": next.mark,
            "turns": turns,
            "read": read_bytes,
            "seek": true,
            "olderTranscript": {"agentSessionId": next.id, "depth": next.depth},
        }),
        None => json!({
            "events": events,
            "before": prev_before,
            "mark": prev_mark,
            "turns": turns,
            "read": read_bytes,
            "seek": true,
        }),
    }
}
