//! The params rule (P1), the prompt `_meta` strip, the gesture ticket and the
//! session scope (CmuxNextAgentPane AcpmuxPaneMethods.swift
//! `breaksParamsRule`, `strippingPromptMeta`, `takeGestureTicket`,
//! `requestedSetting`; AgentPaneTransport+Check.swift `sessionRefusal`).

use crate::data::policy;
use crate::error::Refusal;
use crate::frame::{Refused, contains, raw_id};
use serde_json::{Map, Value};
use std::collections::BTreeSet;

/// P1: whether a page frame breaks the params rule. On every method: a
/// top-level param outside the method's known params; a `_meta` that is not
/// an object, or that holds a key other than `acpmux`; an `acpmux` key outside
/// the method's list. On every method except set_mode and set_config_option,
/// also a daemon `modeFields` name at the top of params or in `acpmux`. A
/// set_mode or set_config_option with the gesture ticket in `_meta` redeems
/// it: its `_meta` may hold nothing else (R1).
pub fn breaks_params_rule(
    object: &Map<String, Value>,
    mode_fields: Option<&BTreeSet<String>>,
) -> bool {
    params_rule_violation(object, mode_fields).is_some()
}

/// The value-free reason a frame breaks P1, matching the Swift host's
/// `paramsRuleViolation`.  Names and rule parts are safe to expose to the
/// page; parameter values never enter this string.
pub fn params_rule_violation(
    object: &Map<String, Value>,
    mode_fields: Option<&BTreeSet<String>>,
) -> Option<String> {
    let p = policy();
    let (Some(method), Some(raw_params)) =
        (object.get("method").and_then(Value::as_str), object.get("params"))
    else {
        return None;
    };
    let Some(params) = raw_params.as_object() else {
        return Some("params is not an object".into());
    };
    let Some(known) = p.known_params.get(method) else {
        return (!params.is_empty()).then(|| format!("{method} takes no params"));
    };
    if let Some(key) = params.keys().filter(|k| !contains(&known.params, k)).min() {
        return Some(format!("unknown param {}", quoted(key)));
    }
    if matches!(method, "acp.trust.get" | "acp.trust.set")
        && params.get("peer").is_some_and(|peer| peer.as_str().is_none_or(str::is_empty))
    {
        return Some("peer is not a machine name".into());
    }
    let setting = contains(&p.setting_methods, method);
    let empty = BTreeSet::new();
    let denied = if setting { &empty } else { mode_fields.unwrap_or(&empty) };
    if let Some(key) = params.keys().filter(|k| contains(denied, k)).min() {
        return Some(format!("mode field {}", quoted(key)));
    }
    let raw_meta = params.get("_meta")?;
    let Some(meta) = raw_meta.as_object() else { return Some("_meta is not an object".into()) };
    if setting && meta.contains_key(&p.gesture_ticket_key) {
        return meta
            .keys()
            .filter(|k| *k != &p.gesture_ticket_key)
            .min()
            .map(|k| format!("unknown _meta key {}", quoted(k)));
    }
    // A permission answer's `_meta` holds the pick's ticket and nothing else, as
    // does a plan build's (it answers the plan approval).
    if matches!(method, "_acpmux/permission_respond" | "_acpmux/plan/build" | "chat.fix_from_link")
    {
        return (meta.len() != 1 || !meta.contains_key(&p.gesture_ticket_key))
            .then(|| "_meta holds more than the gesture ticket".into());
    }
    // A prompt held for the folder trust answer redeems its ticket beside its
    // acpmux.promptId.
    let prompt = method == "session/prompt";
    if let Some(key) = meta
        .keys()
        .filter(|k| {
            k.as_str() != "acpmux"
                && k.as_str() != TRACEPARENT_KEY
                && !(prompt && *k == &p.gesture_ticket_key)
        })
        .min()
    {
        return Some(format!("unknown _meta key {}", quoted(key)));
    }
    if meta.get(TRACEPARENT_KEY).is_some_and(|v| !is_traceparent(v)) {
        return Some("_meta.traceparent is not a W3C traceparent".into());
    }
    let raw_acpmux = meta.get("acpmux")?;
    let Some(acpmux) = raw_acpmux.as_object() else {
        return Some("_meta.acpmux is not an object".into());
    };
    if let Some(key) = acpmux.keys().filter(|k| contains(denied, k)).min() {
        return Some(format!("mode field {} in _meta.acpmux", quoted(key)));
    }
    if let Some(key) = acpmux.keys().filter(|k| !contains(&known.acpmux, k)).min() {
        return Some(format!("unknown _meta.acpmux key {}", quoted(key)));
    }
    // A harness list's peer names one machine (AcpmuxPaneMethods+Params.swift
    // `breaksParamsRule`): a non-empty string.
    if method == "_acpmux/harnesses"
        && acpmux.get("peer").is_some_and(|peer| peer.as_str().is_none_or(str::is_empty))
    {
        return Some("_meta.acpmux.peer is not a machine name".into());
    }
    // A start's model is a spawn parameter (Claude Code's `--model`, `${model}`
    // in a harness's argv or env): one model id, never a flag or anything else.
    if method != "session/new" {
        return None;
    }
    let harness = acpmux.get("harness").and_then(Value::as_str).unwrap_or_default();
    if acpmux
        .get("model")
        .is_some_and(|m| m.as_str().is_none_or(|id| !is_model_id(id, Some(harness))))
    {
        return Some("_meta.acpmux.model is not a model id".into());
    }
    acpmux
        .get("cloudRegistryId")
        .is_some_and(|registry| {
            registry.as_str().is_none_or(|id| id.is_empty() || id.len() > 128)
                || acpmux.get("peer").and_then(Value::as_str).is_none_or(str::is_empty)
        })
        .then(|| "_meta.acpmux.cloudRegistryId requires a peer and a registry id".into())
}

fn quoted(key: &str) -> String {
    let end = key.char_indices().nth(64).map_or(key.len(), |(idx, _)| idx);
    let head = key.get(..end).unwrap_or(key);
    let mut out = String::with_capacity(head.len() + 2);
    out.push('"');
    out.push_str(head);
    out.push('"');
    out
}

/// The one `_meta` key besides `acpmux` any request may carry: the W3C trace
/// context of the user action that sent it (one trace id per action,
/// cmux#55505), which acpmux writes into its `CMUX_TRACE_FILE` trace. Mirrors
/// AcpmuxPaneMethods+Params.swift `traceparentKey`.
pub const TRACEPARENT_KEY: &str = "traceparent";

/// `00-<32 hex trace id>-<16 hex parent id>-<2 hex flags>`, lowercase, nothing
/// else (Swift `isTraceparent`).
pub fn is_traceparent(value: &Value) -> bool {
    let Some(text) = value.as_str() else { return false };
    let b = text.as_bytes();
    b.len() == 55
        && b.iter().enumerate().all(|(i, &c)| match i {
            2 | 35 | 52 => c == b'-',
            _ => c.is_ascii_digit() || (b'a'..=b'f').contains(&c),
        })
}

/// P0, before the params rule: `object` with every key the method's lists
/// do not name removed, and those keys' paths (`limit`, `_meta.other`,
/// `_meta.acpmux.peerRowBatches`), sorted; None when it names none (the
/// frame goes unchanged). A page newer than this host may send a field the
/// host has never heard of (cmux#46563 sent `initialize`
/// `_meta.acpmux.peerRowBatches`, and a relay that refused it refused every
/// chat's open; cmux#42185 `settled` and cmux#42460 `hold` had done the same
/// to every attach). Dropped, the field never reaches the daemon, which then
/// answers as it did before the field existed: what is sent is a part of the
/// page's frame that the params rule passes on its own, so the strip never
/// grants more than refusing would.
///
/// It keeps what the params rule refuses on purpose, so that rule still
/// refuses it: a daemon `modeFields` name outside set_mode and
/// set_config_option, a `params`, `_meta` or `_meta.acpmux` that is not an
/// object, and the `_meta` of a frame that redeems a gesture ticket (R1, the
/// setting methods with the ticket, `_acpmux/permission_respond`,
/// `_acpmux/plan/build`, `chat.fix_from_link`: nothing but the ticket).
/// An unknown method is the allowlist's, never this strip's.
fn has_unknown_params(object: &Map<String, Value>, mode_fields: Option<&BTreeSet<String>>) -> bool {
    let p = policy();
    let Some(method) = object.get("method").and_then(Value::as_str) else { return false };
    let Some(params) = object.get("params").and_then(Value::as_object) else { return false };
    let none = crate::data::KnownParams::default();
    let known = p.known_params.get(method).unwrap_or(&none);
    let setting = contains(&p.setting_methods, method);
    let empty = BTreeSet::new();
    let denied = if setting { &empty } else { mode_fields.unwrap_or(&empty) };
    let keep = |list: &BTreeSet<String>, k: &str| contains(list, k) || contains(denied, k);
    if params.iter().any(|(k, v)| !(keep(&known.params, k) || (k == "_meta" && !v.is_object()))) {
        return true;
    }
    let ticket_only = matches!(
        method,
        "_acpmux/permission_respond" | "_acpmux/plan/build" | "chat.fix_from_link"
    );
    if let Some(meta) = params.get("_meta").and_then(Value::as_object)
        && !ticket_only
        && !(setting && meta.contains_key(&p.gesture_ticket_key))
    {
        let prompt = method == "session/prompt";
        if meta.keys().any(|k| {
            !(k == "acpmux" || k == TRACEPARENT_KEY || (prompt && *k == p.gesture_ticket_key))
        }) {
            return true;
        }
        if let Some(acpmux) = meta.get("acpmux").and_then(Value::as_object)
            && acpmux.keys().any(|k| {
                !(keep(&known.acpmux, k) || INITIALIZE_REFUSED_ACPMUX.contains(&k.as_str()))
            })
        {
            return true;
        }
    }
    false
}

/// In-place version of [`stripping_unknown_params`] that avoids cloning `object` and `params`.
pub(crate) fn strip_unknown_params_in_place(
    object: &mut Map<String, Value>,
    mode_fields: Option<&BTreeSet<String>>,
) -> Vec<String> {
    if !has_unknown_params(object, mode_fields) {
        return Vec::new();
    }
    let p = policy();
    let Some(method_str) = object.get("method").and_then(Value::as_str) else { return Vec::new() };
    let method = method_str.to_owned();
    let Some(params) = object.get_mut("params").and_then(Value::as_object_mut) else {
        return Vec::new();
    };
    let none = crate::data::KnownParams::default();
    let known = p.known_params.get(method.as_str()).unwrap_or(&none);
    let setting = contains(&p.setting_methods, &method);
    let empty = BTreeSet::new();
    let denied = if setting { &empty } else { mode_fields.unwrap_or(&empty) };
    let keep = |list: &BTreeSet<String>, k: &str| contains(list, k) || contains(denied, k);
    let mut dropped = Vec::new();
    params.retain(|k, v| {
        let kept = keep(&known.params, k) || (k == "_meta" && !v.is_object());
        if !kept {
            dropped.push(k.clone());
        }
        kept
    });
    let ticket_only = matches!(
        method.as_str(),
        "_acpmux/permission_respond" | "_acpmux/plan/build" | "chat.fix_from_link"
    );
    if let Some(meta) = params.get_mut("_meta").and_then(Value::as_object_mut)
        && !ticket_only
        && !(setting && meta.contains_key(&p.gesture_ticket_key))
    {
        let prompt = method == "session/prompt";
        meta.retain(|k, _| {
            let kept =
                k == "acpmux" || k == TRACEPARENT_KEY || (prompt && *k == p.gesture_ticket_key);
            if !kept {
                dropped.push(format!("_meta.{k}"));
            }
            kept
        });
        if let Some(acpmux) = meta.get_mut("acpmux").and_then(Value::as_object_mut) {
            acpmux.retain(|k, _| {
                let kept =
                    keep(&known.acpmux, k) || INITIALIZE_REFUSED_ACPMUX.contains(&k.as_str());
                if !kept {
                    dropped.push(format!("_meta.acpmux.{k}"));
                }
                kept
            });
        }
    }
    dropped.sort();
    dropped
}

pub fn stripping_unknown_params(
    object: &Map<String, Value>,
    mode_fields: Option<&BTreeSet<String>>,
) -> Option<(Map<String, Value>, Vec<String>)> {
    if !has_unknown_params(object, mode_fields) {
        return None;
    }
    let mut cloned = object.clone();
    let dropped = strip_unknown_params_in_place(&mut cloned, mode_fields);
    if dropped.is_empty() { None } else { Some((cloned, dropped)) }
}

/// The `_meta.acpmux` keys an `initialize` may never carry, even as an opt-in
/// the relay does not know: the LocalApp token is the host's alone and the
/// person key never crosses the socket (cx-fcaq). They stay refused, as does a
/// daemon `modeFields` name (AcpmuxPaneMethods+Params.swift
/// `initializeRefusedAcpmux`).
pub const INITIALIZE_REFUSED_ACPMUX: [&str; 2] = ["localAppToken", "personKey"];

/// The handshake fails safe (AcpmuxPaneMethods+Params.swift
/// `strippingInitializeOptIns`): an `initialize` with `_meta.acpmux` keys
/// outside its known list (capability opt-ins a newer page asks for, as
/// cmux#46563's `peerRowBatches` was) goes with those keys removed, so the
/// daemon never sees them, instead of the relay refusing every connect. Only
/// those keys: a credential ([`INITIALIZE_REFUSED_ACPMUX`]) or a daemon mode
/// field stays for the params rule to refuse, as do an unknown top-level
/// param, a `_meta` key beside `acpmux`, a non-object `_meta` or `acpmux`, and
/// every key on every other method. None: nothing to strip. The keys come
/// sorted.
pub fn stripping_initialize_opt_ins(
    object: &Map<String, Value>,
    mode_fields: Option<&BTreeSet<String>>,
) -> Option<(Map<String, Value>, Vec<String>)> {
    let p = policy();
    if object.get("method").and_then(Value::as_str) != Some(p.initialize.as_str()) {
        return None;
    }
    let known = p.known_params.get(&p.initialize)?;
    let params = object.get("params")?.as_object()?;
    let meta = params.get("_meta")?.as_object()?;
    let acpmux = meta.get("acpmux")?.as_object()?;
    // Compared as the params rule compares (NFC), so no spelling of a refused
    // key is stripped instead of refused.
    let refused: BTreeSet<String> =
        INITIALIZE_REFUSED_ACPMUX.iter().map(|k| (*k).to_owned()).collect();
    let keys: Vec<String> = acpmux
        .keys()
        .filter(|k| {
            !contains(&known.acpmux, k)
                && !contains(&refused, k)
                && !mode_fields.is_some_and(|m| contains(m, k))
        })
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if keys.is_empty() {
        return None;
    }
    let mut acpmux = acpmux.clone();
    for key in &keys {
        acpmux.remove(key);
    }
    let mut meta = meta.clone();
    meta.insert("acpmux".into(), Value::Object(acpmux));
    let mut params = params.clone();
    params.insert("_meta".into(), Value::Object(meta));
    let mut object = object.clone();
    object.insert("params".into(), Value::Object(params));
    Some((object, keys))
}

/// The longest `_meta.acpmux.model` a start may carry, in bytes.
pub const MAXIMUM_MODEL_ID_BYTES: usize = 256;

/// One plain model id as harnesses name them (`claude-opus-5-5[1m]`,
/// `provider/model:tag`, `model@version`): 1 to [`MAXIMUM_MODEL_ID_BYTES`]
/// ASCII letters, digits and `._-/:@[]+`, not starting with `-`
/// (AcpmuxPaneMethods+Params.swift `isModelID`).
fn is_plain_model_id(model: &str) -> bool {
    !model.is_empty()
        && model.len() <= MAXIMUM_MODEL_ID_BYTES
        && !model.starts_with('-')
        && model.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-/:@[]+".contains(&b))
}

/// DSH exposes a compact JSON pair as its opaque ACP model id. Preserve the exact
/// spelling for model selection. A switch on an existing session may omit the
/// harness, so recognize only DSH's account and API providers in that case.
pub fn is_model_id(model: &str, harness: Option<&str>) -> bool {
    if is_plain_model_id(model) {
        return true;
    }
    if model.len() > MAXIMUM_MODEL_ID_BYTES || harness.is_some_and(|id| id != "deepseek") {
        return false;
    }
    let Some(inner) = model.strip_prefix(r#"[""#).and_then(|s| s.strip_suffix(r#""]"#)) else {
        return false;
    };
    let Some((provider, id)) = inner.split_once(r#"",""#) else {
        return false;
    };
    matches!(provider, "deepseek-account" | "deepseek-official") && is_plain_model_id(id)
}

/// A session/prompt with every `_meta` inside its prompt blocks removed, at
/// any depth, but a top-level block's upload reference ([`prompt_upload_meta`],
/// which the daemon checks belongs to this chat); None when there is none
/// (the frame goes unchanged). The request's own `params._meta` stays
/// (AcpmuxPaneMethods.swift `strippingPromptMeta`).
fn value_has_meta(value: &Value) -> bool {
    match value {
        Value::Object(o) => o.contains_key("_meta") || o.values().any(value_has_meta),
        Value::Array(a) => a.iter().any(value_has_meta),
        _ => false,
    }
}

fn strip_value_meta_in_place(value: &mut Value, stripped: &mut bool, accepts_upload: bool) {
    match value {
        Value::Object(o) => {
            let upload = if accepts_upload { prompt_upload_meta(o) } else { None };
            if o.remove("_meta").is_some() {
                *stripped = true;
            }
            for child in o.values_mut() {
                if child.is_object() || child.is_array() {
                    strip_value_meta_in_place(child, stripped, false);
                }
            }
            if let Some(upload) = upload {
                o.insert("_meta".into(), upload);
            }
        }
        Value::Array(a) => {
            for item in a.iter_mut() {
                strip_value_meta_in_place(item, stripped, false);
            }
        }
        _ => {}
    }
}

/// In-place version of [`stripping_prompt_meta`] avoiding deep clones of large prompt blocks.
pub(crate) fn strip_prompt_meta_in_place(object: &mut Map<String, Value>) {
    if object.get("method").and_then(Value::as_str) != Some("session/prompt") {
        return;
    }
    let Some(prompt) = object
        .get("params")
        .and_then(Value::as_object)
        .and_then(|p| p.get("prompt"))
        .and_then(Value::as_array)
    else {
        return;
    };
    if !prompt.iter().any(value_has_meta) {
        return;
    }
    if let Some(prompt) = object
        .get_mut("params")
        .and_then(Value::as_object_mut)
        .and_then(|p| p.get_mut("prompt"))
        .and_then(Value::as_array_mut)
    {
        let mut stripped = false;
        for block in prompt.iter_mut() {
            strip_value_meta_in_place(block, &mut stripped, true);
        }
    }
}

pub fn stripping_prompt_meta(object: &Map<String, Value>) -> Option<Map<String, Value>> {
    if object.get("method").and_then(Value::as_str) != Some("session/prompt") {
        return None;
    }
    let prompt = object.get("params")?.as_object()?.get("prompt")?.as_array()?;
    if !prompt.iter().any(value_has_meta) {
        return None;
    }
    let mut cloned = object.clone();
    strip_prompt_meta_in_place(&mut cloned);
    Some(cloned)
}

/// The one `_meta` a prompt block keeps (AcpmuxPaneMethods+Uploads.swift
/// `promptUploadMeta`, #25979): an `image` or `resource_link` reference to a
/// finished upload, `_meta.acpmux.upload` with exactly `uploadId` (a UUID)
/// and `fileName` (not empty), and no bytes (`data`, `blob`, `resource`). A
/// `resource_link`'s `uri` is `acpmux-upload:<uploadId>`; an image has none.
/// Rebuilt from those two strings, so nothing else rides along.
pub fn prompt_upload_meta(block: &Map<String, Value>) -> Option<Value> {
    if ["data", "blob", "resource"].iter().any(|k| block.contains_key(*k)) {
        return None;
    }
    let kind = block.get("type").and_then(Value::as_str)?;
    if kind != "image" && kind != "resource_link" {
        return None;
    }
    let upload = block.get("_meta")?.get("acpmux")?.get("upload")?.as_object()?;
    if upload.len() != 2 {
        return None;
    }
    let upload_id = upload.get("uploadId").and_then(Value::as_str).filter(|id| is_uuid(id))?;
    let file_name = upload.get("fileName").and_then(Value::as_str).filter(|n| !n.is_empty())?;
    if kind == "resource_link" {
        let uri = block.get("uri").and_then(Value::as_str)?;
        if uri.strip_prefix("acpmux-upload:") != Some(upload_id) {
            return None;
        }
    } else if block.contains_key("uri") {
        return None;
    }
    Some(serde_json::json!({"acpmux": {"upload": {"uploadId": upload_id, "fileName": file_name}}}))
}

/// Whether `text` is a UUID as Foundation's `UUID(uuidString:)` reads one:
/// 8-4-4-4-12 hex digits (either case) joined by `-`.
fn is_uuid(text: &str) -> bool {
    let b = text.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, &c)| match i {
            8 | 13 | 18 | 23 => c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
}

/// A frame's gesture ticket taken out of `params._meta`.
#[derive(Clone, Debug, PartialEq)]
pub struct TakenTicket {
    /// The frame without the ticket (the daemon never sees it).
    pub object: Map<String, Value>,
    /// The ticket; an empty string when the key held no string; None when
    /// the frame carried no ticket.
    pub ticket: Option<String>,
    /// Whether `_meta` held anything besides the ticket (R1).
    pub other_meta: bool,
    /// Sorted names only, never metadata values.
    pub other_meta_keys: Vec<String>,
}

pub(crate) struct TakenTicketMeta {
    pub ticket: Option<String>,
    pub other_meta: bool,
    pub other_meta_keys: Vec<String>,
}

/// In-place version of [`take_gesture_ticket`] avoiding deep clones of `object` and `params`.
pub(crate) fn take_gesture_ticket_in_place(object: &mut Map<String, Value>) -> TakenTicketMeta {
    let key = &policy().gesture_ticket_key;
    let prompt = object.get("method").and_then(Value::as_str) == Some("session/prompt");
    let Some(params) = object.get_mut("params").and_then(Value::as_object_mut) else {
        return TakenTicketMeta { ticket: None, other_meta: false, other_meta_keys: Vec::new() };
    };
    let Some(meta) = params.get_mut("_meta").and_then(Value::as_object_mut) else {
        return TakenTicketMeta { ticket: None, other_meta: false, other_meta_keys: Vec::new() };
    };
    let Some(value) = meta.remove(key) else {
        return TakenTicketMeta { ticket: None, other_meta: false, other_meta_keys: Vec::new() };
    };
    let mut other_meta_keys: Vec<String> =
        meta.keys().filter(|k| !(prompt && k.as_str() == "acpmux")).cloned().collect();
    other_meta_keys.sort();
    let other_meta = !other_meta_keys.is_empty();
    let empty_meta = meta.is_empty();
    if empty_meta {
        params.remove("_meta");
    }
    TakenTicketMeta {
        ticket: Some(value.as_str().unwrap_or_default().to_owned()),
        other_meta,
        other_meta_keys,
    }
}

pub fn take_gesture_ticket(object: &Map<String, Value>) -> TakenTicket {
    let mut cloned = object.clone();
    let meta = take_gesture_ticket_in_place(&mut cloned);
    TakenTicket {
        object: cloned,
        ticket: meta.ticket,
        other_meta: meta.other_meta,
        other_meta_keys: meta.other_meta_keys,
    }
}

/// What a session/set_mode or session/set_config_option asks for: set_mode is
/// the `mode` option. `value` is None when it is not a string.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RequestedSetting {
    pub session_id: Option<String>,
    pub config_id: String,
    pub value: Option<String>,
}

pub fn requested_setting(object: &Map<String, Value>) -> Option<RequestedSetting> {
    let params = object.get("params")?.as_object()?;
    let text = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
    match object.get("method").and_then(Value::as_str) {
        Some("session/set_mode") => Some(RequestedSetting {
            session_id: text("sessionId"),
            config_id: "mode".into(),
            value: text("modeId"),
        }),
        Some("session/set_config_option") => Some(RequestedSetting {
            session_id: text("sessionId"),
            config_id: text("configId").unwrap_or_default(),
            value: text("value"),
        }),
        _ => None,
    }
}

/// The refusal of a session-scoped frame for a session that is not the
/// pane's (`holds` answers whether the pane started or shows a session).
pub fn session_refusal(
    object: &Map<String, Value>,
    holds: impl Fn(&str) -> bool,
) -> Option<Refused> {
    let p = policy();
    let method = object.get("method").and_then(Value::as_str)?;
    let primary = p.primary_session_params.get(method).map(String::as_str).unwrap_or("sessionId");
    let named =
        object.get("params").and_then(Value::as_object).and_then(|params| params.get(primary));
    let optional = contains(&p.optionally_session_scoped, method);
    // A frame that may name a session and names none is not session-scoped
    // (a JSON null names one that is not a string: refused).
    if optional && named.is_none() {
        return None;
    }
    if !optional && !contains(&p.session_scoped, method) {
        return None;
    }
    let session = named.and_then(Value::as_str);
    // Other params that name a session must name one of the pane's too.
    let params = object.get("params").and_then(Value::as_object);
    let param = |key: &String| params.and_then(|p| p.get(key));
    let others_held = p.scoped_session_params.get(method).is_none_or(|keys| {
        keys.iter().all(|key| param(key).and_then(Value::as_str).is_some_and(&holds))
    });
    // Ones that may name a session: none is fine, a named one (even null) must be the pane's.
    let optional_held = p.optional_scoped_session_params.get(method).is_none_or(|keys| {
        keys.iter().all(|key| param(key).is_none_or(|v| v.as_str().is_some_and(&holds)))
    });
    match session {
        Some(s) if holds(s) && others_held && optional_held => None,
        _ => Some(Refused {
            refusal: Refusal::SessionNotInPane,
            method: Some(method.to_owned()),
            request_id: object.get("id").and_then(raw_id),
            cause: None,
        }),
    }
}
