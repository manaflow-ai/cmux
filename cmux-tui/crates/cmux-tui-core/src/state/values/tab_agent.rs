//! Who is in a tab, at the top of its `extra`: `extra.agent`.
//!
//! Leo, 2026-12-12: "you guys should be able to lookup and see everybody else. if you cant, that's
//! a miss in the product". A conversation tab's binding was buried at
//! `extra.conversation.agent_session` and carried no link, so `tab.list` could not say which agent
//! sits in which tab. Every public tab value passes through `merge_tab_extra`, so a tab list, a tab
//! get, a snapshot and a journal upsert all carry the same `extra.agent`. It lives in `extra`
//! because released SDKs refuse unknown top-level tab fields (the topology `legacy_schema` test).

use serde_json::{Map, Value, json};

/// A harness or session token that can sit in a link path: lowercase letters, digits, `-`, `.`,
/// `_`, `:`; anything else (a slash, a query) gets no link rather than a wrong one.
fn link_token(text: &str, max: usize) -> bool {
    !text.is_empty()
        && text.len() <= max
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"-._:".contains(&b))
}

/// The `extra.agent` of a conversation tab whose state fields are `fields`, or `None` for a tab
/// that is no agent chat (a browser, a page, a conversation of the chat store).
///
/// `bound` is whether a session sits there: a New Tab chat that has not started yet is listed
/// with `bound: false` so a roster shows the open, empty agent tab. Links use `cmux://`, which
/// every build opens (`cmux_action_catalog::deep_link::web::app_link`).
pub(super) fn tab_agent(tab_id: &str, fields: &Map<String, Value>) -> Option<Value> {
    let agent = fields.get("conversation")?.get("agent_session")?;
    let text = |key: &str| agent.get(key).and_then(Value::as_str).filter(|s| !s.is_empty());
    let session = text("session").map(|s| s.strip_prefix("acp:").unwrap_or(s));
    let harness = text("harness");
    let agent_link = harness
        .zip(session)
        .filter(|(h, s)| link_token(h, 64) && link_token(s, 256))
        .map(|(h, s)| format!("cmux://agent/{h}/{s}"));
    Some(json!({
        "session": session,
        "harness": harness,
        "host": text("host"),
        "host_name": text("host_name"),
        "bound": session.is_some(),
        "agent_link": agent_link,
        "tab_link": link_token(tab_id, 64).then(|| format!("cmux://tab/{tab_id}")),
    }))
}

#[cfg(test)]
#[path = "tab_agent_tests.rs"]
mod tests;
