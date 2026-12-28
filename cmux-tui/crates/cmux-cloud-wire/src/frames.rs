//! Socket frames of the `cmux.wire/1` ownership protocol
//! (backend/packages/ownership/src/types.ts; spec sync-and-transport.md
//! section 3). Every owner speaks them: the Durable Objects on
//! `/v1/wire/*`, and later the daemon's host-homed streams through `HostDO`
//! (plans/cmux-next/object-sync DESIGN.md section 6).
//!
//! Values the mirror never interprets (op params, head state, row values,
//! the actor) stay [`Value`], so a newer owner's fields pass through.

use crate::Origin;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// One row of a row-backed owner: a message, an inbox order key.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StoredRow {
    pub key: String,
    /// Order within the table (for example the message seq); null when unordered.
    pub n: Option<i64>,
    #[serde(default)]
    pub row: Value,
}

/// One committed row change of an op (`RowWrite`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
pub enum RowWrite {
    Upsert {
        table: String,
        key: String,
        #[serde(default)]
        n: Option<i64>,
        row: Value,
    },
    Delete {
        table: String,
        key: String,
    },
    /// A write kind this build does not know: a mirror that keeps rows
    /// resyncs from a snapshot; a relay (no rows) skips it and counts it.
    #[serde(other)]
    Unknown,
}

/// What a row-mode event changed: the new head state and the row writes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Effects {
    #[serde(default)]
    pub state: Value,
    pub writes: Vec<RowWrite>,
}

/// Owner to subscribers: one committed event.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EventFrame {
    pub stream: String,
    pub seq: u64,
    pub tx: String,
    pub op: String,
    #[serde(default)]
    pub params: Value,
    #[serde(default)]
    pub actor: Value,
    /// Kept verbatim: a newer owner's origin value must not fail the frame.
    #[serde(default)]
    pub origin: Value,
    #[serde(default)]
    pub at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effects: Option<Effects>,
    /// Every other field (`t`, fields of a newer owner), so a relay passes
    /// the frame on unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

/// The last frame of every request: the write barrier.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SettledFrame {
    pub tx: String,
    pub idempotency_key: String,
    pub stream: String,
    /// Seq of the request's last event, 0 when it caused none.
    pub sequence: u64,
    pub ok: bool,
}

/// A key the owner already decided, carried by a snapshot.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DecidedKey {
    pub idempotency_key: String,
    pub ok: bool,
    pub sequence: u64,
}

/// Rows a snapshot carries: the newest rows of the owner's snapshot table.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SnapshotRows {
    pub table: String,
    pub rows: Vec<StoredRow>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SnapshotFrame {
    pub stream: String,
    pub seq: u64,
    #[serde(default)]
    pub state: Value,
    #[serde(default)]
    pub decided: Vec<DecidedKey>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rows: Option<SnapshotRows>,
    /// Every other field (`t`, the conversation's `threads` root stats,
    /// fields of a newer owner), so a relay passes the frame on unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

// MARK: direct JSON object extraction for `OwnerFrame::from_value`
//
// `EventFrame` and `SnapshotFrame` carry `#[serde(flatten)]` extra maps and
// `RowWrite` carries `#[serde(tag = "op")]`, which make `serde_json::from_value`
// buffer the whole `Value::Object` tree through `serde::__private::de::Content`.
// Taking known fields straight out of `Map<String, Value>` moves `state`,
// `params`, `row`, and `extra` without copying.

fn take_string<E: serde::de::Error>(
    map: &mut Map<String, Value>,
    field: &'static str,
) -> Result<String, E> {
    match map.remove(field) {
        Some(Value::String(s)) => Ok(s),
        Some(_) => Err(E::custom(format_args!("invalid type for `{field}`, expected string"))),
        None => Err(E::missing_field(field)),
    }
}

fn take_u64<E: serde::de::Error>(
    map: &mut Map<String, Value>,
    field: &'static str,
) -> Result<u64, E> {
    match map.remove(field) {
        Some(Value::Number(n)) => n
            .as_u64()
            .ok_or_else(|| E::custom(format_args!("invalid value for `{field}`, expected u64"))),
        Some(_) => Err(E::custom(format_args!("invalid type for `{field}`, expected u64"))),
        None => Err(E::missing_field(field)),
    }
}

fn take_bool<E: serde::de::Error>(
    map: &mut Map<String, Value>,
    field: &'static str,
) -> Result<bool, E> {
    match map.remove(field) {
        Some(Value::Bool(b)) => Ok(b),
        Some(_) => Err(E::custom(format_args!("invalid type for `{field}`, expected bool"))),
        None => Err(E::missing_field(field)),
    }
}

fn take_opt_i64<E: serde::de::Error>(
    map: &mut Map<String, Value>,
    field: &'static str,
) -> Result<Option<i64>, E> {
    match map.remove(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => n
            .as_i64()
            .map(Some)
            .ok_or_else(|| E::custom(format_args!("invalid value for `{field}`, expected i64"))),
        Some(_) => Err(E::custom(format_args!("invalid type for `{field}`, expected i64"))),
    }
}

fn take_default_i64<E: serde::de::Error>(
    map: &mut Map<String, Value>,
    field: &'static str,
) -> Result<i64, E> {
    match map.remove(field) {
        None => Ok(0),
        Some(Value::Number(n)) => n
            .as_i64()
            .ok_or_else(|| E::custom(format_args!("invalid value for `{field}`, expected i64"))),
        Some(_) => Err(E::custom(format_args!("invalid type for `{field}`, expected i64"))),
    }
}

impl StoredRow {
    fn from_value<E: serde::de::Error>(value: Value) -> Result<Self, E> {
        let Value::Object(mut map) = value else {
            return Err(E::custom("invalid type for stored row, expected object"));
        };
        let key = take_string(&mut map, "key")?;
        let n = take_opt_i64(&mut map, "n")?;
        let row = map.remove("row").unwrap_or(Value::Null);
        Ok(Self { key, n, row })
    }
}

impl RowWrite {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let op = match map.remove("op") {
            Some(Value::String(s)) => s,
            Some(_) => return Err(E::custom("invalid type for `op`, expected string")),
            None => return Err(E::missing_field("op")),
        };
        match op.as_str() {
            "upsert" => {
                let table = take_string(&mut map, "table")?;
                let key = take_string(&mut map, "key")?;
                let n = take_opt_i64(&mut map, "n")?;
                let row = map.remove("row").ok_or_else(|| E::missing_field("row"))?;
                Ok(Self::Upsert { table, key, n, row })
            }
            "delete" => {
                let table = take_string(&mut map, "table")?;
                let key = take_string(&mut map, "key")?;
                Ok(Self::Delete { table, key })
            }
            _ => Ok(Self::Unknown),
        }
    }

    fn from_value<E: serde::de::Error>(value: Value) -> Result<Self, E> {
        let Value::Object(map) = value else {
            return Err(E::custom("invalid type for row write, expected object"));
        };
        Self::from_object(map)
    }
}

impl Effects {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let state = map.remove("state").unwrap_or(Value::Null);
        let writes = match map.remove("writes") {
            Some(Value::Array(items)) => {
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    out.push(RowWrite::from_value(item)?);
                }
                out
            }
            Some(_) => return Err(E::custom("invalid type for `writes`, expected sequence")),
            None => return Err(E::missing_field("writes")),
        };
        Ok(Self { state, writes })
    }
}

impl DecidedKey {
    fn from_value<E: serde::de::Error>(value: Value) -> Result<Self, E> {
        let Value::Object(mut map) = value else {
            return Err(E::custom("invalid type for decided key, expected object"));
        };
        let idempotency_key = take_string(&mut map, "idempotency_key")?;
        let ok = take_bool(&mut map, "ok")?;
        let sequence = take_u64(&mut map, "sequence")?;
        Ok(Self { idempotency_key, ok, sequence })
    }
}

impl SnapshotRows {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let table = take_string(&mut map, "table")?;
        let rows = match map.remove("rows") {
            Some(Value::Array(items)) => {
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    out.push(StoredRow::from_value(item)?);
                }
                out
            }
            Some(_) => return Err(E::custom("invalid type for `rows`, expected sequence")),
            None => return Err(E::missing_field("rows")),
        };
        Ok(Self { table, rows })
    }
}

impl SettledFrame {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let tx = take_string(&mut map, "tx")?;
        let idempotency_key = take_string(&mut map, "idempotency_key")?;
        let stream = take_string(&mut map, "stream")?;
        let sequence = take_u64(&mut map, "sequence")?;
        let ok = take_bool(&mut map, "ok")?;
        Ok(Self { tx, idempotency_key, stream, sequence, ok })
    }
}

impl EventFrame {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let stream = take_string(&mut map, "stream")?;
        let seq = take_u64(&mut map, "seq")?;
        let tx = take_string(&mut map, "tx")?;
        let op = take_string(&mut map, "op")?;
        let params = map.remove("params").unwrap_or(Value::Null);
        let actor = map.remove("actor").unwrap_or(Value::Null);
        let origin = map.remove("origin").unwrap_or(Value::Null);
        let at = take_default_i64(&mut map, "at")?;
        let effects = match map.remove("effects") {
            None | Some(Value::Null) => None,
            Some(Value::Object(obj)) => Some(Effects::from_object(obj)?),
            Some(_) => return Err(E::custom("invalid type for `effects`, expected object")),
        };
        Ok(Self { stream, seq, tx, op, params, actor, origin, at, effects, extra: map })
    }
}

impl SnapshotFrame {
    fn from_object<E: serde::de::Error>(mut map: Map<String, Value>) -> Result<Self, E> {
        let stream = take_string(&mut map, "stream")?;
        let seq = take_u64(&mut map, "seq")?;
        let state = map.remove("state").unwrap_or(Value::Null);
        let decided = match map.remove("decided") {
            None => Vec::new(),
            Some(Value::Array(items)) => {
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    out.push(DecidedKey::from_value(item)?);
                }
                out
            }
            Some(_) => return Err(E::custom("invalid type for `decided`, expected sequence")),
        };
        let rows = match map.remove("rows") {
            None | Some(Value::Null) => None,
            Some(Value::Object(obj)) => Some(SnapshotRows::from_object(obj)?),
            Some(_) => return Err(E::custom("invalid type for `rows`, expected object")),
        };
        Ok(Self { stream, seq, state, decided, rows, extra: map })
    }
}

/// Owner to client. `result` and `reject` carry the value for the caller;
/// the mirror's log is decided by `request-settled`. Any other `t` (welcome,
/// typing, live run frames, frames of a newer owner) is [`OwnerFrame::Other`].
#[derive(Debug, Clone, PartialEq)]
pub enum OwnerFrame {
    Event(Box<EventFrame>),
    Settled(SettledFrame),
    Snapshot(SnapshotFrame),
    Result(Value),
    Reject(Value),
    Other(Value),
}

#[derive(Clone, Copy)]
enum OwnerTag {
    Event,
    Settled,
    Snapshot,
    Result,
    Reject,
    Other,
}

impl OwnerFrame {
    /// Decodes one JSON text frame. A frame whose `t` is known but whose
    /// fields do not decode is an error; an unknown `t` is `Other`.
    pub fn from_value(v: Value) -> Result<Self, serde_json::Error> {
        let tag = match v.get("t").and_then(Value::as_str) {
            Some("event") => OwnerTag::Event,
            Some("request-settled") => OwnerTag::Settled,
            Some("snapshot") => OwnerTag::Snapshot,
            Some("result") => OwnerTag::Result,
            Some("reject") => OwnerTag::Reject,
            _ => OwnerTag::Other,
        };
        match tag {
            OwnerTag::Event => {
                let Value::Object(map) = v else {
                    return Err(serde::de::Error::custom("event frame is not an object"));
                };
                Ok(Self::Event(Box::new(EventFrame::from_object(map)?)))
            }
            OwnerTag::Settled => {
                let Value::Object(map) = v else {
                    return Err(serde::de::Error::custom("settled frame is not an object"));
                };
                Ok(Self::Settled(SettledFrame::from_object(map)?))
            }
            OwnerTag::Snapshot => {
                let Value::Object(map) = v else {
                    return Err(serde::de::Error::custom("snapshot frame is not an object"));
                };
                Ok(Self::Snapshot(SnapshotFrame::from_object(map)?))
            }
            OwnerTag::Result => Ok(Self::Result(v)),
            OwnerTag::Reject => Ok(Self::Reject(v)),
            OwnerTag::Other => Ok(Self::Other(v)),
        }
    }
}

/// Client to owner: one typed op with a client-chosen idempotency key.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OpFrame {
    pub op: String,
    pub params: Value,
    pub idempotency_key: String,
    pub origin: Origin,
}

/// What the mirror asks its transport to send.
#[derive(Debug, Clone, PartialEq)]
pub enum ClientOut {
    Op(OpFrame),
    /// Ask for a snapshot that also reports which of `pending` are decided.
    SnapshotRequest {
        pending: Vec<String>,
    },
}

impl ClientOut {
    /// The JSON text frame for the socket.
    pub fn to_value(&self) -> Value {
        match self {
            Self::Op(f) => serde_json::json!({
                "t": "op",
                "op": f.op,
                "params": f.params,
                "idempotency_key": f.idempotency_key,
                "origin": f.origin,
            }),
            Self::SnapshotRequest { pending } => {
                serde_json::json!({ "t": "snapshot.request", "pending": pending })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn owner_from_value_matches_serde_derive_parity() -> Result<(), serde_json::Error> {
        let ev_json = json!({
            "t": "event",
            "stream": "conv:c1",
            "seq": 42,
            "tx": "tx-42",
            "op": "msg.send",
            "params": {"body": "hello"},
            "actor": {"user": "u1"},
            "origin": "user",
            "at": 1_700_000_000_000i64,
            "effects": {
                "state": {"rev": 42},
                "writes": [
                    {"op": "upsert", "table": "messages", "key": "m1", "n": 1, "row": {"text": "hi"}},
                    {"op": "delete", "table": "messages", "key": "m0"},
                    {"op": "future_op", "table": "messages", "key": "m2"}
                ]
            },
            "future_ext": {"v": 2}
        });
        let OwnerFrame::Event(ev_from_val) = OwnerFrame::from_value(ev_json.clone())? else {
            return Err(serde::de::Error::custom("expected event"));
        };
        let ev_from_serde: EventFrame = serde_json::from_value(ev_json)?;
        assert_eq!(*ev_from_val, ev_from_serde);

        let snap_json = json!({
            "t": "snapshot",
            "stream": "conv:c1",
            "seq": 42,
            "state": {"rev": 42, "title": "Main"},
            "decided": [{"idempotency_key": "k1", "ok": true, "sequence": 42}],
            "rows": {
                "table": "messages",
                "rows": [
                    {"key": "m1", "n": 1, "row": {"text": "hi"}},
                    {"key": "m2", "n": null, "row": {"text": "unordered"}}
                ]
            },
            "threads": {"root": 3}
        });
        let OwnerFrame::Snapshot(snap_from_val) = OwnerFrame::from_value(snap_json.clone())? else {
            return Err(serde::de::Error::custom("expected snapshot"));
        };
        let snap_from_serde: SnapshotFrame = serde_json::from_value(snap_json)?;
        assert_eq!(snap_from_val, snap_from_serde);

        // Missing `row` on upsert must fail.
        assert!(
            RowWrite::from_value::<serde_json::Error>(
                json!({"op": "upsert", "table": "t", "key": "k"})
            )
            .is_err()
        );
        // Null `at` on event must fail (only absent `at` defaults to 0).
        assert!(
            OwnerFrame::from_value(
                json!({"t": "event", "stream": "s", "seq": 1, "tx": "t", "op": "o", "at": null})
            )
            .is_err()
        );
        // Null `decided` on snapshot must fail (only absent `decided` defaults to []).
        assert!(
            OwnerFrame::from_value(
                json!({"t": "snapshot", "stream": "s", "seq": 1, "decided": null})
            )
            .is_err()
        );
        Ok(())
    }
}
