use crate::events::EventRecord;
use crate::ids::{AgentSessionId, EventSeq, TerminalId};
use serde::de::Error as DeError;
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

/// Wire protocol version spoken by `cmuxd` v2.
pub const PROTOCOL_VERSION: u32 = 2;

/// Request envelope sent from client to daemon.
#[derive(Debug, Clone, PartialEq)]
pub struct Request {
    pub id: String,
    pub method: String,
    pub params: Value,
}

impl Request {
    pub fn new(id: impl Into<String>, method: impl Into<String>, params: Value) -> Self {
        Self {
            id: id.into(),
            method: method.into(),
            params,
        }
    }
}

impl Serialize for Request {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(3))?;
        map.serialize_entry("id", &self.id)?;
        map.serialize_entry("method", &self.method)?;
        map.serialize_entry("params", &self.params)?;
        map.end()
    }
}

impl<'de> Deserialize<'de> for Request {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let id = req_str(&mut obj, "id")?;
        let method = req_str(&mut obj, "method")?;
        let params = obj.remove("params").unwrap_or(Value::Null);
        Ok(Self { id, method, params })
    }
}

/// Structured error envelope returned when `Response.ok == false`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ErrorEnvelope {
    pub code: String,
    pub message: String,
    pub retryable: bool,
    pub details: Option<Value>,
}

impl ErrorEnvelope {
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            retryable: false,
            details: None,
        }
    }

    pub fn invalid_params(msg: impl Into<String>) -> Self {
        Self::new("invalid_params", msg)
    }

    pub fn method_not_found(method: &str) -> Self {
        Self::new("method_not_found", format!("unknown method `{method}`"))
    }

    pub fn not_found(msg: impl Into<String>) -> Self {
        Self::new("not_found", msg)
    }

    pub fn internal(msg: impl Into<String>) -> Self {
        Self::new("internal_error", msg)
    }
}

impl Serialize for ErrorEnvelope {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let len = if self.details.is_some() { 4 } else { 3 };
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("code", &self.code)?;
        map.serialize_entry("message", &self.message)?;
        map.serialize_entry("retryable", &self.retryable)?;
        if let Some(ref details) = self.details {
            map.serialize_entry("details", details)?;
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for ErrorEnvelope {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let code = req_str(&mut obj, "code")?;
        let message = req_str(&mut obj, "message")?;
        let retryable = obj
            .remove("retryable")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let details = obj.remove("details").filter(|v| !v.is_null());
        Ok(Self {
            code,
            message,
            retryable,
            details,
        })
    }
}

/// Response envelope returned from daemon to client.
#[derive(Debug, Clone, PartialEq)]
pub struct Response {
    pub id: String,
    pub ok: bool,
    pub result: Option<Value>,
    pub error: Option<ErrorEnvelope>,
}

impl Response {
    pub fn ok(id: impl Into<String>, result: Value) -> Self {
        Self {
            id: id.into(),
            ok: true,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: impl Into<String>, error: ErrorEnvelope) -> Self {
        Self {
            id: id.into(),
            ok: false,
            result: None,
            error: Some(error),
        }
    }
}

impl Serialize for Response {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut len = 2;
        if self.result.is_some() {
            len += 1;
        }
        if self.error.is_some() {
            len += 1;
        }
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("id", &self.id)?;
        map.serialize_entry("ok", &self.ok)?;
        if let Some(ref result) = self.result {
            map.serialize_entry("result", result)?;
        }
        if let Some(ref error) = self.error {
            map.serialize_entry("error", error)?;
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for Response {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let id = req_str(&mut obj, "id")?;
        let ok = obj
            .remove("ok")
            .and_then(|v| v.as_bool())
            .ok_or_else(|| D::Error::missing_field("ok"))?;
        let result = obj.remove("result").filter(|v| !v.is_null());
        let error = match obj.remove("error") {
            Some(v) if !v.is_null() => Some(serde_json::from_value(v).map_err(D::Error::custom)?),
            _ => None,
        };
        Ok(Self {
            id,
            ok,
            result,
            error,
        })
    }
}

/// Multiplexed bidirectional wire frame supporting requests, responses, events, and byte streams.
#[derive(Debug, Clone, PartialEq)]
pub enum StreamFrame {
    Request(Request),
    Response(Response),
    Event(EventRecord),
    TerminalOutput {
        terminal_id: TerminalId,
        seq: u64,
        data_b64: String,
    },
    AgentDelta {
        session_id: AgentSessionId,
        seq: u64,
        kind: String,
        payload: Value,
    },
    Heartbeat {
        ts_ms: u64,
        head_seq: EventSeq,
    },
    SubscribeAck {
        from_seq: EventSeq,
        head_seq: EventSeq,
    },
}

impl Serialize for StreamFrame {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Request(req) => {
                let mut map = serializer.serialize_map(Some(4))?;
                map.serialize_entry("frame", "request")?;
                map.serialize_entry("id", &req.id)?;
                map.serialize_entry("method", &req.method)?;
                map.serialize_entry("params", &req.params)?;
                map.end()
            }
            Self::Response(resp) => {
                let mut map = serializer.serialize_map(None)?;
                map.serialize_entry("frame", "response")?;
                map.serialize_entry("id", &resp.id)?;
                map.serialize_entry("ok", &resp.ok)?;
                if let Some(ref result) = resp.result {
                    map.serialize_entry("result", result)?;
                }
                if let Some(ref error) = resp.error {
                    map.serialize_entry("error", error)?;
                }
                map.end()
            }
            Self::Event(rec) => {
                let mut map = serializer.serialize_map(Some(4))?;
                map.serialize_entry("frame", "event")?;
                map.serialize_entry("seq", &rec.seq)?;
                map.serialize_entry("ts_ms", &rec.ts_ms)?;
                map.serialize_entry("event", &rec.event)?;
                map.end()
            }
            Self::TerminalOutput {
                terminal_id,
                seq,
                data_b64,
            } => {
                let mut map = serializer.serialize_map(Some(4))?;
                map.serialize_entry("frame", "terminal_output")?;
                map.serialize_entry("terminal_id", terminal_id)?;
                map.serialize_entry("seq", seq)?;
                map.serialize_entry("data_b64", data_b64)?;
                map.end()
            }
            Self::AgentDelta {
                session_id,
                seq,
                kind,
                payload,
            } => {
                let mut map = serializer.serialize_map(Some(5))?;
                map.serialize_entry("frame", "agent_delta")?;
                map.serialize_entry("session_id", session_id)?;
                map.serialize_entry("seq", seq)?;
                map.serialize_entry("kind", kind)?;
                map.serialize_entry("payload", payload)?;
                map.end()
            }
            Self::Heartbeat { ts_ms, head_seq } => {
                let mut map = serializer.serialize_map(Some(3))?;
                map.serialize_entry("frame", "heartbeat")?;
                map.serialize_entry("ts_ms", ts_ms)?;
                map.serialize_entry("head_seq", head_seq)?;
                map.end()
            }
            Self::SubscribeAck { from_seq, head_seq } => {
                let mut map = serializer.serialize_map(Some(3))?;
                map.serialize_entry("frame", "subscribe_ack")?;
                map.serialize_entry("from_seq", from_seq)?;
                map.serialize_entry("head_seq", head_seq)?;
                map.end()
            }
        }
    }
}

impl<'de> Deserialize<'de> for StreamFrame {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let tag = req_str(&mut obj, "frame")?;
        match tag.as_str() {
            "request" => Ok(Self::Request(
                serde_json::from_value(Value::Object(obj)).map_err(D::Error::custom)?,
            )),
            "response" => Ok(Self::Response(
                serde_json::from_value(Value::Object(obj)).map_err(D::Error::custom)?,
            )),
            "event" => Ok(Self::Event(
                serde_json::from_value(Value::Object(obj)).map_err(D::Error::custom)?,
            )),
            "terminal_output" => Ok(Self::TerminalOutput {
                terminal_id: TerminalId::new(req_str(&mut obj, "terminal_id")?),
                seq: req_u64(&mut obj, "seq")?,
                data_b64: req_str(&mut obj, "data_b64")?,
            }),
            "agent_delta" => Ok(Self::AgentDelta {
                session_id: AgentSessionId::new(req_str(&mut obj, "session_id")?),
                seq: req_u64(&mut obj, "seq")?,
                kind: req_str(&mut obj, "kind")?,
                payload: obj.remove("payload").unwrap_or(Value::Null),
            }),
            "heartbeat" => Ok(Self::Heartbeat {
                ts_ms: req_u64(&mut obj, "ts_ms")?,
                head_seq: EventSeq(req_u64(&mut obj, "head_seq")?),
            }),
            "subscribe_ack" => Ok(Self::SubscribeAck {
                from_seq: EventSeq(req_u64(&mut obj, "from_seq")?),
                head_seq: EventSeq(req_u64(&mut obj, "head_seq")?),
            }),
            other => Err(D::Error::custom(format!("unknown StreamFrame `{other}`"))),
        }
    }
}

/// Direction of a binary pane split.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SplitDirection {
    Horizontal,
    Vertical,
}

/// Which side of the source pane receives the newly created pane on a split.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub enum SplitPlacement {
    Before,
    #[default]
    After,
}

impl Serialize for SplitPlacement {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(match self {
            Self::Before => "before",
            Self::After => "after",
        })
    }
}

impl<'de> Deserialize<'de> for SplitPlacement {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match String::deserialize(deserializer)?.as_str() {
            "before" => Ok(Self::Before),
            "after" => Ok(Self::After),
            other => Err(D::Error::custom(format!(
                "invalid SplitPlacement `{other}`"
            ))),
        }
    }
}

/// Canonical parser turning v12 direction strings (`left`/`right`/`up`/`down`/`horizontal`/`vertical`)
/// into `(SplitDirection, SplitPlacement)` so `"left"` and `"up"` place the new pane BEFORE the source.
pub fn parse_split_spec(raw: Option<&str>) -> (SplitDirection, SplitPlacement) {
    match raw {
        Some("left") => (SplitDirection::Vertical, SplitPlacement::Before),
        Some("up") => (SplitDirection::Horizontal, SplitPlacement::Before),
        Some("down") | Some("horizontal") => (SplitDirection::Horizontal, SplitPlacement::After),
        _ => (SplitDirection::Vertical, SplitPlacement::After),
    }
}

impl Serialize for SplitDirection {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(match self {
            Self::Horizontal => "horizontal",
            Self::Vertical => "vertical",
        })
    }
}

impl<'de> Deserialize<'de> for SplitDirection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match String::deserialize(deserializer)?.as_str() {
            "horizontal" => Ok(Self::Horizontal),
            "vertical" => Ok(Self::Vertical),
            other => Err(D::Error::custom(format!(
                "invalid SplitDirection `{other}`"
            ))),
        }
    }
}

/// Primary content kind held by a tab.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TabKind {
    Terminal,
    Agent,
    Page,
}

impl Serialize for TabKind {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(match self {
            Self::Terminal => "terminal",
            Self::Agent => "agent",
            Self::Page => "page",
        })
    }
}

impl<'de> Deserialize<'de> for TabKind {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match String::deserialize(deserializer)?.as_str() {
            "terminal" => Ok(Self::Terminal),
            "agent" | "conversation" => Ok(Self::Agent),
            "page" => Ok(Self::Page),
            other => Err(D::Error::custom(format!("invalid TabKind `{other}`"))),
        }
    }
}

/// Supported agent runtime harness adapters.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AgentKind {
    AcpStdio,
    ClaudeCode,
    Codex,
    Mock,
}

impl Serialize for AgentKind {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(match self {
            Self::AcpStdio => "acp_stdio",
            Self::ClaudeCode => "claude_code",
            Self::Codex => "codex",
            Self::Mock => "mock",
        })
    }
}

impl<'de> Deserialize<'de> for AgentKind {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match String::deserialize(deserializer)?.as_str() {
            "acp_stdio" | "acp" => Ok(Self::AcpStdio),
            "claude_code" | "claude" | "claude-code" => Ok(Self::ClaudeCode),
            "codex" => Ok(Self::Codex),
            "mock" => Ok(Self::Mock),
            other => Err(D::Error::custom(format!("invalid AgentKind `{other}`"))),
        }
    }
}

/// Decision for a pending tool permission request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PermissionDecision {
    Allow,
    AllowSession,
    Deny,
}

impl PermissionDecision {
    pub const fn is_allow(self) -> bool {
        matches!(self, Self::Allow | Self::AllowSession)
    }
}

impl Serialize for PermissionDecision {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(match self {
            Self::Allow => "allow",
            Self::AllowSession => "allow_session",
            Self::Deny => "deny",
        })
    }
}

impl<'de> Deserialize<'de> for PermissionDecision {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match String::deserialize(deserializer)?.as_str() {
            "allow" | "allow_once" | "accept" => Ok(Self::Allow),
            "allow_session" | "allow_always" | "allow_chat" | "acceptForSession" => {
                Ok(Self::AllowSession)
            }
            "deny" | "reject_once" | "reject_always" | "decline" | "cancel" => Ok(Self::Deny),
            other => Err(D::Error::custom(format!(
                "invalid PermissionDecision `{other}`"
            ))),
        }
    }
}

fn req_str<E: DeError>(obj: &mut Map<String, Value>, key: &'static str) -> Result<String, E> {
    match obj.remove(key) {
        Some(Value::String(s)) => Ok(s),
        Some(_) => Err(E::custom(format!("field `{key}` must be a string"))),
        None => Err(E::missing_field(key)),
    }
}

fn req_u64<E: DeError>(obj: &mut Map<String, Value>, key: &'static str) -> Result<u64, E> {
    obj.remove(key)
        .and_then(|v| v.as_u64())
        .ok_or_else(|| E::missing_field(key))
}
