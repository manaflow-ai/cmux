//! Tool call updates a newer update of the same call makes moot, left out of a page.
//!
//! codex-acp sends a running command's whole output so far as the `content` of each
//! `tool_call_update`, with the increment beside it in `_meta.terminal_output_delta`, so a long
//! command's records grow with the square of its output. One Codex chat (2026-10-29) logged 27,564
//! updates (150 MB) for 219 calls, and 123 MB of that was `content` a later update replaced. In ACP
//! an update's `content` replaces the call's content, and every reader folds it that way (the web
//! client's `mergeToolItem`, `transcript.rs`), and no reader folds the deltas. A chat opens from
//! the newest page of its log, bounded by bytes, so those snapshots filled it: a Codex chat's open
//! page held a few records of one running command.
//!
//! A page read newest first for a client that bounds it by bytes (`hub/paging.rs`) passes each
//! record through [`Superseded::read`]. Only an update that carries nothing but output is touched
//! (its `status`, and `content` of text alone, beside the increments no reader folds): never one
//! with a title, kind, input, raw output, locations, a diff, an image or any other `_meta` (a Codex
//! subagent's, say), so every other part of the fold (`mergeToolItem`, `showsNothing`, the
//! subagent folds) reads the same records.
//! - Such an update whose every field a newer update of its call in the same read carries again,
//!   and that does not end the call, is left out, unless it is the oldest the read holds of its
//!   call: the reader takes the call's start time from the first record of it that it sees.
//! - Such an update a newer one replaces the content of loses its `content`, noted as
//!   `_meta.acpmux.supersededContent` (bytes).
//!
//! A call id names a call within one prompt only (an adapter that numbers calls per process reuses
//! one in a later prompt; the web client clears its calls at each prompt, cx-jzhka). So a
//! `user_message` or `turn_started` the read passes ends what newer updates cover, even when the
//! page's kinds leave it out ([`starts_prompt`]). Every call still folds to its state at the end of
//! the read. The log, the live stream, forward reads and reads with no byte bound are unchanged.

use super::*;
use serde_json::Map;

/// The note an update whose content was left out carries in `_meta.acpmux`: the content's bytes.
pub const NOTE: &str = "supersededContent";
/// `_meta` keys no reader folds: Codex's output increments, which the call's content holds too.
const UNREAD_META: &[&str] = &["terminal_output_delta"];

/// Whether a record with this `dir` and `kind` starts a prompt: no call id carries across it. A
/// read that leaves out superseded updates passes these to [`Superseded::read`] whatever kinds its
/// page holds.
pub fn starts_prompt(dir: &[u8], kind: &[u8]) -> bool {
    dir == b"mux" && matches!(kind, b"user_message" | b"turn_started")
}

/// The update of a `tool_call_update` record, if it is one.
fn update_of(rec: &mut EventRecord) -> Option<&mut Map<String, Value>> {
    if rec.kind != "tool_call_update" {
        return None;
    }
    let update = rec.msg.pointer_mut("/params/update")?.as_object_mut()?;
    let is_update = update.get("sessionUpdate").and_then(Value::as_str) == Some("tool_call_update");
    is_update.then_some(update)
}

/// The call a `tool_call` or `tool_call_update` record is of: its id within its owner (a native
/// subagent's calls, `params._meta.acpmux.subagent`, are numbered apart from the chat's), and
/// whether the record carries nothing at its `params` but that owner.
fn call_of(rec: &EventRecord) -> Option<(String, bool)> {
    call_of_msg(&rec.msg)
}

/// [`call_of`] a record's message.
pub(super) fn call_of_msg(msg: &Value) -> Option<(String, bool)> {
    let params = msg.get("params")?;
    let id = params.pointer("/update/toolCallId")?.as_str()?;
    let owner = params.pointer("/_meta/acpmux/subagent");
    // Any `_meta` but that owner, of any type, may be read: the record is not plain.
    let plain = params.get("_meta").is_none_or(|meta| {
        meta.as_object().is_some_and(|meta| {
            meta.len() == 1
                && meta
                    .get("acpmux")
                    .and_then(Value::as_object)
                    .is_some_and(|m| m.len() == 1 && owner.is_some())
        })
    });
    Some((format!("{}\u{0}{id}", owner.map(Value::to_string).unwrap_or_default()), plain))
}

/// The fields of an update a reader folds (an explicit `content: null` clears the call's output),
/// `_meta` ones as `_meta.<key>` (and `_meta.acpmux.<key>`).
pub(super) fn fields(update: &Map<String, Value>) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for (key, value) in update {
        match (key.as_str(), value.as_object()) {
            ("toolCallId" | "sessionUpdate", _) => {}
            ("_meta", Some(meta)) => {
                for (k, v) in meta {
                    match (k.as_str(), v.as_object()) {
                        (k, _) if UNREAD_META.contains(&k) => {}
                        ("acpmux", Some(acpmux)) => out.extend(
                            acpmux
                                .keys()
                                .filter(|k| *k != NOTE)
                                .map(|k| format!("_meta.acpmux.{k}")),
                        ),
                        _ => {
                            out.insert(format!("_meta.{k}"));
                        }
                    }
                }
            }
            _ => {
                out.insert(key.clone());
            }
        }
    }
    out
}

/// Whether the update carries nothing but its call's output: no field but `status` and `content`
/// (beside the `_meta` no reader folds), and only text in the content.
pub(super) fn only_output(update: &Map<String, Value>, fields: &BTreeSet<String>) -> bool {
    let text = |part: &Value| match part.get("type").and_then(Value::as_str) {
        Some("text") => true,
        Some("content") => part.pointer("/content/type").and_then(Value::as_str) == Some("text"),
        _ => false,
    };
    fields.iter().all(|f| f == "status" || f == "content")
        && update
            .get("content")
            .is_none_or(|c| c.is_null() || c.as_array().is_some_and(|parts| parts.iter().all(text)))
}

/// Takes the update's content out and notes how many bytes it held.
fn leave_out_content(update: &mut Map<String, Value>) {
    let Some(content) = update.remove("content") else { return };
    let bytes = crate::hub::page_bytes::json_bytes(&content);
    let meta = update.entry("_meta").or_insert_with(|| Value::Object(Map::new()));
    if let Some(meta) = meta.as_object_mut() {
        let acpmux = meta.entry("acpmux").or_insert_with(|| Value::Object(Map::new()));
        if let Some(acpmux) = acpmux.as_object_mut() {
            acpmux.insert(NOTE.into(), Value::from(bytes));
        }
    }
}

/// Outcome of passing one record (scanned newest-first) through [`Superseded::read`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SupersededVerdict {
    /// Keep `rec` as-is (possibly with superseded payload stripped in place).
    Keep,
    /// Keep `rec`, and drop the previously kept newer record at `slot`.
    DropSlot(usize),
    /// Omit `rec` itself: newer delivered record(s) in this read already supersede it completely.
    DropCurrent,
}

/// A newest-first read of a log's records: what each tool call's and subagent's newer updates
/// already carry.
#[derive(Default)]
pub struct Superseded {
    calls: HashMap<String, Call>,
    subagents: HashMap<String, SubagentSeen>,
}

#[derive(Default)]
struct Call {
    /// The fields the call's updates newer than the read's place carry.
    fields: BTreeSet<String>,
    /// Where the read keeps the oldest update of the call it holds, when a newer one covers it.
    held: Option<usize>,
}

#[derive(Default)]
struct SubagentSeen {
    /// Non-cumulative fields of `_meta.acpmux.subagents[*]` already delivered by newer records.
    fields: BTreeSet<String>,
    /// `parentMessages[*].id` values already delivered by newer records.
    parent_messages: HashSet<String>,
    /// Whether a newer delivered record carried `workflowAgentsFull: true`.
    workflow_agents_full: bool,
    /// Whether at least one newer delivered record for this subagent was kept in this read.
    seen_newer: bool,
}

/// Collects the tracked non-cumulative fields of a subagent change object (or unannotated update),
/// plus whether it carries incremental `workflowAgents` and `workflowAgentsFull`.
fn subagent_change_fields(
    change: &Map<String, Value>,
    seen_started_at: bool,
) -> (BTreeSet<String>, bool, bool) {
    let mut out = BTreeSet::new();
    let mut has_workflow_agents = false;
    let workflow_agents_full = change.get("workflowAgentsFull") == Some(&Value::Bool(true));
    for (key, value) in change {
        match key.as_str() {
            "id" | "subagentSessionId" | "sessionUpdate" | "state" | "parentMessages"
            | "workflowAgentsFull" => {}
            // `elapsedMs` is derived from `startedAt`; once a newer record supplies `startedAt`,
            // older `elapsedMs` ticks add no information.
            "elapsedMs" if seen_started_at => {}
            // `subagentFold.ts` only treats `background === true` as sticky.
            "background" => {
                if value == &Value::Bool(true) {
                    out.insert(key.clone());
                }
            }
            "workflowAgents" => {
                if value.as_array().is_some_and(|a| !a.is_empty()) {
                    has_workflow_agents = true;
                }
            }
            _ => {
                out.insert(key.clone());
            }
        }
    }
    (out, has_workflow_agents, workflow_agents_full)
}

/// Heavy tool-call payload keys on a `permission_auto` record that duplicate the accompanying
/// `tool_call` record and are unread by transcript permission receipts (`PermissionRecordRow`)
/// unless the ask carries a plan approval.
const PERMISSION_AUTO_HEAVY_KEYS: &[&str] = &["args", "rawInput", "content", "rawOutput"];

fn tool_call_carries_plan(tool: &Map<String, Value>) -> bool {
    if tool
        .get("_meta")
        .and_then(|m| m.pointer("/acpmux/plan/markdown"))
        .and_then(Value::as_str)
        .is_some_and(|s| !s.trim().is_empty())
    {
        return true;
    }
    if tool.get("_meta").and_then(|m| m.pointer("/claude/tool")).and_then(Value::as_str)
        == Some("ExitPlanMode")
    {
        return true;
    }
    tool.get("kind").and_then(Value::as_str) == Some("switch_mode")
}

/// Strips redundant heavy tool-call payloads (`args`, `rawInput`, `content`, `rawOutput`) from
/// non-plan `permission_auto` records during byte-bounded page reads (`omit_superseded`).
/// Full-access harnesses (notably Antigravity) can log 20-70 KB per auto-approved tool call
/// (duplicating the tool input across `args`, `rawInput`, and `content`), crowding out actual
/// conversation rows from the 256 KB `settled-view.json` and initial transcript page.
fn compact_permission_auto(rec: &mut EventRecord) {
    let Some(req) = rec.msg.get_mut("request").and_then(Value::as_object_mut) else {
        return;
    };
    let strip_if_non_plan = |tool: &mut Map<String, Value>| {
        if tool_call_carries_plan(tool) {
            return;
        }
        for key in PERMISSION_AUTO_HEAVY_KEYS {
            tool.remove(*key);
        }
    };
    if let Some(tool) = req.get_mut("toolCall").and_then(Value::as_object_mut) {
        strip_if_non_plan(tool);
    }
    if let Some(tool) = req
        .get_mut("subject")
        .and_then(Value::as_object_mut)
        .and_then(|s| s.get_mut("toolCall"))
        .and_then(Value::as_object_mut)
    {
        strip_if_non_plan(tool);
    }
}

/// Removes `params.update.parentMessages` when `_meta.acpmux.subagents` already holds
/// `parentMessages`, eliminating the legacy 2x duplication on disk reads.
fn strip_duplicate_update_parent_messages(rec: &mut EventRecord) {
    let has_meta_msgs = rec
        .msg
        .pointer("/params/_meta/acpmux/subagents")
        .and_then(Value::as_array)
        .is_some_and(|arr| arr.iter().any(|c| c.get("parentMessages").is_some()));
    if has_meta_msgs
        && let Some(update) = rec.msg.pointer_mut("/params/update").and_then(Value::as_object_mut)
    {
        update.remove("parentMessages");
    }
}

/// Filters `obj["parentMessages"]` in place to entries whose `id` is not in `seen`, returning
/// whether any unseen entries remain. Entries lacking a string `id` are always preserved.
fn retain_unseen_parent_messages(obj: &mut Map<String, Value>, seen: &HashSet<String>) -> bool {
    let Some(Value::Array(msgs)) = obj.get_mut("parentMessages") else {
        return false;
    };
    msgs.retain(|m| match m.get("id").and_then(Value::as_str) {
        Some(id) => !seen.contains(id),
        None => true,
    });
    let any_left = !msgs.is_empty();
    if !any_left {
        obj.remove("parentMessages");
    }
    any_left
}

fn record_parent_message_ids(obj: &Map<String, Value>, out: &mut HashSet<String>) {
    if let Some(msgs) = obj.get("parentMessages").and_then(Value::as_array) {
        for m in msgs {
            if let Some(id) = m.get("id").and_then(Value::as_str) {
                out.insert(id.to_owned());
            }
        }
    }
}

impl Superseded {
    /// Whether `rec`'s call has an update at or after `rec`, in what the read passed since its
    /// last prompt, that carries the call's output (`content`): so `rec`'s output so far is in it.
    pub fn holds_output(&self, rec: &EventRecord) -> bool {
        call_of(rec)
            .and_then(|(key, _)| self.calls.get(&key))
            .is_some_and(|call| call.fields.contains("content"))
    }

    /// Reads `rec`, the next older record of the read, which stays at `slot` of the read; its
    /// superseded content goes when a newer update replaces it. Returns whether to keep `rec`,
    /// drop an older-kept slot (`DropSlot`), or omit `rec` itself (`DropCurrent`).
    ///
    /// `delivered` says whether a record goes out whole (a page stubs one too big for a message,
    /// `hub/paging.rs` `fit`): a newer record that does not supersedes nothing older.
    pub fn read(
        &mut self,
        rec: &mut EventRecord,
        slot: usize,
        delivered: impl FnOnce(&EventRecord) -> bool,
    ) -> SupersededVerdict {
        // Older than a prompt: no newer tool-call update of this read is of the same call.
        // Subagent session ids are globally unique across turns (background subagents span many
        // turns), so `self.subagents` is intentionally retained across prompts.
        if starts_prompt(rec.dir.as_bytes(), rec.kind.as_bytes()) {
            self.calls.clear();
            return SupersededVerdict::Keep;
        }
        if rec.dir == "in"
            && matches!(
                rec.kind.as_str(),
                "subagent_progress" | "subagent_state_update" | "subagent_spawned"
            )
        {
            return self.read_subagent(rec, delivered);
        }
        if rec.dir == "mux" && rec.kind == "permission_auto" {
            compact_permission_auto(rec);
            return SupersededVerdict::Keep;
        }
        if rec.kind != "tool_call" && rec.kind != "tool_call_update" {
            return SupersededVerdict::Keep;
        }
        let Some((key, plain)) = call_of(rec) else {
            return SupersededVerdict::Keep;
        };
        if rec.kind == "tool_call" {
            // The call's start: older than every update of it.
            return if delivered(rec) {
                self.calls
                    .remove(&key)
                    .and_then(|call| call.held)
                    .map_or(SupersededVerdict::Keep, SupersededVerdict::DropSlot)
            } else {
                SupersededVerdict::Keep
            };
        }
        let newer = self.calls.get(&key).map(|call| call.fields.contains("content"));
        let Some(update) = update_of(rec) else {
            return SupersededVerdict::Keep;
        };
        let fields = fields(update);
        let output = plain && only_output(update, &fields);
        if output && newer == Some(true) {
            leave_out_content(update);
        }
        let ends =
            matches!(update.get("status").and_then(Value::as_str), Some("completed" | "failed"));
        if !delivered(rec) {
            return SupersededVerdict::Keep;
        }
        let Some(call) = self.calls.get_mut(&key) else {
            self.calls.insert(key, Call { fields, held: None });
            return SupersededVerdict::Keep;
        };
        if output && !ends && fields.is_subset(&call.fields) {
            return call
                .held
                .replace(slot)
                .map_or(SupersededVerdict::Keep, SupersededVerdict::DropSlot);
        }
        call.fields.extend(fields);
        call.held.take().map_or(SupersededVerdict::Keep, SupersededVerdict::DropSlot)
    }

    fn read_subagent(
        &mut self,
        rec: &mut EventRecord,
        delivered: impl FnOnce(&EventRecord) -> bool,
    ) -> SupersededVerdict {
        strip_duplicate_update_parent_messages(rec);
        if rec.kind != "subagent_progress" {
            // Never drop `subagent_state_update` / `subagent_spawned`, but record the fields and
            // `parentMessages` IDs they already deliver so older `subagent_progress` ticks below
            // them can be deduplicated cleanly.
            if !delivered(rec) {
                return SupersededVerdict::Keep;
            }
            if let Some(changes) =
                rec.msg.pointer("/params/_meta/acpmux/subagents").and_then(Value::as_array)
            {
                for change in changes.iter().filter_map(Value::as_object) {
                    let Some(id) = change.get("id").and_then(Value::as_str) else { continue };
                    let entry = self.subagents.entry(id.to_owned()).or_default();
                    let (rec_fields, _, wf_full) =
                        subagent_change_fields(change, entry.fields.contains("startedAt"));
                    entry.seen_newer = true;
                    entry.fields.extend(rec_fields);
                    if wf_full {
                        entry.workflow_agents_full = true;
                    }
                    record_parent_message_ids(change, &mut entry.parent_messages);
                }
            }
            return SupersededVerdict::Keep;
        }

        // Only deduplicate well-formed single-subagent `subagent_progress` updates.
        let is_progress = rec.msg.pointer("/params/update/sessionUpdate").and_then(Value::as_str)
            == Some("subagent_progress");
        if !is_progress {
            return SupersededVerdict::Keep;
        }
        let (subagent_id, has_meta_entry) =
            match rec.msg.pointer("/params/_meta/acpmux/subagents").and_then(Value::as_array) {
                Some(arr) if arr.len() == 1 => {
                    let Some(id) = arr.first().and_then(|v| v.get("id")).and_then(Value::as_str)
                    else {
                        return SupersededVerdict::Keep;
                    };
                    (id.to_owned(), true)
                }
                Some(_) => return SupersededVerdict::Keep,
                None => {
                    let Some(id) =
                        rec.msg.pointer("/params/update/subagentSessionId").and_then(Value::as_str)
                    else {
                        return SupersededVerdict::Keep;
                    };
                    (id.to_owned(), false)
                }
            };

        // Prune already-delivered `parentMessages` from this older `subagent_progress` BEFORE
        // measuring its size so a legacy bloated tick shrinks cleanly if kept for unseen fields.
        let mut has_unseen_parent_messages = false;
        let seen_started_at =
            self.subagents.get(&subagent_id).is_some_and(|s| s.fields.contains("startedAt"));
        let (rec_fields, has_workflow_agents, wf_full) = {
            let change_obj = if has_meta_entry {
                rec.msg
                    .pointer_mut("/params/_meta/acpmux/subagents/0")
                    .and_then(Value::as_object_mut)
            } else {
                rec.msg.pointer_mut("/params/update").and_then(Value::as_object_mut)
            };
            let Some(change_obj) = change_obj else {
                return SupersededVerdict::Keep;
            };
            if let Some(seen) = self.subagents.get(&subagent_id) {
                has_unseen_parent_messages =
                    retain_unseen_parent_messages(change_obj, &seen.parent_messages);
            } else if change_obj
                .get("parentMessages")
                .and_then(Value::as_array)
                .is_some_and(|a| !a.is_empty())
            {
                has_unseen_parent_messages = true;
            }
            subagent_change_fields(change_obj, seen_started_at)
        };

        if let Some(seen) = self.subagents.get(&subagent_id) {
            let unseen_workflow_agents = has_workflow_agents && !seen.workflow_agents_full;
            if seen.seen_newer
                && !has_unseen_parent_messages
                && !unseen_workflow_agents
                && rec_fields.is_subset(&seen.fields)
            {
                return SupersededVerdict::DropCurrent;
            }
        }

        if !delivered(rec) {
            return SupersededVerdict::Keep;
        }
        let entry = self.subagents.entry(subagent_id).or_default();
        entry.seen_newer = true;
        entry.fields.extend(rec_fields);
        if wf_full {
            entry.workflow_agents_full = true;
        }
        let change_obj = if has_meta_entry {
            rec.msg.pointer("/params/_meta/acpmux/subagents/0").and_then(Value::as_object)
        } else {
            rec.msg.pointer("/params/update").and_then(Value::as_object)
        };
        if let Some(obj) = change_obj {
            record_parent_message_ids(obj, &mut entry.parent_messages);
        }
        SupersededVerdict::Keep
    }
}

#[cfg(test)]
#[path = "superseded_tests.rs"]
mod tests;
