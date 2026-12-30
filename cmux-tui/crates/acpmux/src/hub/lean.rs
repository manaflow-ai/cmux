//! A page as the phone draws it (`_acpmux/events` `lean: true`, capability `events-lean-v1`).
//!
//! The phone reads a chat's history a page at a time, and one long Codex chat (2026-12-18,
//! 59,933 records of the phone's kinds) was 108.8 MB of JSON, most of it bytes no reader draws:
//! - `_meta.terminal_output_delta`, Codex's output increments (16.7 MB): the call's `content`
//!   holds the same output whole, and no reader folds the increments (`store/superseded.rs`);
//! - 31,995 `tool_call_update`s left with nothing but the notes that say what was left out of
//!   them (`supersededContent`, `droppedOutputDelta`, 15.3 MB of envelopes);
//! - 3,936 `session_info_update`s and 3,933 `usage_limits` records, each a newer one replaces;
//! - the envelope each record repeats: its `sessionId` (the page's), `msg.jsonrpc`,
//!   `msg.params.sessionId`; a command's `rawInput.commandLine` beside its `command`; a location's
//!   `canonicalPath` equal to its `path`.
//!
//! A reader that names `lean` gets the page without them. Nothing it draws changes: every
//! message, thought, tool call, its input, output, diff and status, every timestamp, every
//! subagent's attribution (`params._meta.acpmux.subagent` and `subagents`), pi's
//! `_meta.terminal_output` (which a reader appends) and a cut output's marker stay. An increment
//! stays when nothing in the read holds the output it adds to: a call still running, or one that
//! ended with no output after it. A reader that does not name `lean` (the Mac's pane, the web
//! client, an older phone) reads every record as before, and the live stream is never touched.

use super::*;
use serde_json::Map;
use std::collections::{BTreeSet, HashMap};

/// Codex's output increment in an update's `_meta`.
const DELTA: &str = "terminal_output_delta";
/// Notes on what a stored or paged update left out (`store/deferred.rs`, `store/superseded.rs`):
/// a reader reads none of them.
const NOTES: &[&str] = &["supersededContent", "droppedOutputDelta"];
/// Where an update says its content was left out because a newer update carries it.
const SUPERSEDED_NOTE: &str = "supersededContent";

fn is_update(rec: &EventRecord) -> bool {
    rec.dir == "in" && rec.msg.get("method").and_then(Value::as_str) == Some(method::SESSION_UPDATE)
}

fn is_tool_record(rec: &EventRecord) -> bool {
    matches!(rec.kind.as_str(), "tool_call" | "tool_call_update") && is_update(rec)
}

fn has_content(update: &Map<String, Value>) -> bool {
    update.get("content").is_some_and(|c| !c.is_null())
}

/// `update._meta.acpmux`, if it is an object.
fn acpmux_meta(update: &mut Map<String, Value>) -> Option<&mut Map<String, Value>> {
    update.get_mut("_meta")?.as_object_mut()?.get_mut("acpmux")?.as_object_mut()
}

/// Drops `update._meta.acpmux` when it is empty, then `update._meta` when that is.
fn drop_empty_meta(update: &mut Map<String, Value>) {
    let Some(meta) = update.get_mut("_meta").and_then(Value::as_object_mut) else { return };
    if meta.get("acpmux").and_then(Value::as_object).is_some_and(Map::is_empty) {
        meta.remove("acpmux");
    }
    if meta.is_empty() {
        update.remove("_meta");
    }
}

/// Drops an update's increment and the notes beside it.
fn drop_delta(update: &mut Map<String, Value>) {
    if let Some(meta) = update.get_mut("_meta").and_then(Value::as_object_mut) {
        meta.remove(DELTA);
    }
    if let Some(acpmux) = acpmux_meta(update) {
        for note in NOTES {
            acpmux.remove(*note);
        }
    }
    drop_empty_meta(update);
}

/// `rec` as a lean page carries it; false when it carries nothing a reader folds, and the page
/// leaves it out. Only what this record holds is asked; what newer records hold is
/// [`after_fold`]'s and [`Newest`]'s.
pub(super) fn trim(rec: &mut EventRecord) -> bool {
    if rec.dir != "in" {
        return true;
    }
    let tool = is_tool_record(rec);
    let update_record = is_update(rec);
    let Some(msg) = rec.msg.as_object_mut() else { return true };
    msg.remove("jsonrpc");
    if !update_record {
        return true;
    }
    let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) else { return true };
    // The agent's own session id (or a native subagent's, which `_meta.acpmux.subagent` names
    // too): a page is of one chat, named in its ask.
    params.remove("sessionId");
    if !tool {
        return true;
    }
    let Some(update) = params.get_mut("update").and_then(Value::as_object_mut) else {
        return true;
    };
    // The command the agent ran, as its shell line: a reader shows `command`.
    if let Some(input) = update.get_mut("rawInput").and_then(Value::as_object_mut)
        && input.contains_key("command")
    {
        input.remove("commandLine");
    }
    for location in update.get_mut("locations").and_then(Value::as_array_mut).into_iter().flatten()
    {
        let Some(location) = location.as_object_mut() else { continue };
        let drop_canonical = matches!(
            (
                location.get("path"),
                location
                    .get("_meta")
                    .and_then(|m| m.get("acpmux"))
                    .and_then(|a| a.get("canonicalPath")),
            ),
            (Some(path), Some(canonical)) if path == canonical
        );
        let Some(meta) = location.get_mut("_meta").and_then(Value::as_object_mut) else {
            continue;
        };
        if drop_canonical
            && let Some(acpmux) = meta.get_mut("acpmux").and_then(Value::as_object_mut)
        {
            acpmux.remove("canonicalPath");
            if acpmux.is_empty() {
                meta.remove("acpmux");
            }
        }
        if meta.is_empty() {
            location.remove("_meta");
        }
    }
    // The increment is in the output this update holds, or in the output of a newer update of
    // its call that left this one's out (the store and the page note it so).
    let superseded = update
        .get("_meta")
        .and_then(|m| m.get("acpmux"))
        .and_then(|a| a.get(SUPERSEDED_NOTE))
        .is_some();
    if has_content(update) || superseded {
        drop_delta(update);
    } else if let Some(acpmux) = acpmux_meta(update) {
        for note in NOTES {
            acpmux.remove(*note);
        }
        drop_empty_meta(update);
    }
    rec.kind != "tool_call_update"
        || update.keys().any(|k| k != "sessionUpdate" && k != "toolCallId")
}

/// After a newest-first read's superseded fold (`store/superseded.rs`) read `rec`: when a newer
/// update of its call in the read holds the call's output (`newer_output`), its increment goes,
/// and so does the note the fold may have left on it. True when the record changed.
pub(super) fn after_fold(rec: &mut EventRecord, newer_output: bool) -> bool {
    if !is_tool_record(rec) {
        return false;
    }
    let Some(update) = rec.msg.pointer_mut("/params/update").and_then(Value::as_object_mut) else {
        return false;
    };
    let noted = update
        .get("_meta")
        .and_then(|m| m.get("acpmux"))
        .and_then(Value::as_object)
        .is_some_and(|a| NOTES.iter().any(|n| a.contains_key(*n)));
    let delta = update.get("_meta").and_then(|m| m.get(DELTA)).is_some();
    if !(noted || (delta && newer_output)) {
        return false;
    }
    if newer_output || has_content(update) {
        drop_delta(update);
    } else if let Some(acpmux) = acpmux_meta(update) {
        for note in NOTES {
            acpmux.remove(*note);
        }
        drop_empty_meta(update);
    }
    true
}

/// What a newest-first lean read has passed of the records a newer one replaces whole: a chat's
/// `usage_limits` (each the plan's limits whole, `permissions.rs`) and its `session_info_update`s
/// (each field a newer one carries again replaces the older's, as a reader applies them).
#[derive(Default)]
struct InfoFields {
    top: BTreeSet<String>,
    meta: BTreeSet<String>,
}

impl InfoFields {
    fn covers(&self, update: &Map<String, Value>) -> bool {
        update.iter().all(|(key, value)| match (key.as_str(), value.as_object()) {
            ("sessionUpdate", _) => true,
            ("_meta", Some(meta)) => meta.keys().all(|k| self.meta.contains(k.as_str())),
            _ => self.top.contains(key.as_str()),
        })
    }

    fn record(&mut self, update: &Map<String, Value>) {
        for (key, value) in update {
            match (key.as_str(), value.as_object()) {
                ("sessionUpdate", _) => {}
                ("_meta", Some(meta)) => {
                    for k in meta.keys() {
                        if !self.meta.contains(k.as_str()) {
                            self.meta.insert(k.clone());
                        }
                    }
                }
                _ => {
                    if !self.top.contains(key.as_str()) {
                        self.top.insert(key.clone());
                    }
                }
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Newest {
    usage_limits: bool,
    /// Fields newer `session_info_update`s carry for the root chat (no `subagent`).
    info_root: InfoFields,
    /// Fields newer `session_info_update`s carry for string subagent ids.
    info_subagent: HashMap<String, InfoFields>,
    /// Fallback for non-string `subagent` JSON values.
    info_other: HashMap<String, InfoFields>,
}

impl Newest {
    /// Whether newer records of the read already replace all `rec` says; else notes what it says.
    pub(super) fn replaced(&mut self, rec: &EventRecord) -> bool {
        if rec.dir == "mux" && rec.kind == "usage_limits" {
            return std::mem::replace(&mut self.usage_limits, true);
        }
        if rec.kind != "session_info_update" || !is_update(rec) {
            return false;
        }
        let Some(params) = rec.msg.get("params") else { return false };
        let Some(update) = params.get("update").and_then(Value::as_object) else { return false };
        if update.get("sessionUpdate").and_then(Value::as_str) != Some("session_info_update") {
            return false;
        }
        // Anything else on the record (`params._meta` but its subagent) is read whole.
        let plain = params.get("_meta").is_none_or(|meta| {
            meta.as_object().is_some_and(|meta| {
                meta.keys().all(|k| k == "acpmux")
                    && meta
                        .get("acpmux")
                        .and_then(Value::as_object)
                        .is_some_and(|a| a.keys().all(|k| k == "subagent" || k == "segment"))
            })
        });
        let newer = match params.pointer("/_meta/acpmux/subagent") {
            None => &mut self.info_root,
            Some(Value::String(id)) => {
                if let Some(existing) = self.info_subagent.get_mut(id.as_str()) {
                    existing
                } else {
                    self.info_subagent.entry(id.clone()).or_default()
                }
            }
            Some(other) => self.info_other.entry(other.to_string()).or_default(),
        };
        if plain && newer.covers(update) {
            return true;
        }
        newer.record(update);
        false
    }
}
