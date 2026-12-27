//! Exact BEFORE implementation of `ops::call` + FFI JSON pipeline (parity oracle).

use super::before_model::Health;
use crate::ops::OpError;
use crate::{Kind, RepairAction};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};

fn de<T: DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    serde_json::from_value(request.clone()).map_err(|_| OpError::Invalid)
}

fn ms<'de, D: serde::Deserializer<'de>>(d: D) -> Result<u64, D::Error> {
    let value = f64::deserialize(d)?;
    if value.is_finite() && value >= 0.0 {
        Ok(value as u64)
    } else {
        Err(serde::de::Error::custom("not a time"))
    }
}

fn ms_opt<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
    match Option::<f64>::deserialize(d)? {
        Some(value) if value.is_finite() && value >= 0.0 => Ok(Some(value as u64)),
        Some(_) => Err(serde::de::Error::custom("not a time")),
        None => Ok(None),
    }
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Register {
    id: String,
    kind: Kind,
    #[serde(default)]
    label: String,
    #[serde(default, deserialize_with = "ms_opt")]
    now_ms: Option<u64>,
    #[serde(default = "yes")]
    visible: bool,
}

#[derive(Deserialize)]
struct Id {
    id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Beat {
    id: String,
    #[serde(default)]
    rest: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct At {
    #[serde(default)]
    id: String,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Input {
    id: String,
    #[serde(deserialize_with = "ms")]
    sent: u64,
    #[serde(deserialize_with = "ms")]
    handled: u64,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Visibility {
    id: String,
    visible: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    id: String,
    event: String,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
    #[serde(default, deserialize_with = "ms_opt")]
    value: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Size {
    id: String,
    #[serde(deserialize_with = "ms")]
    bytes: u64,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RepairResult {
    id: String,
    action: RepairAction,
    #[serde(default)]
    token: Option<u64>,
    ok: bool,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Pending {
    id: String,
    #[serde(default)]
    label: String,
    #[serde(deserialize_with = "ms")]
    now_ms: u64,
}

pub fn call(health: &mut Health, op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "register" => {
            let r: Register = de(request)?;
            health.register(&r.id, r.kind, &r.label, r.now_ms, r.visible);
        }
        "unregister" => health.unregister(&de::<Id>(request)?.id),
        "beat" => {
            let r: Beat = de(request)?;
            if r.rest { health.rest(&r.id, r.now_ms) } else { health.beat(&r.id, r.now_ms) }
        }
        "input" => {
            let r: Input = de(request)?;
            health.input(&r.id, r.sent, r.handled, r.now_ms);
        }
        "visibility" => {
            let r: Visibility = de(request)?;
            health.visibility(&r.id, r.visible, r.now_ms);
        }
        "event" => {
            let r: Event = de(request)?;
            health.event(&r.id, &r.event, r.now_ms, r.value);
        }
        "size" => {
            let r: Size = de(request)?;
            health.size(&r.id, r.bytes, r.now_ms);
        }
        "tick" => {
            let r: At = de(request)?;
            let actions = health.tick(r.now_ms);
            return Ok(json!({
                "actions": actions,
                "nextTickMs": health.next_tick_ms(),
                "nextTickId": health.next_tick_id(),
            }));
        }
        "repairResult" => {
            let r: RepairResult = de(request)?;
            health.repair_result(&r.id, r.action, r.token, r.ok, r.now_ms);
        }
        "repairNow" => {
            let r: At = de(request)?;
            let actions = health.repair_now(&r.id, r.now_ms);
            return Ok(json!({
                "actions": actions,
                "nextTickMs": health.next_tick_ms(),
                "nextTickId": health.next_tick_id(),
            }));
        }
        "snapshot" => {
            return serde_json::to_value(health.snapshot()).map_err(|_| OpError::Invalid);
        }
        "pending" => {
            let r: Pending = de(request)?;
            health.pending(&r.id, &r.label, r.now_ms);
        }
        "pendingDone" => health.pending_done(&de::<Id>(request)?.id),
        "inject" => return Ok(json!({ "ok": true })),
        _ => return Err(OpError::Unknown),
    }
    Ok(json!({ "nextTickMs": health.next_tick_ms(), "nextTickId": health.next_tick_id() }))
}

pub fn call_json(health: &mut Health, op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    let request = if bytes.is_empty() {
        Value::Object(Map::new())
    } else {
        match serde_json::from_slice::<Value>(bytes) {
            Ok(value @ Value::Object(_)) => value,
            _ => return Err(OpError::Invalid),
        }
    };
    let reply = call(health, op, &request)?;
    serde_json::to_vec(&reply).map_err(|_| OpError::Invalid)
}
