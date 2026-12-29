//! The Hosted Chief copy's rules (CmuxNextHostedChief `HostedChiefCopy.swift`,
//! `HostedChiefCopy+Messages.swift`): the local conversation as `conversation.import` messages, the
//! import and memory batches, the line order, and what each owner reply means. The HTTP calls, the
//! export reads and the retry loop's I/O stay in Swift; it asks these ops what to send and what a
//! reply means.

use super::time;
use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// `ConversationParticipant.localUserID`.
pub const LOCAL_USER: &str = "user_local";
/// A well-formed agent id no account owns: the brain route answers it 403 where Chief brains run and
/// 404 where they do not.
pub const PROBE_AGENT: &str = "agent_00000000000000000000000000";
/// First-call codes that end the history step for good (`conversation.import`).
pub const SKIP_CODES: &[&str] = &["conversation_exists", "forbidden"];
/// Codes in the middle of an import that commit what is in.
pub const PARTIAL_CODES: &[&str] = &["invalid_import", "import_stalled"];
/// The memory copy's attempts: the first, 2 after `brain_on`, 2 after `out_of_order`.
pub const MEMORY_ATTEMPTS: u32 = 5;
/// The memory PUT body's default ceiling (bytes).
pub const MEMORY_MAX_BYTES: i64 = 900_000;
/// An import batch's ceilings (the owner allows 500 and 1 MiB).
pub const BATCH_MESSAGES: usize = 200;
pub const BATCH_BYTES: usize = 700_000;

/// `JSONSerialization.data(withJSONObject:)`'s compact size; `escape_slashes` unless
/// `.withoutEscapingSlashes` (a slash only appears inside a string).
fn json_size(value: &Value, escape_slashes: bool) -> usize {
    let text = value.to_string();
    if escape_slashes {
        text.len().saturating_add(text.bytes().filter(|b| *b == b'/').count())
    } else {
        text.len()
    }
}

/// `HostedChiefCopy.encodedSize`: one line's size in the memory body, its JSON string plus a comma.
pub fn encoded_size(line: &str) -> usize {
    json_size(&json!([line]), false).saturating_sub(1)
}

/// `NSNumber.intValue` of a JSON field (a bool is 0 or 1, a fraction truncates); nil for other values.
fn int_value(value: &Value) -> Option<i64> {
    match value {
        Value::Bool(flag) => Some(i64::from(*flag)),
        Value::Number(number) => number
            .as_i64()
            .or_else(|| number.as_u64().map(|n| n as i64))
            .or_else(|| number.as_f64().map(crate::ops::f64_to_i64_saturating)),
        _ => None,
    }
}

/// `HostedChiefCopy.sorted`: lines ordered by the integer fields `keys` of their JSON objects (a line
/// without one sorts after the others), stable.
pub fn sorted(lines: &[String], keys: &[String]) -> Vec<String> {
    let mut keyed: Vec<(Vec<i64>, &String)> = lines
        .iter()
        .map(|line| {
            let object = serde_json::from_str::<Value>(line).ok();
            let key = keys
                .iter()
                .map(|key| {
                    object
                        .as_ref()
                        .and_then(Value::as_object)
                        .and_then(|o| o.get(key))
                        .and_then(int_value)
                        .unwrap_or(i64::MAX)
                })
                .collect();
            (key, line)
        })
        .collect();
    keyed.sort_by(|a, b| a.0.cmp(&b.0));
    keyed.into_iter().map(|(_, line)| line.clone()).collect()
}

/// One memory PUT's lines (its `after` is the brain's count when it is sent).
#[derive(Serialize, Debug, PartialEq)]
pub struct MemoryBatch {
    pub main: Vec<String>,
    pub tree: Vec<String>,
    pub done: bool,
}

/// `copyMemory`'s batches: the main lines (by `i`) after the brain's `count`, then every tree line (by
/// `l`, `i`), each batch's body under `max_bytes - 256` (a batch takes at least one line), the last one
/// `done`; one batch also for an empty export.
pub fn memory_batches(
    main: &[String],
    tree: &[String],
    count: i64,
    max_bytes: i64,
) -> Vec<MemoryBatch> {
    let main = sorted(main, &["i".into()]);
    let tree = sorted(tree, &["l".into(), "i".into()]);
    let skip = usize::try_from(count.max(0)).unwrap_or(usize::MAX).min(main.len());
    let queue: Vec<(bool, String, i64)> = main
        .iter()
        .skip(skip)
        .map(|line| (true, line.clone(), encoded_size(line) as i64))
        .chain(tree.iter().map(|line| (false, line.clone(), encoded_size(line) as i64)))
        .collect();
    let room = max_bytes.saturating_sub(256);
    let mut out = Vec::new();
    let mut index = 0;
    while out.is_empty() || index < queue.len() {
        let mut batch = MemoryBatch { main: Vec::new(), tree: Vec::new(), done: false };
        let mut bytes: i64 = 0;
        while let Some((is_main, line, size)) = queue.get(index) {
            if !(batch.main.is_empty() && batch.tree.is_empty())
                && bytes.saturating_add(*size) > room
            {
                break;
            }
            index = index.saturating_add(1);
            bytes = bytes.saturating_add(*size);
            if *is_main { batch.main.push(line.clone()) } else { batch.tree.push(line.clone()) }
        }
        batch.done = index >= queue.len();
        out.push(batch);
    }
    out
}

/// `HostedChiefCopy.batches`: the import's message counts per batch, at most 200 messages and 700 KB
/// (the `JSONSerialization` size) each.
pub fn batches(messages: &[Value]) -> Vec<usize> {
    let mut out = Vec::new();
    let mut current = 0usize;
    let mut bytes: usize = 0;
    for message in messages {
        let size = json_size(message, true);
        if current > 0 && (current >= BATCH_MESSAGES || bytes.saturating_add(size) > BATCH_BYTES) {
            out.push(current);
            current = 0;
            bytes = 0;
        }
        current = current.saturating_add(1);
        bytes = bytes.saturating_add(size);
    }
    out.push(current);
    out
}

/// What a memory status read means.
#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum MemoryStatus {
    /// Nothing to copy: the reason is the outcome's.
    Skip { reason: String },
    /// Copy from the brain's count.
    Copy,
    /// Throw the owner's code.
    Fail { code: String },
}

/// `copyMemory`'s read of `GET memory`: a refusal (`brain_impl` skips), a memory that is `done` or
/// `live`, one another copy is `importing` (continued only when `may_continue`), else copy.
pub fn memory_status(
    status: i64,
    state: Option<&str>,
    code: Option<&str>,
    may_continue: bool,
) -> MemoryStatus {
    let Some(state) = state.filter(|_| status == 200) else {
        let code = code.map_or_else(|| format!("http_{status}"), str::to_owned);
        return if code == "brain_impl" {
            MemoryStatus::Skip { reason: code }
        } else {
            MemoryStatus::Fail { code }
        };
    };
    match state {
        "done" | "live" => MemoryStatus::Skip { reason: state.to_owned() },
        "importing" if !may_continue => MemoryStatus::Skip { reason: "importing_elsewhere".into() },
        _ => MemoryStatus::Copy,
    }
}

/// What a refused memory PUT means.
#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum MemoryRefusal {
    Skip {
        reason: String,
    },
    /// Turn the brain off, then start the attempt again.
    BrainOff,
    /// Another copy got further: start again from the brain's count.
    Restart,
    Fail {
        code: String,
    },
}

pub fn memory_refusal(
    status: i64,
    code: Option<&str>,
    brain_on_retries: u32,
    order_retries: u32,
) -> MemoryRefusal {
    let code = code.map_or_else(|| format!("http_{status}"), str::to_owned);
    match code.as_str() {
        "memory_not_empty" | "memory_import_done" | "brain_impl" => {
            MemoryRefusal::Skip { reason: code }
        }
        "brain_on" if brain_on_retries < 2 => MemoryRefusal::BrainOff,
        "out_of_order" if order_retries < 2 => MemoryRefusal::Restart,
        _ => MemoryRefusal::Fail { code },
    }
}

/// What a refused `conversation.import` means.
#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum HistoryRefusal {
    /// The first call: nothing to resume (the outcome's reason is the code).
    Skip,
    /// Another run moved it: begin again to read where it stands.
    Begin,
    /// A refusal of the content: commit what is in (partial).
    Commit,
    /// Throw: the next run tries again.
    Fail,
}

/// `copyHistory`'s refusals: on the first call the skip codes end the step; later, `import_out_of_order`
/// begins again while fewer than 3 begins ran, the partial codes commit, anything else throws.
pub fn history_refusal(code: &str, first: bool, starts: u32) -> HistoryRefusal {
    if first {
        return if SKIP_CODES.contains(&code) {
            HistoryRefusal::Skip
        } else {
            HistoryRefusal::Fail
        };
    }
    if code == "import_out_of_order" && starts < 3 {
        HistoryRefusal::Begin
    } else if PARTIAL_CODES.contains(&code) {
        HistoryRefusal::Commit
    } else {
        HistoryRefusal::Fail
    }
}

/// `brainsAvailable`: the probe's 403 is yes, 404 no, anything else (or no reply) unknown.
pub fn brains(status: Option<i64>) -> Option<bool> {
    match status {
        Some(403) => Some(true),
        Some(404) => Some(false),
        _ => None,
    }
}

// MARK: Messages

/// ICU's line terminators: `$` also matches before one at the very end.
fn strip_final_terminator(text: &str) -> &str {
    if let Some(rest) = text.strip_suffix("\r\n") {
        return rest;
    }
    match text.chars().last() {
        Some('\n' | '\u{b}' | '\u{c}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}') => {
            let mut chars = text.chars();
            chars.next_back();
            chars.as_str()
        }
        _ => text,
    }
}

/// `^msg_[A-Za-z0-9]{1,40}$` as NSRegularExpression matches it.
fn is_owner_id(id: &str) -> bool {
    strip_final_terminator(id).strip_prefix("msg_").is_some_and(|rest| {
        (1..=40).contains(&rest.len()) && rest.bytes().all(|b| b.is_ascii_alphanumeric())
    })
}

/// `mapIDs`: exact string values and object keys found in `ids` (never text that only contains one).
fn map_ids(value: &Value, ids: &BTreeMap<String, String>) -> Value {
    match value {
        Value::String(text) => {
            Value::String(ids.get(text).cloned().unwrap_or_else(|| text.clone()))
        }
        Value::Array(list) => Value::Array(list.iter().map(|v| map_ids(v, ids)).collect()),
        Value::Object(object) => Value::Object(
            object
                .iter()
                .map(|(key, v)| {
                    (ids.get(key).cloned().unwrap_or_else(|| key.clone()), map_ids(v, ids))
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

/// `stamp`: `2026-10-19T07:00:00.000Z`.
pub fn stamp(seconds: f64) -> String {
    time::fractional_local(seconds, 0)
}

fn text<'a>(object: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    object.get(key).and_then(Value::as_str)
}

fn clamp(value: f64, low: f64, high: f64) -> f64 {
    value.max(low).min(high)
}

/// `HostedChiefCopy.importMessages`: the local Chief conversation's messages (`ConversationMessage` as
/// `JSONEncoder` writes it) as `conversation.import` messages of the Hosted Chief's main conversation:
/// only the local user's and the local Chief's messages, the local ids mapped to the account's (exact
/// string values and keys only), dense seqs from 1, text and work parts only (at most 16; none becomes
/// `[attachment]`), times with milliseconds never going back nor past `now + 240`, and references to
/// a dropped message or part removed.
pub fn import_messages(
    local: &[Value],
    user: &str,
    chief: &str,
    local_chief: &str,
    now: f64,
) -> Vec<Value> {
    let ids: BTreeMap<String, String> =
        [(LOCAL_USER.to_owned(), user.to_owned()), (local_chief.to_owned(), chief.to_owned())]
            .into_iter()
            .collect();
    let empty = Map::new();
    let mut ordered: Vec<&Map<String, Value>> = local.iter().filter_map(Value::as_object).collect();
    ordered.sort_by_key(|m| m.get("seq").and_then(Value::as_u64).unwrap_or(0));
    let mut out: Vec<Value> = Vec::new();
    // Kept messages by their LOCAL id: the new id, each kept part's old index -> new index, and
    // whether it is a thread root.
    let mut kept: BTreeMap<String, (String, BTreeMap<u64, usize>, bool)> = BTreeMap::new();
    let mut used = BTreeSet::new();
    let mut keys = BTreeSet::new();
    let mut previous: Option<f64> = None;
    let latest = now + 240.0;
    for message in ordered {
        let local_author = text(message, "author").unwrap_or_default();
        if !ids.contains_key(local_author) {
            continue;
        }
        let raw = map_ids(&Value::Object(message.clone()), &ids);
        let raw = raw.as_object().unwrap_or(&empty);
        let local_id = text(message, "id").unwrap_or_default();
        let plain: String = local_id.chars().filter(char::is_ascii_alphanumeric).take(40).collect();
        let message_id =
            if is_owner_id(local_id) { local_id.to_owned() } else { format!("msg_{plain}") };
        if message_id.chars().count() <= 4
            || used.contains(&message_id)
            || kept.contains_key(local_id)
        {
            continue;
        }
        let author = text(raw, "author").unwrap_or_default().to_owned();
        let parsed = time::parse(text(message, "created_at").unwrap_or_default())
            .or(previous)
            .unwrap_or(now);
        let created = parsed.max(previous.unwrap_or(parsed)).min(latest);
        previous = Some(created);
        let at = |key: &str| {
            text(message, key)
                .map(|value| stamp(clamp(time::parse(value).unwrap_or(created), created, latest)))
        };
        let retracted = at("retracted_at");
        let mut parts: Vec<Value> = Vec::new();
        let mut part_map: BTreeMap<u64, usize> = BTreeMap::new();
        if retracted.is_none() {
            let raw_parts = raw.get("parts").and_then(Value::as_array).cloned().unwrap_or_default();
            for (index, part) in raw_parts.iter().enumerate() {
                if parts.len() >= 16 {
                    break;
                }
                let Some(object) = part.as_object() else { continue };
                let keep = match text(object, "type") {
                    Some("text") => !text(object, "text").unwrap_or_default().is_empty(),
                    Some("work") => true,
                    _ => false,
                };
                if keep {
                    part_map.insert(index as u64, parts.len());
                    parts.push(part.clone());
                }
            }
            if parts.is_empty() {
                parts.push(json!({"type": "text", "text": "[attachment]"}));
            }
        }
        let mut key = text(message, "client_msg_id").unwrap_or_default().to_owned();
        if key.is_empty()
            || key.chars().any(|c| !('\u{21}'..='\u{7e}').contains(&c))
            || key.len() > 128
            || keys.contains(&format!("{author}:{key}"))
        {
            key = message_id.clone();
        }
        keys.insert(format!("{author}:{key}"));
        let mut next = Map::new();
        next.insert("id".into(), json!(message_id));
        next.insert("seq".into(), json!(out.len().saturating_add(1)));
        next.insert("client_msg_id".into(), json!(key));
        next.insert("author".into(), json!(author));
        next.insert("parts".into(), Value::Array(parts));
        next.insert("created_at".into(), json!(stamp(created)));
        if let Some(retracted) = &retracted {
            next.insert("retracted_at".into(), json!(retracted));
        } else if let Some(edited) = at("edited_at") {
            next.insert("edited_at".into(), json!(edited));
        }
        if let Some(reply) = message.get("reply_to").and_then(Value::as_object) {
            let found = text(reply, "message_id").and_then(|id| kept.get(id));
            let index = reply.get("part_index").and_then(Value::as_u64);
            if let Some((id, map, _)) = found
                && let Some(index) = index.and_then(|i| map.get(&i))
            {
                next.insert("reply_to".into(), json!({"message_id": id, "part_index": index}));
            }
        }
        if let Some((id, _, true)) = text(message, "thread_root").and_then(|root| kept.get(root)) {
            next.insert("thread_root".into(), json!(id));
        }
        if retracted.is_none() {
            let reactions: Vec<Value> = raw
                .get("reactions")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|reaction| {
                    let object = reaction.as_object()?;
                    let by = text(object, "author")?;
                    if !ids.values().any(|v| v == by) {
                        return None;
                    }
                    let index = part_map.get(&object.get("part_index")?.as_u64()?)?;
                    let at = time::parse(text(object, "at")?)?;
                    let mut reaction = object.clone();
                    reaction.insert("part_index".into(), json!(index));
                    reaction.insert("at".into(), json!(stamp(clamp(at, created, latest))));
                    Some(Value::Object(reaction))
                })
                .collect();
            if !reactions.is_empty() {
                next.insert("reactions".into(), Value::Array(reactions));
            }
        }
        let root = !next.contains_key("thread_root");
        kept.insert(local_id.to_owned(), (message_id.clone(), part_map, root));
        used.insert(message_id);
        out.push(Value::Object(next));
    }
    out
}

// MARK: Ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImportRequest {
    #[serde(default)]
    messages: Vec<Value>,
    user: String,
    chief: String,
    local_chief: String,
    /// Seconds since 1970.
    now: f64,
}

#[derive(Deserialize)]
struct MessagesRequest {
    #[serde(default)]
    messages: Vec<Value>,
}

#[derive(Deserialize)]
struct SortedRequest {
    #[serde(default)]
    lines: Vec<String>,
    #[serde(default)]
    keys: Vec<String>,
}

#[derive(Deserialize)]
struct LineRequest {
    line: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MemoryBatchesRequest {
    #[serde(default)]
    main: Vec<String>,
    #[serde(default)]
    tree: Vec<String>,
    #[serde(default)]
    count: i64,
    #[serde(default)]
    max_bytes: Option<i64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MemoryStatusRequest {
    status: i64,
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    may_continue: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MemoryRefusalRequest {
    status: i64,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    brain_on_retries: u32,
    #[serde(default)]
    order_retries: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HistoryRefusalRequest {
    code: String,
    #[serde(default)]
    first: bool,
    #[serde(default)]
    starts: u32,
}

#[derive(Deserialize)]
struct BrainsRequest {
    #[serde(default)]
    status: Option<i64>,
}

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "hosted_copy_import_messages" => {
            let r: ImportRequest = parse(request)?;
            Ok(
                json!({ "messages": import_messages(&r.messages, &r.user, &r.chief, &r.local_chief, r.now) }),
            )
        }
        "hosted_copy_batches" => {
            let r: MessagesRequest = parse(request)?;
            Ok(json!({ "counts": batches(&r.messages) }))
        }
        "hosted_copy_sorted" => {
            let r: SortedRequest = parse(request)?;
            Ok(json!({ "lines": sorted(&r.lines, &r.keys) }))
        }
        "hosted_copy_encoded_size" => {
            let r: LineRequest = parse(request)?;
            Ok(json!({ "size": encoded_size(&r.line) }))
        }
        "hosted_copy_memory_batches" => {
            let r: MemoryBatchesRequest = parse(request)?;
            let batches =
                memory_batches(&r.main, &r.tree, r.count, r.max_bytes.unwrap_or(MEMORY_MAX_BYTES));
            Ok(json!({ "batches": batches }))
        }
        "hosted_copy_memory_status" => {
            let r: MemoryStatusRequest = parse(request)?;
            let mut out = serde_json::to_value(memory_status(
                r.status,
                r.state.as_deref(),
                r.code.as_deref(),
                r.may_continue,
            ))
            .map_err(|_| OpError::Unknown)?;
            if let Some(map) = out.as_object_mut() {
                map.insert("attempts".into(), json!(MEMORY_ATTEMPTS));
                map.insert("retriesCode".into(), json!("memory_retries"));
            }
            Ok(out)
        }
        "hosted_copy_memory_refusal" => {
            let r: MemoryRefusalRequest = parse(request)?;
            reply(&memory_refusal(r.status, r.code.as_deref(), r.brain_on_retries, r.order_retries))
        }
        "hosted_copy_history_refusal" => {
            let r: HistoryRefusalRequest = parse(request)?;
            reply(&history_refusal(&r.code, r.first, r.starts))
        }
        "hosted_copy_brains" => {
            let r: BrainsRequest = parse(request)?;
            Ok(json!({ "available": brains(r.status), "probeAgent": PROBE_AGENT }))
        }
        _ => Err(OpError::Unknown),
    }
}
