//! Sealed notification content (PROTOCOL.md "Sealed notify"). For each paired
//! phone that gave this Mac a push key (`push_keys.rs`), the notify body gets
//! `sealed[phone] = {box, sig}`: `box` seals the v2 `cmuxMobile` content to
//! that phone's push key, and `sig` is this Mac's identity signature over it.
//! The phone's service extension checks `sig` against the Mac key it pinned and
//! opens `box`; the backend and APNs see ids and ciphertext.
//!
//! When every paired phone has a push key, the body carries only the ids the
//! backend needs to route and coalesce (`eventId`, `kind`, and the session,
//! workspace, tab, permission, conversation and notification ids), never the
//! text: also when a box could not be made for one of them (that phone gets
//! the backend's fixed banner from the ids alone), and when this Mac's
//! identity key has not arrived yet (every phone gets the fixed banner).
//! A phone without a push key (an older app) still needs the plain content,
//! so then the body keeps it beside `sealed`, readable by the backend and
//! APNs (`verify/notifications-trust.md`, residual risks).
//!
//! For a question or permission the box also carries the prompt's acpmux
//! `decisionNonce` and `personInstance`, so the phone can sign an answer
//! without its link (the mailbox).
//!
//! One request carries at most [`MAX_SEALED_PER_REQUEST`] boxes (the
//! backend's body bound), never a cap on phones: with more phones the first
//! request (the lead) carries the first boxes and names the rest in
//! `batchedPhones`, and each further request (`batch: n`) carries the next
//! boxes and reaches only those phones (PROTOCOL.md "Sealed notify").

use std::sync::Arc;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Map, Value, json};
use tokio::sync::watch;
use tokio_tungstenite::tungstenite::Message;

use crate::config::AcpmuxTarget;
use crate::pairing::{DeviceTrust, MacIdentity};
use crate::push_keys::PushKeys;

/// The backend's limit for one box, in base64url characters (`MAX_SEALED_BOX`),
/// so the whole APNs payload stays under 4096 bytes.
pub const MAX_BOX_CHARS: usize = 3072;
/// The most plaintext one box holds: its base64url bytes less the version,
/// the ephemeral point, the nonce and the tag.
pub const MAX_BOX_PLAINTEXT: usize = MAX_BOX_CHARS * 3 / 4 - (1 + 65 + 12 + 16);

/// The sealed content cut to fit one box, in the backend's order for the
/// plain payload: the oldest last lines first, then option descriptions, a
/// shorter title and body, then the questions (the phone opens the app to
/// answer), then the last lines and the body altogether.
pub fn fit(content: &mut Map<String, Value>) {
    let size = |c: &Map<String, Value>| Value::Object(c.clone()).to_string().len();
    while size(content) > MAX_BOX_PLAINTEXT {
        let tail = content.get_mut("tail").and_then(Value::as_array_mut);
        if let Some(tail) = tail.filter(|t| t.len() > 1) {
            tail.remove(0);
            continue;
        }
        break;
    }
    if size(content) > MAX_BOX_PLAINTEXT
        && let Some(questions) = content.get_mut("questions").and_then(Value::as_array_mut)
    {
        for option in questions
            .iter_mut()
            .filter_map(|q| q.get_mut("options"))
            .filter_map(Value::as_array_mut)
            .flatten()
        {
            if let Some(option) = option.as_object_mut() {
                option.remove("description");
            }
        }
    }
    for (field, max) in [("title", 120), ("body", 160)] {
        if size(content) > MAX_BOX_PLAINTEXT
            && let Some(Value::String(text)) = content.get_mut(field)
        {
            *text = text.chars().take(max).collect();
        }
    }
    for field in ["questions", "tail", "body", "options"] {
        if size(content) > MAX_BOX_PLAINTEXT {
            content.remove(field);
        }
    }
}

/// Fields that route and coalesce a push: kept in clear.
pub const ROUTING_FIELDS: &[&str] = &[
    "eventId",
    "kind",
    "sessionId",
    "workspaceId",
    "tabId",
    "permissionId",
    "conversationId",
    "notificationId",
];

/// The most boxes one notify request carries: the backend's
/// `MAX_SEALED_PHONES`, which bounds a request's body, not the phone count.
pub const MAX_SEALED_PER_REQUEST: usize = 20;

/// The notify bodies for `event` (the 0.13.0 JSON), sealed for `phones`
/// (`(phone, push key)`), in the order to post them: the lead first, then
/// one `batch` request per further [`MAX_SEALED_PER_REQUEST`] boxes.
/// `all_sealed`: every paired phone is among them, so the content leaves only
/// in boxes. `ask`: the prompt's decision nonce and daemon run, for a
/// question or permission.
pub fn sealed_bodies(
    event: &Value,
    mac: &str,
    identity: &MacIdentity,
    phones: &[(String, String)],
    all_sealed: bool,
    ask: Option<(String, String)>,
) -> Vec<Value> {
    let Some(fields) = event.as_object() else { return vec![event.clone()] };
    if phones.is_empty() {
        return vec![event.clone()];
    }
    let event_id = fields.get("eventId").and_then(Value::as_str).unwrap_or_default();
    let mut content = fields.clone();
    content.insert("v".into(), json!(2));
    content.insert("mac".into(), json!(mac));
    // When it was posted: the phone drops the buttons of an old push replayed later.
    content.insert("postedAt".into(), json!(crate::mailbox::now()));
    if let Some((nonce, instance)) = ask {
        content.insert("decisionNonce".into(), json!(nonce));
        content.insert("personInstance".into(), json!(instance));
    }
    fit(&mut content);
    let plaintext = Value::Object(content).to_string();
    let mut sealed: Vec<(String, Value)> = Vec::with_capacity(phones.len());
    for (phone, push_key) in phones {
        let Ok(key) = crate::seal::public_key_hex(push_key) else { continue };
        let Ok(boxed) =
            crate::seal::seal(&key, &crate::seal::push_context(mac, phone, event_id), plaintext.as_bytes())
        else {
            continue;
        };
        // The backend refuses a box over its limit, and with it the whole push.
        if boxed.len() > MAX_BOX_CHARS {
            tracing::warn!(
                phone,
                len = boxed.len(),
                "a sealed push is over the box limit; that phone gets the fixed banner"
            );
            continue;
        }
        let Some(sig) = identity.sign(&crate::seal::push_signature_message(mac, phone, event_id, &boxed))
        else {
            continue;
        };
        sealed.push((phone.clone(), json!({"box": boxed, "sig": sig})));
    }
    // Every paired phone has a key: the content never leaves in clear, even
    // when one box failed (that phone gets the fixed banner from the ids).
    let mut body: Map<String, Value> = if all_sealed {
        fields
            .iter()
            .filter(|(k, _)| ROUTING_FIELDS.contains(&k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    } else {
        fields.clone()
    };
    let mut batches = sealed.chunks(MAX_SEALED_PER_REQUEST);
    let boxes = |chunk: &[(String, Value)]| Value::Object(chunk.iter().cloned().collect());
    if let Some(first) = batches.next() {
        body.insert("sealed".into(), boxes(first));
    }
    // The phones the batches reach: the lead skips them, so each gets one push.
    let later: Vec<Value> =
        sealed.iter().skip(MAX_SEALED_PER_REQUEST).map(|(phone, _)| json!(phone)).collect();
    if !later.is_empty() {
        body.insert("batchedPhones".into(), Value::Array(later));
    }
    let mut bodies = vec![Value::Object(body)];
    for (index, chunk) in batches.enumerate() {
        // A batch's phones all have a box: the ids that route it are enough.
        let Value::Object(mut batch) = routing_only(event) else { continue };
        batch.insert("sealed".into(), boxes(chunk));
        batch.insert("batch".into(), json!(index + 1));
        bodies.push(Value::Object(batch));
    }
    bodies
}

/// Only the fields that route and coalesce `event`.
pub fn routing_only(event: &Value) -> Value {
    let Some(fields) = event.as_object() else { return event.clone() };
    Value::Object(
        fields
            .iter()
            .filter(|(k, _)| ROUTING_FIELDS.contains(&k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect(),
    )
}

/// What the notifier needs to seal.
pub struct Sealer {
    pub mac: String,
    pub identity: watch::Receiver<Option<MacIdentity>>,
    pub trust: watch::Receiver<Option<DeviceTrust>>,
    pub push_keys: Arc<PushKeys>,
    pub acpmux: AcpmuxTarget,
}

impl Sealer {
    /// The bodies to post for `event`, lead first (`sealed_bodies`): sealed
    /// when this Mac has its identity key and some paired phone a push key;
    /// else `event` as it is.
    pub async fn bodies(&self, event: Value) -> Vec<Value> {
        let identity = self.identity.borrow().clone();
        let trust = self.trust.borrow().clone();
        let Some(trust) = trust else { return vec![event] };
        let phones = self.push_keys.for_paired(&trust);
        if phones.is_empty() {
            return vec![event];
        }
        let all_sealed = phones.len() == trust.devices.len();
        let Some(identity) = identity else {
            // No key to seal with yet: never the content in clear for phones that expect boxes.
            return vec![if all_sealed { routing_only(&event) } else { event }];
        };
        let ask = match event.get("kind").and_then(Value::as_str) {
            Some("question" | "permission") => self.ask_secrets(&event).await,
            _ => None,
        };
        sealed_bodies(&event, &self.mac, &identity, &phones, all_sealed, ask)
    }

    /// The pending prompt's `decisionNonce` and `personInstance` (`_acpmux/info`).
    async fn ask_secrets(&self, event: &Value) -> Option<(String, String)> {
        let session = event.get("sessionId").and_then(Value::as_str)?;
        let permission = event.get("permissionId").and_then(Value::as_str)?;
        let ask = async {
            let mut socket = crate::services::connect_acpmux(&self.acpmux).await.ok()?;
            // acpmux answers nothing before `initialize` (PR B review, low).
            let initialize = json!({"jsonrpc": "2.0", "id": "cmux-mobile-seal-init", "method": "initialize",
                                    "params": {"protocolVersion": 1, "clientInfo": {"name": "cmux-mobile-host-seal", "version": "1"},
                                               "clientCapabilities": {}}});
            socket.send(Message::Text(initialize.to_string().into())).await.ok()?;
            let request = json!({"jsonrpc": "2.0", "id": "cmux-mobile-seal", "method": "_acpmux/info",
                                 "params": {"sessionId": session}});
            socket.send(Message::Text(request.to_string().into())).await.ok()?;
            while let Some(Ok(frame)) = socket.next().await {
                let Message::Text(text) = frame else { continue };
                let Ok(reply) = serde_json::from_str::<Value>(&text) else { continue };
                if reply.get("id") != Some(&json!("cmux-mobile-seal")) {
                    continue;
                }
                return ask_from_info(reply.get("result")?, permission);
            }
            None
        };
        tokio::time::timeout(std::time::Duration::from_secs(3), ask).await.ok().flatten()
    }
}

/// `(decisionNonce, personInstance)` of `permission` in an `_acpmux/info` result.
pub fn ask_from_info(info: &Value, permission: &str) -> Option<(String, String)> {
    let pending = info
        .get("pending")?
        .as_array()?
        .iter()
        .find(|p| p.get("permissionId").and_then(Value::as_str) == Some(permission))?;
    let nonce = pending.get("decisionNonce").and_then(Value::as_str)?;
    let instance =
        pending.get("personInstance").or_else(|| info.get("personInstance")).and_then(Value::as_str)?;
    Some((nonce.to_owned(), instance.to_owned()))
}

#[cfg(test)]
#[path = "sealed_notify_tests.rs"]
mod tests;
