//! The JSON-lines protocol of the Tasks socket (plans/cmux-next/tasks.md
//! section 5). One JSON object per line in each direction.
//!
//! Client -> owner: `{"hello": {"actor": Principal}}` (optional, first line),
//! then requests `{"id", "op", "params", "key"?, "origin"?}`.
//! Owner -> client: `{"id", "ok": result}` or `{"id", "err": {code, message}}`,
//! then `{"settled": {"id", "tx", "seq"}}` for every request;
//! on a subscription: one `{"snapshot": …}` (when `after_seq` is absent), then
//! `{"event": Event}` lines in sequence order.

use std::fmt;

use cmux_tasks_core::ids::Principal;
use cmux_tasks_core::{Event, Origin};
use serde::de::{self, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Request {
    pub id: u64,
    pub op: String,
    #[serde(default)]
    pub params: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
}

/// Borrowed request serializer for zero-DOM socket writes.
#[cfg(unix)]
#[derive(Serialize)]
pub(crate) struct RequestRef<'a> {
    pub id: u64,
    pub op: &'a str,
    pub params: &'a Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
}

/// Borrowed hello serializer for zero-DOM socket handshake writes.
#[cfg(unix)]
#[derive(Serialize)]
pub(crate) struct HelloLineRef<'a> {
    pub hello: HelloRef<'a>,
}

#[cfg(unix)]
#[derive(Serialize)]
pub(crate) struct HelloRef<'a> {
    pub actor: &'a Principal,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    NotFound,
    Invalid,
    Conflict,
    IdempotencyConflict,
    Forbidden,
    /// Bad request shape (unknown op, missing key, bad params).
    Usage,
    /// The subscription asked for events older than the owner still holds.
    Resync,
    OwnerUnreachable,
    /// A client-side deadline passed (bounded waits).
    Timeout,
    Internal,
}

impl ErrorCode {
    pub fn exit_code(&self) -> u8 {
        match self {
            Self::Usage => 2,
            Self::NotFound => 3,
            Self::Invalid | Self::Conflict | Self::Forbidden | Self::Resync => 4,
            Self::OwnerUnreachable | Self::Timeout => 5,
            Self::IdempotencyConflict => 6,
            Self::Internal => 1,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorBody {
    pub code: ErrorCode,
    pub message: String,
}

impl ErrorBody {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Settled {
    pub id: u64,
    /// The request's idempotency key, when it had one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tx: Option<String>,
    /// The owner's last committed sequence after this request.
    pub seq: u64,
}

// One line per value, serialized at once; boxing would only add noise.
#[allow(clippy::large_enum_variant)]
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(untagged)]
pub enum ServerLine {
    Ok { id: u64, ok: Value },
    Err { id: u64, err: ErrorBody },
    Settled { settled: Settled },
    Snapshot { snapshot: Value },
    Event { event: Event },
}

/// Borrowed server line serializer so broadcasts never clone `Event` or `Value`.
#[cfg(unix)]
#[derive(Serialize)]
#[serde(untagged)]
pub(crate) enum ServerLineRef<'a> {
    Ok { id: u64, ok: &'a Value },
    Err { id: u64, err: &'a ErrorBody },
    Settled { settled: &'a Settled },
    Snapshot { snapshot: &'a Value },
    Event { event: &'a Event },
}

impl<'de> Deserialize<'de> for ServerLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Id,
            Ok,
            Err,
            Settled,
            Snapshot,
            Event,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;

                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;

                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a ServerLine field identifier")
                    }

                    fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                        Ok(match value {
                            "id" => Field::Id,
                            "ok" => Field::Ok,
                            "err" => Field::Err,
                            "settled" => Field::Settled,
                            "snapshot" => Field::Snapshot,
                            "event" => Field::Event,
                            _ => Field::Ignore,
                        })
                    }

                    fn visit_bytes<E: de::Error>(self, value: &[u8]) -> Result<Self::Value, E> {
                        Ok(match value {
                            b"id" => Field::Id,
                            b"ok" => Field::Ok,
                            b"err" => Field::Err,
                            b"settled" => Field::Settled,
                            b"snapshot" => Field::Snapshot,
                            b"event" => Field::Event,
                            _ => Field::Ignore,
                        })
                    }
                }

                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct ServerLineVisitor;

        impl<'de> Visitor<'de> for ServerLineVisitor {
            type Value = ServerLine;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a Tasks server JSON line object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut id: Option<u64> = None;
                let mut ok: Option<Value> = None;
                let mut err: Option<ErrorBody> = None;
                let mut settled: Option<Settled> = None;
                let mut snapshot: Option<Value> = None;
                let mut event: Option<Event> = None;

                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Id => {
                            if id.is_some() {
                                return Err(de::Error::duplicate_field("id"));
                            }
                            id = Some(map.next_value()?);
                        }
                        Field::Ok => {
                            if ok.is_some() {
                                return Err(de::Error::duplicate_field("ok"));
                            }
                            ok = Some(map.next_value()?);
                        }
                        Field::Err => {
                            if err.is_some() {
                                return Err(de::Error::duplicate_field("err"));
                            }
                            err = Some(map.next_value()?);
                        }
                        Field::Settled => {
                            if settled.is_some() {
                                return Err(de::Error::duplicate_field("settled"));
                            }
                            settled = Some(map.next_value()?);
                        }
                        Field::Snapshot => {
                            if snapshot.is_some() {
                                return Err(de::Error::duplicate_field("snapshot"));
                            }
                            snapshot = Some(map.next_value()?);
                        }
                        Field::Event => {
                            if event.is_some() {
                                return Err(de::Error::duplicate_field("event"));
                            }
                            event = Some(map.next_value()?);
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                // Match in the exact precedence order of the untagged variants.
                if let (Some(id), Some(ok)) = (id, ok) {
                    return Ok(ServerLine::Ok { id, ok });
                }
                if let (Some(id), Some(err)) = (id, err) {
                    return Ok(ServerLine::Err { id, err });
                }
                if let Some(settled) = settled {
                    return Ok(ServerLine::Settled { settled });
                }
                if let Some(snapshot) = snapshot {
                    return Ok(ServerLine::Snapshot { snapshot });
                }
                if let Some(event) = event {
                    return Ok(ServerLine::Event { event });
                }
                Err(de::Error::custom("data did not match any variant of enum ServerLine"))
            }
        }

        deserializer.deserialize_map(ServerLineVisitor)
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Hello {
    pub actor: Principal,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(untagged)]
pub enum ClientLine {
    Hello { hello: Hello },
    Request(Request),
}

impl<'de> Deserialize<'de> for ClientLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Hello,
            Id,
            Op,
            Params,
            Key,
            Origin,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;

                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;

                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a ClientLine field identifier")
                    }

                    fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                        Ok(match value {
                            "hello" => Field::Hello,
                            "id" => Field::Id,
                            "op" => Field::Op,
                            "params" => Field::Params,
                            "key" => Field::Key,
                            "origin" => Field::Origin,
                            _ => Field::Ignore,
                        })
                    }

                    fn visit_bytes<E: de::Error>(self, value: &[u8]) -> Result<Self::Value, E> {
                        Ok(match value {
                            b"hello" => Field::Hello,
                            b"id" => Field::Id,
                            b"op" => Field::Op,
                            b"params" => Field::Params,
                            b"key" => Field::Key,
                            b"origin" => Field::Origin,
                            _ => Field::Ignore,
                        })
                    }
                }

                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct ClientLineVisitor;

        impl<'de> Visitor<'de> for ClientLineVisitor {
            type Value = ClientLine;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a Tasks client JSON line object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut hello: Option<Hello> = None;
                let mut id: Option<u64> = None;
                let mut op: Option<String> = None;
                let mut params: Option<Value> = None;
                let mut key: Option<Option<String>> = None;
                let mut origin: Option<Option<Origin>> = None;

                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::Hello => {
                            if hello.is_some() {
                                return Err(de::Error::duplicate_field("hello"));
                            }
                            hello = Some(map.next_value()?);
                        }
                        Field::Id => {
                            if id.is_some() {
                                return Err(de::Error::duplicate_field("id"));
                            }
                            id = Some(map.next_value()?);
                        }
                        Field::Op => {
                            if op.is_some() {
                                return Err(de::Error::duplicate_field("op"));
                            }
                            op = Some(map.next_value()?);
                        }
                        Field::Params => {
                            if params.is_some() {
                                return Err(de::Error::duplicate_field("params"));
                            }
                            params = Some(map.next_value()?);
                        }
                        Field::Key => {
                            if key.is_some() {
                                return Err(de::Error::duplicate_field("key"));
                            }
                            key = Some(map.next_value()?);
                        }
                        Field::Origin => {
                            if origin.is_some() {
                                return Err(de::Error::duplicate_field("origin"));
                            }
                            origin = Some(map.next_value()?);
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                if let Some(hello) = hello {
                    return Ok(ClientLine::Hello { hello });
                }
                if let (Some(id), Some(op)) = (id, op) {
                    return Ok(ClientLine::Request(Request {
                        id,
                        op,
                        params: params.unwrap_or(Value::Null),
                        key: key.flatten(),
                        origin: origin.flatten(),
                    }));
                }
                Err(de::Error::custom("data did not match any variant of enum ClientLine"))
            }
        }

        deserializer.deserialize_map(ClientLineVisitor)
    }
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn client_and_server_line_streaming_de_matches_wire_shapes() {
        let req = ClientLine::Request(Request {
            id: 7,
            op: "task.get".to_owned(),
            params: json!({"task": "CMX-1"}),
            key: Some("idem_1".to_owned()),
            origin: Some(Origin::default()),
        });
        let raw = serde_json::to_string(&req).expect("ser");
        assert_eq!(serde_json::from_str::<ClientLine>(&raw).expect("de"), req);

        let hello = ClientLine::Hello { hello: Hello { actor: Principal::user("usr_alice") } };
        let raw_h = serde_json::to_string(&hello).expect("ser hello");
        assert_eq!(serde_json::from_str::<ClientLine>(&raw_h).expect("de hello"), hello);

        let ok = ServerLine::Ok { id: 7, ok: json!({"x": 1}) };
        let raw_ok = serde_json::to_string(&ok).expect("ser ok");
        assert_eq!(serde_json::from_str::<ServerLine>(&raw_ok).expect("de ok"), ok);

        let err = ServerLine::Err { id: 7, err: ErrorBody::new(ErrorCode::NotFound, "missing") };
        let raw_err = serde_json::to_string(&err).expect("ser err");
        assert_eq!(serde_json::from_str::<ServerLine>(&raw_err).expect("de err"), err);

        let settled = ServerLine::Settled { settled: Settled { id: 7, tx: None, seq: 9 } };
        let raw_s = serde_json::to_string(&settled).expect("ser settled");
        assert_eq!(serde_json::from_str::<ServerLine>(&raw_s).expect("de settled"), settled);

        let snap = ServerLine::Snapshot { snapshot: json!({"seq": 1}) };
        let raw_snap = serde_json::to_string(&snap).expect("ser snap");
        assert_eq!(serde_json::from_str::<ServerLine>(&raw_snap).expect("de snap"), snap);

        // Verify owned-key deserialization (from_reader & from_value) works too.
        assert_eq!(serde_json::from_reader::<_, ClientLine>(raw.as_bytes()).expect("reader"), req);
        assert_eq!(
            serde_json::from_value::<ClientLine>(serde_json::to_value(&req).expect("val"))
                .expect("from_val"),
            req
        );
        assert_eq!(
            serde_json::from_reader::<_, ServerLine>(raw_s.as_bytes()).expect("reader s"),
            settled
        );
        assert_eq!(
            serde_json::from_value::<ServerLine>(serde_json::to_value(&settled).expect("val s"))
                .expect("from_val s"),
            settled
        );

        assert!(serde_json::from_str::<ClientLine>("{}").is_err());
        assert!(serde_json::from_str::<ServerLine>("{}").is_err());
    }
}
