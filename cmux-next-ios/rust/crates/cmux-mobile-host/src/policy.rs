//! The `daemon` service's line filter.
//!
//! A paired phone has this Mac's own rights on its daemon (T45, Aziz, 2026-12-06: "remove every
//! single thing that blocks the phone from doing something on the mac. Everything should be
//! allowed by default."). Every daemon command and every `cmux.protocol/2` operation goes on as
//! the phone sent it, with any field; the daemon answers it as it answers the Mac app's own
//! connection that has no app proof (origin `agent`), so its own Gate A2 and local-only checks
//! still apply. What hostd keeps is identity, because the daemon trusts this Unix connection as
//! a process of the person's own Mac:
//! - [`IDENTITY_COMMANDS`] and [`IDENTITY_OPERATIONS`]: claiming the app's identity, the
//!   approval step for a connecting device, and minting credentials or the person's proof;
//! - a resource request's envelope never carries `origin` or `credential` ([`RESOURCE_FIELDS`]);
//! - `set-client-info` always names this link's own device, marked remote, and a relay
//!   sub-view names no other user or device;
//! - a personal frontend projection is written only under this phone's own subject.
//!
//! Lines whose meaning is checked here go on as the object checked, serialized again, and a
//! raw line naming its command twice is refused, so a duplicate key cannot mean one thing to
//! this filter and another to the daemon.

use serde_json::{Map, Value, json};

/// Largest request line the phone may send (the daemon's WebSocket frame cap).
pub const MAXIMUM_LINE_BYTES: usize = 4 * 1024 * 1024;

/// Daemon commands that would let the phone act as someone else on hostd's trusted Unix
/// connection, each with why it stays refused.
pub const IDENTITY_COMMANDS: &[(&str, &str)] = &[
    ("client-hello", "it claims the Mac app's own install identity for this connection"),
    ("pairing-response", "allowing a device to connect stays the person's own step on the Mac"),
    ("conversation-agent-token", "it mints an agent's credential, to speak as that agent"),
    ("conversation-bind", "it binds this connection as an agent, with that agent's token"),
    ("page-credential", "it mints a page's credential for this Mac's loopback listener"),
];

/// `cmux.protocol/2` operations kept from a phone for the same reason as [`IDENTITY_COMMANDS`].
pub const IDENTITY_OPERATIONS: &[(&str, &str)] = &[
    ("origin.confirmation.issue", "it mints the person's own proof for a request"),
    ("pairing_request.resolve", "allowing a device to connect stays the person's own step on the Mac"),
];

/// Envelope members a phone may send on a resource request: never `origin` (a claim of who
/// sends it) or `credential`.
const RESOURCE_FIELDS: &[&str] = &["protocol", "type", "id", "operation", "params", "idempotency_key"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// Send the original line.
    Forward,
    /// Send this line instead (no newline): the object the policy checked, or one it completed
    /// (this link's device, this Mac's agent tab host).
    Rewrite(Vec<u8>),
    /// Answer the phone with this v12 error line (no newline); never send it on.
    Refuse(String),
}

/// The per-phone policy.
#[derive(Debug, Clone)]
pub struct DaemonPolicy {
    projection_subject: String,
    /// The link's device id. Every `set-client-info` carries it as
    /// `device_id`, with `remote: true`: a phone is never one of this Mac's
    /// own views and never another device in the sizing order.
    device_id: String,
    /// The `agent_session.host` this Mac's app records on its own agent tabs
    /// (`CMUX_MOBILE_AGENT_TAB_HOST`): filled in on a phone's agent tab, start or trust call that
    /// names none, so it runs on this Mac's acpmux as the Mac's own would.
    agent_tab_host: Option<String>,
    /// The phone opened `daemon` with `strict: true`. Unknown request fields are then rejected
    /// against the advertised cmux-mobile-api schema instead of being forwarded.
    strict: bool,
}

impl DaemonPolicy {
    pub fn new(device_id: &str) -> Self {
        Self {
            projection_subject: format!("ios-device:{device_id}"),
            device_id: device_id.to_string(),
            agent_tab_host: None,
            strict: false,
        }
    }

    /// Require requests to match the method schemas advertised by the Mac's `api` service.
    #[must_use]
    pub fn with_strict(mut self, strict: bool) -> Self {
        self.strict = strict;
        self
    }

    /// The phone's device id this policy was made for.
    pub fn device_id(&self) -> &str {
        &self.device_id
    }

    /// The host this Mac's app records on its own agent tabs.
    pub fn with_agent_tab_host(mut self, host: Option<String>) -> Self {
        self.agent_tab_host = host.filter(|host| !host.is_empty());
        self
    }

    /// Judge one newline-stripped request line.
    pub fn evaluate(&self, line: &[u8]) -> Verdict {
        if line.len() > MAXIMUM_LINE_BYTES {
            return Verdict::Refuse(error_line(None, "too_large", "request exceeds 4 MiB"));
        }
        let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(line) else {
            return Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object"));
        };
        if object.contains_key("protocol") {
            return resource_verdict(object);
        }
        let id = object.get("id");
        let Some(command) = object.get("cmd").and_then(Value::as_str) else {
            return Verdict::Refuse(error_line(id, "bad_request", "missing cmd"));
        };
        let problems =
            cmux_mobile_api::contract().check_request_fields(&format!("daemon/{command}"), &object);
        if !problems.is_empty() {
            if self.strict {
                return Verdict::Refuse(error_line(
                    id,
                    "unknown_field",
                    &format!("{command}: {}", problems.join("; ")),
                ));
            }
            tracing::info!(command, problems = problems.join("; "), "phone request off its schema");
        }
        if command_names(line).is_none_or(|names| names.len() != 1) {
            return Verdict::Refuse(error_line(id, "bad_request", "a request names one cmd"));
        }
        if let Some((_, why)) = IDENTITY_COMMANDS.iter().find(|(name, _)| *name == command) {
            return Verdict::Refuse(error_line(
                id,
                "forbidden",
                &format!("{command} stays with this Mac: {why}"),
            ));
        }
        if command == "notification-reply" && object.get("reply_id").is_some_and(|reply| !reply_key(reply)) {
            return Verdict::Refuse(error_line(
                id,
                "bad_request",
                "reply_id is the reply's id (8 to 64 letters, digits or dashes)",
            ));
        }
        match command {
            "put-frontend-projection" => self.projection_verdict(&object, id),
            "new-conversation-tab" => self.agent_tab_verdict(object),
            "agent-session-start" | "agent-session-trust" => self.app_tab_verdict(object),
            "set-client-info" => self.client_info_verdict(object),
            "resize-attached-view" if object.contains_key("identity") => sub_view_verdict(object),
            _ => Verdict::Forward,
        }
    }

    /// `set-client-info` from a phone, marked as this link's remote device:
    /// `remote: true` and the link's own `device_id`, whatever the phone sent.
    fn client_info_verdict(&self, mut object: Map<String, Value>) -> Verdict {
        object.insert("remote".into(), Value::Bool(true));
        object.insert("device_id".into(), Value::String(self.device_id.clone()));
        rewrite(object)
    }

    /// `agent-session-start` from a phone: the first prompt to an agent tab starts its chat as
    /// the Mac's own first send would. `agent-session-trust` from a phone: its Trust Folder for
    /// that tab lands in the acpmux that start reads trust from. With no `app_host` it is this
    /// Mac's app's tab.
    fn app_tab_verdict(&self, mut object: Map<String, Value>) -> Verdict {
        match &self.agent_tab_host {
            Some(host) if !object.contains_key("app_host") => {
                object.insert("app_host".into(), Value::String(host.clone()));
                rewrite(object)
            }
            _ => Verdict::Forward,
        }
    }

    /// `new-conversation-tab` from a phone: an `agent_session` tab that names no host runs on
    /// this Mac's acpmux, as the Mac app's own does.
    fn agent_tab_verdict(&self, mut object: Map<String, Value>) -> Verdict {
        let Some(host) = &self.agent_tab_host else { return Verdict::Forward };
        let Some(Value::Object(session)) = object.get_mut("agent_session") else { return Verdict::Forward };
        if session.get("host").is_some_and(|given| !given.is_null()) {
            return Verdict::Forward;
        }
        session.insert("host".into(), Value::String(host.clone()));
        rewrite(object)
    }

    /// A personal projection is written only under this phone's own subject: one device never
    /// writes as another. Every read, and every shared write, goes on.
    fn projection_verdict(&self, object: &Map<String, Value>, id: Option<&Value>) -> Verdict {
        let personal = object.get("scope").and_then(Value::as_str) == Some("personal");
        let subject = object.get("subject_key").and_then(Value::as_str);
        if !personal || subject == Some(self.projection_subject.as_str()) {
            return Verdict::Forward;
        }
        Verdict::Refuse(error_line(
            id,
            "forbidden",
            &format!("a phone writes only its own personal projection {}", self.projection_subject),
        ))
    }
}

fn rewrite(object: Map<String, Value>) -> Verdict {
    match serde_json::to_vec(&Value::Object(object)) {
        Ok(line) => Verdict::Rewrite(line),
        Err(_) => Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object")),
    }
}

/// Every top-level `cmd` of a raw line, or None when it is no JSON object. JSON lets a key come
/// twice; serde keeps the last, and a reader that keeps the first would run another command
/// than the one judged here.
fn command_names(line: &[u8]) -> Option<Vec<Value>> {
    struct Names;
    impl<'de> serde::de::Visitor<'de> for Names {
        type Value = Vec<Value>;
        fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
            formatter.write_str("a JSON object")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(self, mut map: A) -> Result<Vec<Value>, A::Error> {
            let mut names = Vec::new();
            while let Some(key) = map.next_key::<String>()? {
                if key == "cmd" {
                    names.push(map.next_value::<Value>()?);
                } else {
                    map.next_value::<serde::de::IgnoredAny>()?;
                }
            }
            Ok(names)
        }
    }
    let mut reader = serde_json::Deserializer::from_slice(line);
    serde::Deserializer::deserialize_map(&mut reader, Names).ok()
}

/// A `notification-reply`'s `reply_id`, the key hostd records the reply under so its mailbox
/// copy is applied at most once (`mailbox::SpentReplies`): 8 to 64 letters, digits or dashes.
fn reply_key(reply: &Value) -> bool {
    reply.as_str().is_some_and(|r| {
        (8..=64).contains(&r.len()) && r.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

/// A relay sub-view's `identity` from a phone, without `user_id` and
/// `device_id`: a phone relays no other device, so its sub-views can never
/// take another device's place in the Mac's sizing order.
fn sub_view_verdict(mut object: Map<String, Value>) -> Verdict {
    if let Some(Value::Object(identity)) = object.get_mut("identity") {
        identity.remove("user_id");
        identity.remove("device_id");
    }
    rewrite(object)
}

/// A `cmux.protocol/2` request from a phone: any operation with any params, except
/// [`IDENTITY_OPERATIONS`], with only [`RESOURCE_FIELDS`] in its envelope. Sent on as the
/// object checked here, serialized again, so a duplicate key cannot mean one thing to this
/// filter and another to the daemon.
fn resource_verdict(object: Map<String, Value>) -> Verdict {
    let id = object.get("id").cloned();
    match check_resource(&object) {
        Ok(()) => match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => Verdict::Refuse(resource_refusal(id.as_ref(), "request is not a JSON object")),
        },
        Err(why) => Verdict::Refuse(resource_refusal(id.as_ref(), &why)),
    }
}

fn check_resource(object: &Map<String, Value>) -> Result<(), String> {
    if let Some(key) = object.keys().find(|key| !RESOURCE_FIELDS.contains(&key.as_str())) {
        return Err(format!("a phone may not send {key}"));
    }
    if object.get("protocol").and_then(Value::as_str) != Some("cmux.protocol/2")
        || object.get("type").and_then(Value::as_str) != Some("request")
        || !object.get("id").is_some_and(Value::is_string)
    {
        return Err("only cmux.protocol/2 requests".into());
    }
    let operation = object.get("operation").and_then(Value::as_str).unwrap_or_default();
    if let Some((_, why)) = IDENTITY_OPERATIONS.iter().find(|(name, _)| *name == operation) {
        return Err(format!("{operation} stays with this Mac: {why}"));
    }
    Ok(())
}

/// A v2 failure response, so the phone's resource client reads it as one.
fn resource_refusal(id: Option<&Value>, why: &str) -> String {
    json!({
        "error": {"code": "origin.forbidden", "details": {"reason": "phone_policy"}, "message": why, "retryable": false},
        "id": id.cloned().unwrap_or(Value::Null),
        "ok": false,
        "protocol": "cmux.protocol/2",
        "type": "response",
    })
    .to_string()
}

/// A v12 error response line, keys sorted.
pub fn error_line(id: Option<&Value>, code: &str, message: &str) -> String {
    json!({"error": message, "error_code": code, "id": id.cloned().unwrap_or(Value::Null), "ok": false})
        .to_string()
}

#[cfg(test)]
#[path = "policy_tests.rs"]
mod tests;
