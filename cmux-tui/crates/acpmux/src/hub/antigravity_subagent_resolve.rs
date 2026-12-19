//! Conversation-id resolution and brief emission for Antigravity (`agy acp`) subagents.
//!
//! Newer `agy acp` builds omit `rawOutput`/`content` on `invoke_subagent` completions and stream
//! child tool calls on the parent ACP connection with `toolCallId = "<child_uuid>:<call_id>"`.
//! This submodule correlates those child conversations back to their spawning `invoke_subagent`
//! calls from the parent and child `transcript.jsonl` files, emits `subagent_progress` bindings,
//! and logs a subagent-scoped `user_message_chunk` brief when a subagent spawns.

use super::super::super::*;
use super::TAIL_BYTES;
use std::ffi::OsString;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::PathBuf;

/// Maximum head bytes read from line 0 of a child's `transcript.jsonl` when correlating an
/// Antigravity child `conversationId` back to its spawning `invoke_subagent` call.
const CHILD_HEAD_BYTES: u64 = 128 * 1024;

impl Hub {
    /// Resolves and binds unlinked Antigravity child `conversationId`s ahead of
    /// `SubagentTree::annotate_live` when `agy acp` omits `rawOutput`/`content` on
    /// `invoke_subagent` completions or streams child tool calls as `<child_uuid>:<call_id>`.
    ///
    /// Returns any `(call_id, conversation_id)` pairs that were newly bound for updates that do
    /// not themselves emit a `subagents` lifecycle event (so callers can record `agentId` +
    /// `background: true` via [`Self::emit_antigravity_bound`]).
    /// Resolves and binds unlinked Antigravity child `conversationId`s ahead of
    /// `SubagentTree::annotate_live`, checking `session`'s isolated `HOME` store (when configured)
    /// before the default store.
    pub(in crate::hub) fn resolve_antigravity_before_annotate_for_session(
        &self,
        session: &Session,
        tree: &mut crate::subagents::SubagentTree,
        parent_cid: Option<&str>,
        update: &Value,
    ) -> Vec<(String, String)> {
        let dirs = self.antigravity_brain_dirs_for_session(session);
        self.resolve_antigravity_before_annotate_in(tree, parent_cid, update, &dirs)
    }

    #[cfg(test)]
    pub(in crate::hub) fn resolve_antigravity_before_annotate(
        &self,
        tree: &mut crate::subagents::SubagentTree,
        parent_cid: Option<&str>,
        update: &Value,
    ) -> Vec<(String, String)> {
        let dirs = self.antigravity_brain_dirs();
        self.resolve_antigravity_before_annotate_in(tree, parent_cid, update, &dirs)
    }

    fn antigravity_brain_dirs_for_session(&self, session: &Session) -> Vec<PathBuf> {
        let mut dirs = Vec::new();
        let meta = session.meta();
        let env_brain = |env: &std::collections::BTreeMap<String, String>| {
            env.get("HOME")
                .filter(|v| !v.contains('$'))
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .map(|p| p.join(".gemini/antigravity-cli/brain"))
        };
        if let Ok(cfg) = self.config.try_read()
            && let Ok(profile) = super::super::super::resolve::session_profile(
                &cfg,
                &meta.harness,
                &meta.cwd,
                meta.remote_origin,
            )
        {
            if let Some(brain) = env_brain(&profile.env) {
                dirs.push(brain);
            } else if let Some(brain) = env_brain(&cfg.defaults_for(&meta.harness).env) {
                dirs.push(brain);
            }
        }
        if let Some(brain) = env_brain(&meta.session_env)
            && !dirs.contains(&brain)
        {
            dirs.push(brain);
        }
        for d in self.antigravity_brain_dirs() {
            if !dirs.contains(&d) {
                dirs.push(d);
            }
        }
        dirs
    }

    fn resolve_antigravity_before_annotate_in(
        &self,
        tree: &mut crate::subagents::SubagentTree,
        parent_cid: Option<&str>,
        update: &Value,
        dirs: &[PathBuf],
    ) -> Vec<(String, String)> {
        let name = update.get("name").and_then(Value::as_str);
        let status = update.get("status").and_then(Value::as_str);

        // 1. `invoke_subagent` completed without `rawOutput`/`content`: inspect parent transcript
        //    tail + child line 0 so `annotate_live` immediately stamps `agentId` + `background`.
        if name == Some("invoke_subagent")
            && status == Some("completed")
            && crate::subagents::antigravity::extract_conversation_id(update).is_none()
        {
            tree.note_antigravity_pending(update);
            let Some(parent_cid) = parent_cid else { return Vec::new() };
            let unlinked = tree.antigravity_unlinked_running();
            if unlinked.is_empty() {
                return Vec::new();
            }
            let bound_before = tree.antigravity_bound_conversations();
            let current_call = update.get("toolCallId").and_then(Value::as_str);
            let discovered = discover_unlinked_from_parent_transcript(
                dirs,
                parent_cid,
                &unlinked,
                &bound_before,
            );
            let mut extra = Vec::new();
            for (call_id, conv_id) in discovered {
                if tree.bind_antigravity_conversation(&call_id, &conv_id)
                    && Some(call_id.as_str()) != current_call
                {
                    extra.push((call_id, conv_id));
                }
            }
            return extra;
        }

        // 2. Child-prefixed tool update (`<child_uuid>:<call_id>`) arriving before its spawning
        //    `invoke_subagent` was linked: match child line 0 directly in one bounded read.
        if let Some(child_cid) =
            crate::subagents::antigravity::antigravity_tool_call_conversation(update)
            && !tree.has_antigravity_target(child_cid)
        {
            let unlinked = tree.antigravity_unlinked_running();
            if !unlinked.is_empty() {
                if let Some(call_id) =
                    match_child_conversation(dirs, parent_cid, child_cid, &unlinked)
                    && tree.bind_antigravity_conversation(&call_id, child_cid)
                {
                    return vec![(call_id, child_cid.to_owned())];
                }
                if let Some(parent_cid) = parent_cid {
                    let bound_before = tree.antigravity_bound_conversations();
                    let discovered = discover_unlinked_from_parent_transcript(
                        dirs,
                        parent_cid,
                        &unlinked,
                        &bound_before,
                    );
                    let mut bound = Vec::new();
                    for (call_id, conv_id) in discovered {
                        if tree.bind_antigravity_conversation(&call_id, &conv_id) {
                            bound.push((call_id, conv_id));
                        }
                    }
                    return bound;
                }
            }
        }

        // 3. `manage_subagents` (`kill`) targeting unbound `ConversationIds`: bind them just in
        //    time so `antigravity_manage` transitions those subagents to `cancelled`.
        if status == Some("completed")
            && (name == Some("manage_subagents")
                || (name.is_none()
                    && update
                        .get("toolCallId")
                        .and_then(Value::as_str)
                        .and_then(|c| tree.antigravity_pending_manage_input(c))
                        .is_some()))
        {
            let input = update
                .get("rawInput")
                .filter(|v| v.is_object())
                .or_else(|| update.get("args"))
                .or_else(|| {
                    update
                        .get("toolCallId")
                        .and_then(Value::as_str)
                        .and_then(|c| tree.antigravity_pending_manage_input(c))
                });
            let action = input
                .and_then(|v| v.get("Action").or_else(|| v.get("action")))
                .and_then(Value::as_str);
            if action == Some("kill")
                && let Some(ids) = input
                    .and_then(|v| v.get("ConversationIds").or_else(|| v.get("conversationIds")))
                    .and_then(Value::as_array)
            {
                let cids: Vec<String> = ids
                    .iter()
                    .filter_map(Value::as_str)
                    .filter(|cid| !tree.has_antigravity_target(cid))
                    .map(str::to_owned)
                    .collect();
                if !cids.is_empty() {
                    for cid in cids {
                        let unlinked = tree.antigravity_unlinked_running();
                        if unlinked.is_empty() {
                            break;
                        }
                        if let Some(call_id) =
                            match_child_conversation(dirs, parent_cid, &cid, &unlinked)
                        {
                            tree.bind_antigravity_conversation(&call_id, &cid);
                        }
                    }
                }
            }
        }

        Vec::new()
    }

    /// Emits `subagent_progress` records with `agentId` and `background: true` for Antigravity
    /// subagents bound after their spawning `invoke_subagent` event was logged.
    pub(in crate::hub) fn emit_antigravity_bound(
        &self,
        session: &Session,
        bound: Vec<(String, String)>,
    ) {
        if bound.is_empty() {
            return;
        }
        let now = crate::store::now_ms();
        let records = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            tree.set_clock(now);
            let mut records = Vec::with_capacity(bound.len());
            for (subagent_id, conv_id) in bound {
                let mut params = json!({
                    "sessionId": session.id,
                    "update": {
                        "sessionUpdate": "subagent_progress",
                        "subagentSessionId": subagent_id,
                        "agentId": conv_id,
                        "background": true,
                    }
                });
                tree.annotate_live(&mut params, true);
                records.push(json!({
                    "jsonrpc": "2.0",
                    "method": method::SESSION_UPDATE,
                    "params": params,
                }));
            }
            records
        };
        for record in records {
            self.append(session, "in", "subagent_progress", record);
        }
        self.refresh_work_below(session);
    }

    /// Logs a subagent-scoped `user_message_chunk` containing the brief (`Prompt`) passed to an
    /// Antigravity `invoke_subagent` call so opening its subagent tab shows the brief immediately.
    pub(in crate::hub) fn emit_antigravity_brief(
        &self,
        session: &Session,
        call_id: &str,
        prompt: &str,
    ) {
        let record = json!({
            "jsonrpc": "2.0",
            "method": method::SESSION_UPDATE,
            "params": {
                "sessionId": session.id,
                "update": {
                    "sessionUpdate": "user_message_chunk",
                    "content": {"type": "text", "text": prompt},
                },
                "_meta": {
                    "acpmux": {
                        "subagent": call_id,
                    }
                }
            }
        });
        self.append(session, "in", "user_message_chunk", record);
    }
}

fn open_brain_transcript(brain_dirs: &[PathBuf], conv_id: &str) -> Option<std::fs::File> {
    if !crate::hub::subagent_transcript::plain_id(conv_id) {
        return None;
    }
    let parts: [OsString; 4] =
        [conv_id.into(), ".system_generated".into(), "logs".into(), "transcript.jsonl".into()];
    for brain in brain_dirs {
        if let Ok(file) = crate::hub::media_read::open_regular_below(brain, &parts) {
            return Some(file);
        }
    }
    None
}

/// Reads line 0 of `<brain>/<conv_id>/.system_generated/logs/transcript.jsonl` and returns
/// `(sender, unwrapped_prompt)` from its opening `SYSTEM_MESSAGE` / `USER_INPUT`.
fn read_child_head(
    brain_dirs: &[PathBuf],
    conv_id: &str,
) -> Option<(Option<String>, Option<String>)> {
    let file = open_brain_transcript(brain_dirs, conv_id)?;
    let mut buf = Vec::new();
    file.take(CHILD_HEAD_BYTES).read_to_end(&mut buf).ok()?;
    let slice = buf.iter().position(|b| *b == b'\n').and_then(|nl| buf.get(..nl)).unwrap_or(&buf);
    let entry = serde_json::from_slice::<Value>(slice).ok()?;
    let raw = entry.get("content").and_then(Value::as_str)?;
    let sender = crate::antigravity_transcript::extract_message_sender(raw).map(str::to_owned);
    let prompt = crate::antigravity_transcript::unwrap_prompt_message(raw);
    Some((sender, prompt))
}

fn prompts_match(expected: &str, actual: &str) -> bool {
    let expected = expected.trim();
    let actual = actual.trim();
    !expected.is_empty()
        && !actual.is_empty()
        && (actual.starts_with(expected) || expected.starts_with(actual))
}

/// Matches a single Antigravity child `conversationId` against `unlinked` spawns using line 0 of
/// the child's `transcript.jsonl`.
fn match_child_conversation(
    brain_dirs: &[PathBuf],
    parent_cid: Option<&str>,
    child_cid: &str,
    unlinked: &[(String, Option<String>, Option<String>)],
) -> Option<String> {
    let (sender, child_prompt) = read_child_head(brain_dirs, child_cid)?;
    if let (Some(expected_parent), Some(actual_sender)) = (parent_cid, sender.as_deref())
        && actual_sender != expected_parent
    {
        return None;
    }
    if let Some(child_prompt) = child_prompt.as_deref()
        && let Some((call_id, _, _)) = unlinked.iter().find(|(_, expected, _)| {
            expected.as_deref().is_some_and(|exp| prompts_match(exp, child_prompt))
        })
    {
        return Some(call_id.clone());
    }
    if let [(call_id, _, _)] = unlinked
        && parent_cid.is_some()
        && sender.as_deref() == parent_cid
    {
        return Some(call_id.clone());
    }
    None
}

/// Parses the tail of an Antigravity parent `transcript.jsonl` to find `Created the following
/// subagent:` results (`conversationId`, optional paired `Role` from the preceding
/// `PLANNER_RESPONSE.tool_calls`).
fn extract_parent_subagent_spawns(text: &str) -> Vec<(String, Option<String>)> {
    let mut queued: std::collections::VecDeque<(String, Option<String>)> =
        std::collections::VecDeque::new();
    let mut found: Vec<(String, Option<String>)> = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(entry) = serde_json::from_str::<Value>(trimmed) else { continue };
        match entry.get("type").and_then(Value::as_str) {
            Some("PLANNER_RESPONSE") => {
                if let Some(calls) = entry.get("tool_calls").and_then(Value::as_array) {
                    for tc in calls {
                        let name = tc.get("name").and_then(Value::as_str).unwrap_or("").to_owned();
                        let role = tc
                            .pointer("/args/Role")
                            .and_then(Value::as_str)
                            .map(|raw| {
                                serde_json::from_str::<String>(raw)
                                    .unwrap_or_else(|_| raw.to_owned())
                            })
                            .filter(|r| !r.is_empty());
                        queued.push_back((name, role));
                    }
                }
            }
            Some("GENERIC") => {
                let popped = queued.pop_front();
                let Some(content) = entry.get("content").and_then(Value::as_str) else {
                    continue;
                };
                if content.contains("Created the following subagent:")
                    && let Some(cid) =
                        crate::subagents::antigravity::conversation_id_from_text(content)
                {
                    let role = popped
                        .filter(|(name, _)| name == "invoke_subagent")
                        .and_then(|(_, role)| role);
                    if let Some(existing) = found.iter_mut().find(|(id, _)| id == &cid) {
                        if existing.1.is_none() {
                            existing.1 = role;
                        }
                    } else {
                        found.push((cid, role));
                    }
                }
            }
            _ => {}
        }
    }
    found
}

/// Discovers unbound child `conversationId`s from the parent chat's `transcript.jsonl` tail and
/// matches each to an entry in `unlinked` (`(call_id, prompt_prefix, role)`).
pub(super) fn discover_unlinked_from_parent_transcript(
    brain_dirs: &[PathBuf],
    parent_cid: &str,
    unlinked: &[(String, Option<String>, Option<String>)],
    already_bound: &HashSet<String>,
) -> Vec<(String, String)> {
    if unlinked.is_empty() {
        return Vec::new();
    }
    let Some(mut file) = open_brain_transcript(brain_dirs, parent_cid) else {
        return Vec::new();
    };
    let len = match file.metadata() {
        Ok(m) => m.len(),
        Err(_) => return Vec::new(),
    };
    let skip_first = len > TAIL_BYTES;
    if skip_first && file.seek(SeekFrom::Start(len.saturating_sub(TAIL_BYTES))).is_err() {
        return Vec::new();
    }
    let mut buf = Vec::new();
    if file.read_to_end(&mut buf).is_err() {
        return Vec::new();
    }
    let raw = String::from_utf8_lossy(&buf);
    let tail = if skip_first {
        raw.split_once('\n').map_or(raw.as_ref(), |(_, r)| r)
    } else {
        raw.as_ref()
    };

    let candidates: Vec<(String, Option<String>)> = extract_parent_subagent_spawns(tail)
        .into_iter()
        .filter(|(cid, _)| !already_bound.contains(cid))
        .collect();
    if candidates.is_empty() {
        return Vec::new();
    }

    let mut remaining_calls: Vec<(String, Option<String>, Option<String>)> = unlinked.to_vec();
    let mut remaining_cids: Vec<(String, Option<String>, Option<String>)> = Vec::new();
    let mut matched = Vec::new();

    // Pass 1: exact child line-0 prompt match (immune to parallel launch ordering).
    for (cid, role_hint) in candidates {
        let head = read_child_head(brain_dirs, &cid);
        let (sender, child_prompt) = match head {
            Some((s, p)) => (s, p),
            None => (None, None),
        };
        if let Some(actual_sender) = sender.as_deref()
            && actual_sender != parent_cid
        {
            continue;
        }
        if let Some(child_prompt) = child_prompt.as_deref()
            && let Some(pos) = remaining_calls.iter().position(|(_, expected, _)| {
                expected.as_deref().is_some_and(|exp| prompts_match(exp, child_prompt))
            })
        {
            let (call_id, _, _) = remaining_calls.remove(pos);
            matched.push((call_id, cid));
            continue;
        }
        remaining_cids.push((cid, role_hint, sender));
    }

    // Pass 2: match remaining candidates by Role from the parent's PLANNER_RESPONSE.tool_calls.
    let mut still_unmatched = Vec::new();
    for (cid, role_hint, sender) in remaining_cids {
        if let Some(role_hint) = role_hint.as_deref()
            && let Some(pos) =
                remaining_calls.iter().position(|(_, _, role)| role.as_deref() == Some(role_hint))
        {
            let (call_id, _, _) = remaining_calls.remove(pos);
            matched.push((call_id, cid));
            continue;
        }
        still_unmatched.push((cid, sender));
    }

    // Pass 3: if exactly one unbound candidate and one unlinked spawn remain, pair them.
    if still_unmatched.len() == 1
        && remaining_calls.len() == 1
        && let (Some((cid, _)), Some((call_id, _, _))) =
            (still_unmatched.pop(), remaining_calls.pop())
    {
        matched.push((call_id, cid));
    }

    matched
}

#[cfg(all(test, acpmux_tests_hub))]
mod resolve_isolated_home_tests {
    use super::*;

    #[test]
    fn resolve_for_session_finds_omitted_conversation_id_in_isolated_home() {
        let dir = tempfile::tempdir().unwrap();
        let isolated_home = dir.path().join("acct-home");
        let default_store = dir.path().join("default-agy");
        let parent_cid = "f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d";
        let child_cid = "0212018e-7492-4995-b3ac-af130de144c4";
        let prompt = "Check isolated HOME resolution.";

        let brain = isolated_home.join(".gemini/antigravity-cli/brain");
        let parent_logs = brain.join(parent_cid).join(".system_generated/logs");
        let child_logs = brain.join(child_cid).join(".system_generated/logs");
        std::fs::create_dir_all(&parent_logs).unwrap();
        std::fs::create_dir_all(&child_logs).unwrap();
        std::fs::create_dir_all(default_store.join("brain")).unwrap();

        let parent_jsonl = format!(
            "{}\n{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [{"name": "invoke_subagent", "args": {"Role": "\"Isolated Scout\""}}]
            }),
            json!({
                "step_index": 2,
                "type": "GENERIC",
                "status": "DONE",
                "content": format!("Created the following subagent:\n{{\"conversationId\":\"{child_cid}\"}}")
            })
        );
        let child_jsonl = format!(
            "{}\n",
            json!({
                "step_index": 0,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": format!("<SYSTEM_MESSAGE>\n[Message] sender={parent_cid} content={prompt}\n</SYSTEM_MESSAGE>")
            })
        );
        std::fs::write(parent_logs.join("transcript.jsonl"), parent_jsonl).unwrap();
        std::fs::write(child_logs.join("transcript.jsonl"), child_jsonl).unwrap();

        let cfg: crate::config::Config = serde_json::from_value(json!({
            "harnesses": {
                "antigravity": {
                    "kind": "acp",
                    "argv": ["agy", "acp"],
                    "env": {"HOME": isolated_home}
                }
            },
            "defaultHarness": "antigravity",
            "store": {"mode": "memory"}
        }))
        .unwrap();
        let store = Box::new(crate::store::MemoryStore::default());
        let hub = Hub::new(cfg, store);
        let mut homes = hub.harness_homes();
        homes.antigravity = default_store;
        hub.set_harness_homes(homes);

        let meta: crate::store::SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "chat-iso-resolve",
            "name": "chat-iso-resolve",
            "harness": "antigravity",
            "family": "antigravity",
            "cwd": dir.path(),
            "status": "running",
            "createdAt": 1,
            "updatedAt": 1,
            "agentSessionId": parent_cid
        }))
        .unwrap();
        let session = hub.make_session(meta);
        let mut tree = crate::subagents::SubagentTree::default();
        tree.set_own(Some(parent_cid));
        let mut start = json!({
            "sessionId": parent_cid,
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "call_iso_1",
                "name": "invoke_subagent",
                "status": "in_progress",
                "rawInput": {"Role": "Isolated Scout", "TypeName": "research", "Prompt": prompt}
            }
        });
        tree.annotate_live(&mut start, true);

        let mut done = json!({
            "sessionId": parent_cid,
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "call_iso_1",
                "name": "invoke_subagent",
                "status": "completed",
                "rawInput": {"Role": "Isolated Scout", "TypeName": "research", "Prompt": prompt}
            }
        });
        hub.resolve_antigravity_before_annotate_for_session(
            &session,
            &mut tree,
            Some(parent_cid),
            &done["update"],
        );
        tree.annotate_live(&mut done, true);

        assert_eq!(
            done.pointer("/_meta/acpmux/subagents/0/agentId"),
            Some(&json!(child_cid)),
            "isolated-HOME brain lookup must bind conversationId: {done}"
        );
        assert_eq!(done.pointer("/_meta/acpmux/subagents/0/background"), Some(&json!(true)));
    }
}
