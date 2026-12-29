//! The allowlist step on one page frame (CmuxNextAgentPane
//! `AcpmuxPaneMethods.decide`, `decideFrame`, AcpmuxPaneMethods.swift): size,
//! the duplicate-key check before any parse, JSON-RPC 2.0, only the keys
//! `jsonrpc`, `id`, `method` and `params`, a method, C1 (no `mcpServers` to
//! spawn), `initialize` first and only first, then the allowlist (default
//! deny). It is only the first step: a host runs the full
//! check, [`crate::check::check_frame`].

use crate::data::policy;
use crate::error::Refusal;
use crate::json_keys::{self, Verdict};
use serde_json::{Map, Value};
use std::collections::BTreeSet;
use unicode_normalization::UnicodeNormalization;

/// The allowlist step's answer on one page frame (`AcpmuxPaneMethods.Decision`).
#[derive(Clone, PartialEq)]
pub enum Decision {
    /// Send this text (the first frame with the LocalApp token added when
    /// there is one).
    Send(String),
    /// Refuse it. `request_id` is the JSON-RPC id of a refused request as raw
    /// JSON, so the host can answer it with [`refusal_frame`].
    Refuse { refusal: Refusal, method: Option<String>, request_id: Option<String> },
}

/// Never prints the frame text: the first frame holds the LocalApp token.
impl std::fmt::Debug for Decision {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Decision::Send(text) => write!(f, "Send(<{} bytes>)", text.len()),
            Decision::Refuse { refusal, method, request_id } => f
                .debug_struct("Refuse")
                .field("refusal", refusal)
                .field("method", method)
                .field("request_id", request_id)
                .finish(),
        }
    }
}

/// A refused frame's details (see [`Decision::Refuse`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refused {
    pub refusal: Refusal,
    pub method: Option<String>,
    pub request_id: Option<String>,
    /// A value-free rule cause for an intent refusal, when one is known.
    pub cause: Option<String>,
}

impl From<Refused> for Decision {
    fn from(r: Refused) -> Decision {
        Decision::Refuse { refusal: r.refusal, method: r.method, request_id: r.request_id }
    }
}

/// The only top-level keys a page frame may have (a request or a
/// notification; never `result`, `error` or anything else).
pub const FRAME_KEYS: [&str; 4] = ["jsonrpc", "id", "method", "params"];

/// Whether `set` holds `value` as Swift's `Set<String>` would (canonical
/// equivalence).
pub(crate) fn contains(set: &BTreeSet<String>, value: &str) -> bool {
    if set.contains(value) {
        return true;
    }
    if value.is_ascii() {
        return set.iter().any(|s| !s.is_ascii() && s.nfc().eq(value.chars()));
    }
    let nfc: String = value.nfc().collect();
    set.iter().any(|s| s.nfc().eq(nfc.chars()))
}

/// The allowlist step for `text`, the connection's first frame or a later one,
/// with the LocalApp token put into the first frame, as Swift's `decide`
/// does. `Send` holds the page's own bytes when nothing was added: it is the
/// allowlist's answer, not a frame to relay. A host relays only what
/// [`crate::check::check_frame`] returns.
pub fn allowlist_decision(text: &str, is_first: bool, local_app_token: Option<&str>) -> Decision {
    match allowlist_check(text, is_first) {
        Err(refused) => refused.into(),
        Ok(object) => {
            let Some(token) = local_app_token.filter(|_| is_first) else {
                return Decision::Send(text.to_owned());
            };
            let object = with_local_app_token(object, token);
            match serde_json::to_string(&object) {
                Ok(text) => Decision::Send(text),
                Err(_) => Refused {
                    refusal: Refusal::InvalidFrame,
                    method: object.get("method").and_then(Value::as_str).map(str::to_owned),
                    request_id: object.get("id").and_then(raw_id),
                    cause: None,
                }
                .into(),
            }
        }
    }
}

/// The one parse of a page frame every rule reads: the duplicate check
/// before it, then the allowlist and C1. The parsed frame on success.
pub fn allowlist_check(text: &str, is_first: bool) -> Result<Map<String, Value>, Refused> {
    let p = policy();
    let refuse = |refusal, method: Option<String>, request_id: Option<String>| {
        Err(Refused { refusal, method, request_id, cause: None })
    };
    if text.len() > p.maximum_frame_bytes {
        return refuse(Refusal::FrameTooLarge, None, None);
    }
    match json_keys::verdict(text) {
        Verdict::Clean => {}
        Verdict::Malformed => return refuse(Refusal::InvalidFrame, None, None),
        Verdict::Duplicate => {
            let (method, id) = identity(text);
            return refuse(Refusal::DuplicateKey, method, id);
        }
    }
    let object = match serde_json::from_str::<Value>(text) {
        Ok(Value::Object(o)) if o.get("jsonrpc").and_then(Value::as_str) == Some("2.0") => o,
        _ => return refuse(Refusal::InvalidFrame, None, None),
    };
    let id = object.get("id").and_then(raw_id);
    if object.keys().any(|k| !FRAME_KEYS.contains(&k.as_str())) {
        let method = object.get("method").and_then(Value::as_str).map(str::to_owned);
        return refuse(Refusal::InvalidFrame, method, id);
    }
    let Some(method) = object.get("method").and_then(Value::as_str) else {
        return refuse(Refusal::MethodRefused, None, None);
    };
    if object.get("params").is_some_and(carries_servers) {
        return refuse(Refusal::McpServersRefused, Some(method.to_owned()), id);
    }
    if is_first {
        if method != p.initialize || id.is_none() {
            return refuse(Refusal::FirstFrameNotInitialize, Some(method.to_owned()), id);
        }
        return Ok(object);
    }
    let allowed = if id.is_none() {
        contains(&p.notifications, method)
    } else {
        contains(&p.requests, method)
    };
    if allowed { Ok(object) } else { refuse(Refusal::MethodRefused, Some(method.to_owned()), id) }
}

/// The first frame with the LocalApp token in `params._meta.acpmux` (the
/// host's own key; the page never sees it). A `personKey` the page put there
/// is removed: the key never crosses the socket, the host proves it after
/// this frame (AcpmuxPaneMethods.swift `withLocalAppToken`, cx-fcaq).
pub fn with_local_app_token(mut object: Map<String, Value>, token: &str) -> Map<String, Value> {
    let mut params = object.remove("params").and_then(into_object).unwrap_or_default();
    let mut meta = params.remove("_meta").and_then(into_object).unwrap_or_default();
    let mut acpmux = meta.remove("acpmux").and_then(into_object).unwrap_or_default();
    acpmux.insert("localAppToken".into(), Value::String(token.into()));
    acpmux.remove("personKey");
    meta.insert("acpmux".into(), Value::Object(acpmux));
    params.insert("_meta".into(), Value::Object(meta));
    object.insert("params".into(), Value::Object(params));
    object
}

pub(crate) fn into_object(v: Value) -> Option<Map<String, Value>> {
    match v {
        Value::Object(o) => Some(o),
        _ => None,
    }
}

/// What a host adds to a refusal it words itself (Swift `AcpmuxPaneMethods
/// .refusal`'s `detail` and `reason`; the page reads `error.data.detail` and
/// `error.data.reason`). Today only a refused Enable harness has them.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RefusalNote<'a> {
    /// acpmux's own reason, for the page to show: an empty one is left out, a
    /// long one is cut to [`MAXIMUM_REFUSAL_DETAIL`] characters.
    pub detail: Option<&'a str>,
    /// Why, as a code the page words.
    pub reason: Option<&'a str>,
}

/// The most characters of a refusal's `detail` that reach the page (Unicode
/// scalars here; the Swift host counted Characters, so a detail with
/// combining marks is cut no later than there).
pub const MAXIMUM_REFUSAL_DETAIL: usize = 1000;

/// The error frame that answers a refused request, as the daemon answers an
/// unknown one. `root_requested`: the host offered to add the refused folder
/// as a root.
pub fn refusal_frame(
    request_id: &str,
    refusal: Refusal,
    method: Option<&str>,
    root_requested: bool,
) -> String {
    refusal_frame_noted(request_id, refusal, method, root_requested, RefusalNote::default())
}

/// [`refusal_frame`] with the host's `detail` and `reason` in `error.data`.
pub fn refusal_frame_noted(
    request_id: &str,
    refusal: Refusal,
    method: Option<&str>,
    root_requested: bool,
    note: RefusalNote<'_>,
) -> String {
    // Field order matches alphabetical `serde_json::Map` (`BTreeMap`) serialization.
    #[derive(serde::Serialize)]
    struct RefusalData<'a> {
        code: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        detail: Option<&'a str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        method: Option<&'a str>,
        origin: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        reason: Option<&'a str>,
        #[serde(rename = "rootRequested", skip_serializing_if = "Option::is_none")]
        root_requested: Option<bool>,
    }
    #[derive(serde::Serialize)]
    struct RefusalBody<'a> {
        code: i32,
        data: RefusalData<'a>,
        message: &'static str,
    }

    let detail = note.detail.filter(|detail| !detail.is_empty()).map(|detail| {
        detail
            .char_indices()
            .nth(MAXIMUM_REFUSAL_DETAIL)
            .and_then(|(idx, _)| detail.get(..idx))
            .unwrap_or(detail)
    });
    let body = RefusalBody {
        code: -32601,
        data: RefusalData {
            code: refusal.code(),
            detail,
            method,
            origin: "native",
            reason: note.reason,
            root_requested: root_requested.then_some(true),
        },
        message: "Refused by the cmux host",
    };
    let cap = 128usize
        .saturating_add(request_id.len())
        .saturating_add(method.map_or(0, str::len))
        .saturating_add(detail.map_or(0, str::len))
        .saturating_add(note.reason.map_or(0, str::len));
    let mut out = Vec::with_capacity(cap);
    out.extend_from_slice(br#"{"jsonrpc":"2.0","id":"#);
    out.extend_from_slice(request_id.as_bytes());
    out.extend_from_slice(br#","error":"#);
    let _ = serde_json::to_writer(&mut out, &body);
    out.push(b'}');
    String::from_utf8(out).unwrap_or_default()
}

/// A frame's method and raw id, for a refusal. Of two equal top-level keys
/// the first counts, as Foundation's `JSONSerialization` keeps it
/// (AcpmuxPaneMethods.swift `identity`); serde_json's map would keep the last.
pub(crate) fn identity(text: &str) -> (Option<String>, Option<String>) {
    enum Field {
        Method,
        Id,
        Other,
    }
    impl<'de> serde::Deserialize<'de> for Field {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct FieldVisit;
            impl serde::de::Visitor<'_> for FieldVisit {
                type Value = Field;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("a JSON object key")
                }
                fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Field, E> {
                    Ok(match v {
                        "method" => Field::Method,
                        "id" => Field::Id,
                        _ => Field::Other,
                    })
                }
            }
            d.deserialize_identifier(FieldVisit)
        }
    }
    struct First(Option<Value>, Option<Value>);
    impl<'de> serde::Deserialize<'de> for First {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct Visit;
            impl<'de> serde::de::Visitor<'de> for Visit {
                type Value = First;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("a JSON object")
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut map: A,
                ) -> Result<First, A::Error> {
                    let mut first = First(None, None);
                    while let Some(key) = map.next_key::<Field>()? {
                        let slot = match key {
                            Field::Method => &mut first.0,
                            Field::Id => &mut first.1,
                            Field::Other => {
                                map.next_value::<serde::de::IgnoredAny>()?;
                                continue;
                            }
                        };
                        if slot.is_some() {
                            map.next_value::<serde::de::IgnoredAny>()?;
                        } else {
                            *slot = Some(map.next_value::<Value>()?);
                        }
                    }
                    Ok(first)
                }
            }
            d.deserialize_map(Visit)
        }
    }
    match serde_json::from_str::<First>(text) {
        Ok(First(method, id)) => (
            method.as_ref().and_then(Value::as_str).map(str::to_owned),
            id.as_ref().and_then(raw_id),
        ),
        _ => (None, None),
    }
}

/// Whether `value` holds a non-empty `mcpServers` (or one that is not a
/// list) at any depth.
pub fn carries_servers(value: &Value) -> bool {
    let key = &policy().servers_key;
    match value {
        Value::Object(o) => o.iter().any(|(k, inner)| {
            if k == key {
                !matches!(inner, Value::Array(a) if a.is_empty())
            } else {
                carries_servers(inner)
            }
        }),
        Value::Array(a) => a.iter().any(carries_servers),
        _ => false,
    }
}

/// A JSON-RPC id (number or string) as raw JSON, written as Foundation
/// writes it (`NSNumber.stringValue`; a string with `/` escaped).
pub fn raw_id(value: &Value) -> Option<String> {
    match value {
        Value::Number(n) => Some(match (n.as_i64(), n.as_u64(), n.as_f64()) {
            (Some(i), _, _) => i.to_string(),
            (_, Some(u), _) => u.to_string(),
            (_, _, Some(f)) if f.fract() == 0.0 && f.abs() < 1e15 => {
                crate::canonical::f64_trunc_to_i64(f)
                    .map_or_else(|| f.to_string(), |i| i.to_string())
            }
            (_, _, Some(f)) => f.to_string(),
            _ => n.to_string(),
        }),
        Value::String(s) => serde_json::to_string(s).ok().map(|encoded| {
            if encoded.contains('/') { encoded.replace('/', "\\/") } else { encoded }
        }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{MAXIMUM_REFUSAL_DETAIL, RefusalNote, identity, refusal_frame_noted};
    use crate::error::Refusal;

    #[test]
    fn identity_keeps_first_key_and_handles_escaped_and_unknown_keys() {
        let frame = r#"{"jsonrpc":"2.0","extra":{"a":1},"\u006dethod":"first","method":"second","id":7,"id":9}"#;
        assert_eq!(identity(frame), (Some("first".into()), Some("7".into())));
    }

    #[test]
    fn refusal_frame_noted_preserves_key_order_and_truncates_utf8_detail() {
        let long_detail = "é".repeat(MAXIMUM_REFUSAL_DETAIL + 5);
        let frame = refusal_frame_noted(
            "42",
            Refusal::MethodRefused,
            Some("session/new"),
            true,
            RefusalNote { detail: Some(&long_detail), reason: Some("policy") },
        );
        let expected_detail = "é".repeat(MAXIMUM_REFUSAL_DETAIL);
        let expected = format!(
            r#"{{"jsonrpc":"2.0","id":42,"error":{{"code":-32601,"data":{{"code":"{}","detail":"{expected_detail}","method":"session/new","origin":"native","reason":"policy","rootRequested":true}},"message":"Refused by the cmux host"}}}}"#,
            Refusal::MethodRefused.code()
        );
        assert_eq!(frame, expected);
    }
}
