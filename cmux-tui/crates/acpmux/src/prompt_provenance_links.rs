//! Reply links follow the daemon's sender projection. A display name can change or
//! identify more than one session, and a peer's tab is only known on its own machine.

use crate::store::SessionMeta;
use crate::workspace_roster::{agent_link, tab_link};
use cmux_json::JsonSet as _;
use serde_json::Value;

/// Use the native id that `acpmux resolve` looks up, even when the delivery is
/// journaled under a different acpmux id. The host may know only the latter at start.
pub(crate) fn attach(sender: &mut Value, meta: &SessionMeta) {
    let session = meta.agent_session_id.as_deref().unwrap_or(&meta.id);
    if let Some(link) = agent_link(&crate::web_modes::family_of(meta), session) {
        sender.set("agent_link", Value::String(link));
    }
    // Terminal and surface IDs need the app snapshot to identify their tab.
    if let Some(link) = meta.session_env.get("CMUX_TAB_ID").and_then(|id| tab_link(id)) {
        sender.set("tab_link", Value::String(link));
    }
}

/// Prefer the delivery's snapshot so replay and the inbox agree even after a move.
/// A forwarded message's original author is separate from its proven sender.
pub(super) fn inbox(record: &mut Value, id: &str, provenance: &Value, meta: Option<&SessionMeta>) {
    if let Some(sender) = provenance.pointer("/_acpmuxMessage/sender")
        && sender.get("sessionId").and_then(Value::as_str) == Some(id)
    {
        for key in ["agent_link", "tab_link"] {
            if let Some(link) = sender.get(key).and_then(Value::as_str) {
                record.set(key, Value::String(link.to_owned()));
            }
        }
    } else if let Some(meta) = meta.filter(|m| m.id == id) {
        attach(record, meta);
    }
}

/// An authenticated peer knows the native session id and tab. Retain only
/// canonical links for the sender that peer stamped, after wire validation.
/// A peer daemon's `messageSender` as this daemon records it: a valid display name only, none
/// without a name and session, and its agent link when the provenance names the same session.
pub(crate) fn peer(raw: &Value, provenance: Option<&Value>) -> Option<Value> {
    let mut sender: crate::protocol::MessageSender = serde_json::from_value(raw.clone()).ok()?;
    sender.display_name = sender.display_name.filter(|n| crate::session_handle::valid(n));
    if sender.name.is_empty() || sender.session_id.is_empty() {
        return None;
    }
    let mut sender = serde_json::to_value(sender).ok()?;
    copy_peer(&mut sender, raw, provenance);
    Some(sender)
}

pub(crate) fn copy_peer(sender: &mut Value, raw: &Value, provenance: Option<&Value>) {
    let (session, harness) = super::sender_of(provenance);
    if session.is_none() || session.as_deref() != sender["sessionId"].as_str() {
        return;
    }
    if let Some(link) = raw["agent_link"].as_str()
        && let Some((family, native)) =
            link.strip_prefix("cmux://agent/").and_then(|s| s.split_once('/'))
        && harness.as_deref() == Some(family)
        && agent_link(family, native).as_deref() == Some(link)
    {
        sender.set("agent_link", Value::String(link.to_owned()));
    }
    if let Some(link) = raw["tab_link"].as_str()
        && let Some(id) = link.strip_prefix("cmux://tab/")
        && tab_link(id).as_deref() == Some(link)
    {
        sender.set("tab_link", Value::String(link.to_owned()));
    }
}
