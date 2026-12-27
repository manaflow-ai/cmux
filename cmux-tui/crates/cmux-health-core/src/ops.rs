//! The one JSON entry point: `call(health, op, request) -> reply`, the
//! contract's op table. Field names are camelCase; times are ms on the
//! host's one monotonic clock (`nowMs`).
//!
//! | op | request | reply |
//! |----|---------|-------|
//! | `register` | `{id, kind, label, nowMs?, visible?}` | `{nextTickMs}` |
//! | `unregister` | `{id}` | `{nextTickMs}` |
//! | `beat` | `{id, rest?, nowMs}` (`rest: true`: a page at rest, untimed until it beats again) | `{nextTickMs}` |
//! | `input` | `{id, sent, handled, nowMs}` | `{nextTickMs}` |
//! | `visibility` | `{id, visible, nowMs}` | `{nextTickMs}` |
//! | `event` | `{id, event, nowMs, pid?, value?}` | `{nextTickMs}` |
//! | `size` | `{id, bytes, nowMs}` | `{nextTickMs}` |
//! | `tick` | `{nowMs}` | `{actions, nextTickMs}` |
//! | `repairResult` | `{id, action, token?, ok, nowMs}` | `{nextTickMs}` |
//! | `repairNow` | `{id, nowMs}` | `{actions, nextTickMs}` |
//! | `snapshot` | `{}` | the snapshot |
//! | `pending` | `{id, label, nowMs}` | `{nextTickMs}` |
//! | `pendingDone` | `{id, ok, nowMs}` | `{nextTickMs}` |
//! | `inject` | `{id, fault}` | `{ok: true}` (the host makes the hang) |
//!
//! Every op that changes the model answers `nextTickMs`, so the host re-arms
//! its one timer after any call (a `crashed` event or a show arms a deadline
//! too); `null` means no timer. An op on an unknown id changes nothing (a
//! beat racing an unregister).

use crate::model::Health;
use crate::{Kind, RepairAction};

mod fast_json;
use fast_json::{
    fast_beat, fast_event, fast_input, fast_size, fast_tick, fast_visibility,
    write_actions_reply_json, write_next_tick_json,
};
pub(crate) use fast_json::{push_json_str, push_u64_bytes};
use serde::Deserialize;
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

#[inline]
fn f64_to_ms(value: f64) -> Option<u64> {
    if value.is_finite() && value >= 0.0 { Some(value as u64) } else { None }
}

struct MsVisitor;

impl Visitor<'_> for MsVisitor {
    type Value = u64;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a non-negative finite number")
    }

    #[inline]
    fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<u64, E> {
        const MAX_SAFE_INT: u64 = 9_007_199_254_740_992;
        if v <= MAX_SAFE_INT {
            Ok(v)
        } else {
            f64_to_ms(v as f64).ok_or_else(|| E::custom("not a time"))
        }
    }

    #[inline]
    fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<u64, E> {
        if v >= 0 {
            let u = u64::try_from(v).unwrap_or(0);
            self.visit_u64(u)
        } else {
            Err(E::custom("not a time"))
        }
    }

    #[inline]
    fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<u64, E> {
        f64_to_ms(v).ok_or_else(|| E::custom("not a time"))
    }
}

/// A time or counter: JavaScript may send `12.0`.
fn ms<'de, D: serde::Deserializer<'de>>(d: D) -> Result<u64, D::Error> {
    d.deserialize_any(MsVisitor)
}

struct MsOptVisitor;

impl<'de> Visitor<'de> for MsOptVisitor {
    type Value = Option<u64>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("null or a non-negative finite number")
    }

    #[inline]
    fn visit_none<E: serde::de::Error>(self) -> Result<Option<u64>, E> {
        Ok(None)
    }

    #[inline]
    fn visit_unit<E: serde::de::Error>(self) -> Result<Option<u64>, E> {
        Ok(None)
    }

    #[inline]
    fn visit_some<D: serde::Deserializer<'de>>(self, d: D) -> Result<Option<u64>, D::Error> {
        d.deserialize_any(MsVisitor).map(Some)
    }
}

/// An optional time or value: missing or `null` is none.
fn ms_opt<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
    d.deserialize_option(MsOptVisitor)
}

fn yes() -> bool {
    true
}

/// Validates that a JSON slice is a JSON object without allocating a DOM tree.
struct JsonObjectGuard;

impl<'de> Deserialize<'de> for JsonObjectGuard {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct ObjVisitor;
        impl<'de> Visitor<'de> for ObjVisitor {
            type Value = JsonObjectGuard;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(JsonObjectGuard)
            }
        }
        d.deserialize_map(ObjVisitor)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    kind: Kind,
    #[serde(default, borrow)]
    label: Cow<'a, str>,
    #[serde(default, deserialize_with = "ms_opt")]
    now_ms: Option<u64>,
    #[serde(default = "yes")]
    visible: bool,
}

#[derive(Deserialize)]
struct IdReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
}

/// `beat`: the part answered; `rest: true` (a page) also says it beats no more until something
/// happens in it ([`crate::model::Health::rest`]).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BeatReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    #[serde(default)]
    rest: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AtReq<'a> {
    #[serde(default, borrow)]
    id: Cow<'a, str>,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InputReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    #[serde(deserialize_with = "ms")]
    sent: u64,
    #[serde(deserialize_with = "ms")]
    handled: u64,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VisibilityReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    visible: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EventReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    #[serde(borrow)]
    event: Cow<'a, str>,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
    // `pid` is accepted and not read: the model keys the daemon by its one
    // id, and `started` / `ready` order is what the loop rule needs.
    #[serde(default, deserialize_with = "ms_opt")]
    value: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SizeReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    #[serde(deserialize_with = "ms")]
    bytes: u64,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RepairResultReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    action: RepairAction,
    #[serde(default)]
    token: Option<u64>,
    ok: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PendingReq<'a> {
    #[serde(borrow)]
    id: Cow<'a, str>,
    #[serde(default, borrow)]
    label: Cow<'a, str>,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

// --- Zero-clone borrowed extraction helpers for `&serde_json::Value` ---

#[inline]
fn obj(request: &Value) -> Result<&Map<String, Value>, OpError> {
    request.as_object().ok_or(OpError::Invalid)
}

#[inline]
fn req_str<'a>(m: &'a Map<String, Value>, key: &str) -> Result<&'a str, OpError> {
    m.get(key).and_then(Value::as_str).ok_or(OpError::Invalid)
}

#[inline]
fn opt_str_default<'a>(m: &'a Map<String, Value>, key: &str) -> Result<&'a str, OpError> {
    match m.get(key) {
        None => Ok(""),
        Some(Value::String(s)) => Ok(s.as_str()),
        Some(_) => Err(OpError::Invalid),
    }
}

#[inline]
fn req_bool(m: &Map<String, Value>, key: &str) -> Result<bool, OpError> {
    m.get(key).and_then(Value::as_bool).ok_or(OpError::Invalid)
}

#[inline]
fn opt_bool_default(m: &Map<String, Value>, key: &str, default: bool) -> Result<bool, OpError> {
    match m.get(key) {
        None => Ok(default),
        Some(Value::Bool(b)) => Ok(*b),
        Some(_) => Err(OpError::Invalid),
    }
}

#[inline]
fn req_ms(m: &Map<String, Value>, key: &str) -> Result<u64, OpError> {
    m.get(key).and_then(Value::as_f64).and_then(f64_to_ms).ok_or(OpError::Invalid)
}

#[inline]
fn opt_ms(m: &Map<String, Value>, key: &str) -> Result<Option<u64>, OpError> {
    match m.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_f64().and_then(f64_to_ms).map(Some).ok_or(OpError::Invalid),
    }
}

#[inline]
fn opt_u64(m: &Map<String, Value>, key: &str) -> Result<Option<u64>, OpError> {
    match m.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_u64().map(Some).ok_or(OpError::Invalid),
    }
}

#[inline]
fn req_kind(m: &Map<String, Value>, key: &str) -> Result<Kind, OpError> {
    match req_str(m, key)? {
        "page" => Ok(Kind::Page),
        "renderer" => Ok(Kind::Renderer),
        "sessionDaemon" => Ok(Kind::SessionDaemon),
        "acpmux" => Ok(Kind::Acpmux),
        "pageHost" => Ok(Kind::PageHost),
        "roster" => Ok(Kind::Roster),
        _ => Err(OpError::Invalid),
    }
}

#[inline]
fn req_repair_action(m: &Map<String, Value>, key: &str) -> Result<RepairAction, OpError> {
    match req_str(m, key)? {
        "probePage" => Ok(RepairAction::ProbePage),
        "reloadPage" => Ok(RepairAction::ReloadPage),
        "restartRenderer" => Ok(RepairAction::RestartRenderer),
        "reconnect" => Ok(RepairAction::Reconnect),
        "restartConnection" => Ok(RepairAction::RestartConnection),
        "restartPageHost" => Ok(RepairAction::RestartPageHost),
        "holdReplace" => Ok(RepairAction::HoldReplace),
        "none" => Ok(RepairAction::None),
        _ => Err(OpError::Invalid),
    }
}

#[inline]
fn next_tick_value(health: &Health) -> Value {
    let (next_ms, next_id) = health.next_tick_pair();
    let mut map = Map::new();
    map.insert(
        "nextTickId".to_owned(),
        match next_id {
            Some(id) => Value::String(id.to_owned()),
            None => Value::Null,
        },
    );
    map.insert(
        "nextTickMs".to_owned(),
        match next_ms {
            Some(ms) => Value::from(ms),
            None => Value::Null,
        },
    );
    Value::Object(map)
}

/// Runs one op on `health` without cloning `request`.
pub fn call(health: &mut Health, op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "register" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let kind = req_kind(m, "kind")?;
            let label = opt_str_default(m, "label")?;
            let now_ms = opt_ms(m, "nowMs")?;
            let visible = opt_bool_default(m, "visible", true)?;
            health.register(id, kind, label, now_ms, visible);
        }
        "unregister" => {
            let m = obj(request)?;
            health.unregister(req_str(m, "id")?);
        }
        "beat" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let rest = opt_bool_default(m, "rest", false)?;
            let now_ms = req_ms(m, "nowMs")?;
            if rest {
                health.rest(id, now_ms);
            } else {
                health.beat(id, now_ms);
            }
        }
        "input" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let sent = req_ms(m, "sent")?;
            let handled = req_ms(m, "handled")?;
            let now_ms = req_ms(m, "nowMs")?;
            health.input(id, sent, handled, now_ms);
        }
        "visibility" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let visible = req_bool(m, "visible")?;
            let now_ms = req_ms(m, "nowMs")?;
            health.visibility(id, visible, now_ms);
        }
        "event" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let event = req_str(m, "event")?;
            let now_ms = req_ms(m, "nowMs")?;
            let value = opt_ms(m, "value")?;
            health.event(id, event, now_ms, value);
        }
        "size" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let bytes = req_ms(m, "bytes")?;
            let now_ms = req_ms(m, "nowMs")?;
            health.size(id, bytes, now_ms);
        }
        "tick" => {
            let m = obj(request)?;
            let _ = opt_str_default(m, "id")?;
            let now_ms = req_ms(m, "nowMs")?;
            let actions = health.tick(now_ms);
            let (next_ms, next_id) = health.next_tick_pair();
            return Ok(json!({
                "actions": actions,
                "nextTickMs": next_ms,
                "nextTickId": next_id,
            }));
        }
        "repairResult" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let action = req_repair_action(m, "action")?;
            let token = opt_u64(m, "token")?;
            let ok = req_bool(m, "ok")?;
            let now_ms = req_ms(m, "nowMs")?;
            health.repair_result(id, action, token, ok, now_ms);
        }
        "repairNow" => {
            let m = obj(request)?;
            let id = opt_str_default(m, "id")?;
            let now_ms = req_ms(m, "nowMs")?;
            let actions = health.repair_now(id, now_ms);
            let (next_ms, next_id) = health.next_tick_pair();
            return Ok(json!({
                "actions": actions,
                "nextTickMs": next_ms,
                "nextTickId": next_id,
            }));
        }
        "snapshot" => {
            return serde_json::to_value(health.snapshot()).map_err(|_| OpError::Invalid);
        }
        "pending" => {
            let m = obj(request)?;
            let id = req_str(m, "id")?;
            let label = opt_str_default(m, "label")?;
            let now_ms = req_ms(m, "nowMs")?;
            health.pending(id, label, now_ms);
        }
        "pendingDone" => {
            let m = obj(request)?;
            health.pending_done(req_str(m, "id")?);
        }
        // Debug only: the host hangs the part for real; nothing to record.
        "inject" => return Ok(json!({ "ok": true })),
        _ => return Err(OpError::Unknown),
    }
    Ok(next_tick_value(health))
}

#[inline]
fn de_slice<'de, T: Deserialize<'de>>(bytes: &'de [u8]) -> Result<T, OpError> {
    if bytes.is_empty() {
        return Err(OpError::Invalid);
    }
    serde_json::from_slice(bytes).map_err(|_| OpError::Invalid)
}

#[inline]
fn validate_object_or_empty(bytes: &[u8]) -> Result<(), OpError> {
    if bytes.is_empty() || bytes == b"{}" {
        return Ok(());
    }
    serde_json::from_slice::<JsonObjectGuard>(bytes).map(|_| ()).map_err(|_| OpError::Invalid)
}

/// Zero-DOM direct JSON bytes entry point used by the C ABI (`ffi::cmux_health_call`).
/// Produces byte-for-byte identical JSON and error codes to parsing `bytes` as a JSON
/// object `Value`, calling [`call`], and serializing the resulting `Value`.
pub(crate) fn call_json(health: &mut Health, op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    match op {
        "beat" => {
            if let Some((id, rest, now_ms)) = fast_beat(bytes) {
                if rest {
                    health.rest(id, now_ms);
                } else {
                    health.beat(id, now_ms);
                }
            } else {
                let r: BeatReq<'_> = de_slice(bytes)?;
                if r.rest {
                    health.rest(&r.id, r.now_ms);
                } else {
                    health.beat(&r.id, r.now_ms);
                }
            }
        }
        "input" => {
            if let Some((id, sent, handled, now_ms)) = fast_input(bytes) {
                health.input(id, sent, handled, now_ms);
            } else {
                let r: InputReq<'_> = de_slice(bytes)?;
                health.input(&r.id, r.sent, r.handled, r.now_ms);
            }
        }
        "visibility" => {
            if let Some((id, visible, now_ms)) = fast_visibility(bytes) {
                health.visibility(id, visible, now_ms);
            } else {
                let r: VisibilityReq<'_> = de_slice(bytes)?;
                health.visibility(&r.id, r.visible, r.now_ms);
            }
        }
        "event" => {
            if let Some((id, event, now_ms, value)) = fast_event(bytes) {
                health.event(id, event, now_ms, value);
            } else {
                let r: EventReq<'_> = de_slice(bytes)?;
                health.event(&r.id, &r.event, r.now_ms, r.value);
            }
        }
        "size" => {
            if let Some((id, sz, now_ms)) = fast_size(bytes) {
                health.size(id, sz, now_ms);
            } else {
                let r: SizeReq<'_> = de_slice(bytes)?;
                health.size(&r.id, r.bytes, r.now_ms);
            }
        }
        "tick" => {
            let now_ms = match fast_tick(bytes) {
                Some(ms) => ms,
                None => de_slice::<AtReq<'_>>(bytes)?.now_ms,
            };
            let actions = health.tick(now_ms);
            return write_actions_reply_json(health, &actions);
        }
        "register" => {
            let r: RegisterReq<'_> = de_slice(bytes)?;
            health.register(&r.id, r.kind, &r.label, r.now_ms, r.visible);
        }
        "unregister" => {
            let r: IdReq<'_> = de_slice(bytes)?;
            health.unregister(&r.id);
        }
        "repairResult" => {
            let r: RepairResultReq<'_> = de_slice(bytes)?;
            health.repair_result(&r.id, r.action, r.token, r.ok, r.now_ms);
        }
        "repairNow" => {
            let r: AtReq<'_> = de_slice(bytes)?;
            let actions = health.repair_now(&r.id, r.now_ms);
            return write_actions_reply_json(health, &actions);
        }
        "snapshot" => {
            validate_object_or_empty(bytes)?;
            return health.write_snapshot_json();
        }
        "pending" => {
            let r: PendingReq<'_> = de_slice(bytes)?;
            health.pending(&r.id, &r.label, r.now_ms);
        }
        "pendingDone" => {
            let r: IdReq<'_> = de_slice(bytes)?;
            health.pending_done(&r.id);
        }
        "inject" => {
            validate_object_or_empty(bytes)?;
            return Ok(b"{\"ok\":true}".to_vec());
        }
        _ => {
            validate_object_or_empty(bytes)?;
            return Err(OpError::Unknown);
        }
    }
    write_next_tick_json(health)
}
