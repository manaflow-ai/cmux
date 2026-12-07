//! How an inbox's shown sender maps back to an address. A label that is the name itself is shown
//! as the name alone (`display_sender_name`): `NAME (label: NAME)` reads as an address and is none.

use serde_json::{Value, json};

use super::relayed_name;

/// The address an authenticated sender's shown name decorates: `HOST/NAME (label: L)` is this
/// daemon's text around the session's address (`display_sender_name`), never a part of it, and
/// an agent that replies to the name its inbox showed sends to that whole string (2026-11-29,
/// leo-relay's reply to `lane-host-b/... (label: ...)` bounced `mesh.unknown_recipient`).
/// None when `shown` carries no such suffix. A self-declared label is never mapped: it is no
/// address this daemon vouched for.
pub(crate) fn address_of_shown(shown: &str) -> Option<&str> {
    let (address, _) = shown.strip_suffix(')')?.rsplit_once(" (label: ")?;
    (!address.is_empty() && !address.contains(' ')).then_some(address)
}

/// A send's target as asked, and the address it goes to: an inbox-shown sender
/// (`HOST/NAME (label: L)`) that names no session here goes to the address it decorates, and
/// `request.sessionId` says so; the answer reports the change (`redirectedFrom`).
pub(crate) fn readdress(
    hub: &crate::hub::Hub,
    request: &mut Value,
    target: String,
) -> (String, String) {
    match address_of_shown(&target) {
        Some(address) if hub.resolve(&target).is_err() => {
            let address = address.to_owned();
            if let Some(slot) = request.get_mut("sessionId") {
                *slot = json!(address);
            }
            (target, address)
        }
        _ => match claimed_harness_label(&target) {
            Some((host, id)) if hub.resolve(&target).is_err() => {
                match own_session_of_label(hub, host, id) {
                    Some(address) => {
                        note_for_subagent(request, &target);
                        if let Some(slot) = request.get_mut("sessionId") {
                            *slot = json!(address);
                        }
                        (target, address)
                    }
                    None => (target.clone(), target),
                }
            }
            _ => (target.clone(), target),
        },
    }
}

/// `(host, id8)` of a sender label `acpmux send` made for an agent harness's own shell
/// (`cli/sender.rs` `harness_name`): `Claude Code on HOST \u{b7} 1a2b3c4d`. A claimed label, never
/// an address: a Claude Code subagent signs as its lead's conversation, so a reply to it goes to
/// the lead, marked as for that subagent ([`note_for_subagent`]).
pub(crate) fn claimed_harness_label(shown: &str) -> Option<(&str, &str)> {
    let (head, id) = shown.rsplit_once(" \u{b7} ")?;
    let (_, host) = head.rsplit_once(" on ")?;
    let id_ok = id.len() >= 6 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-');
    (id_ok && !host.is_empty() && !host.contains(' ')).then_some((host, id))
}

fn own_session_of_label(hub: &crate::hub::Hub, host: &str, id: &str) -> Option<String> {
    if !super::own_host::is_own_machine_name(host) {
        return None;
    }
    hub.session_by_claude_prefix(id).map(|s| s.id.clone())
}

/// Tells the lead's chat the message was meant for the subagent that signed as `label`.
fn note_for_subagent(request: &mut Value, label: &str) {
    let note = format!(
        "[for the subagent that signed as \"{label}\"; it is a helper of this session, which reads it if that subagent has ended]\n\n"
    );
    let Some(blocks) = request.get_mut("prompt").and_then(Value::as_array_mut) else { return };
    if let Some(text) = blocks
        .iter_mut()
        .find(|b| b.get("type").and_then(Value::as_str) == Some("text"))
        .and_then(|b| b.get_mut("text"))
    {
        if let Some(old) = text.as_str() {
            *text = json!(format!("{note}{old}"));
        }
    }
}

pub(super) fn display_sender_name(sender: &Value, fallback: &str) -> String {
    if let Some(name) = relayed_name(sender) {
        return name;
    }
    let label = sender.get("label").and_then(Value::as_str).filter(|v| !v.is_empty());
    let declared = sender.get("labelDeclared").and_then(Value::as_bool) == Some(true);
    let authenticated = sender.get("authenticated").and_then(Value::as_bool) == Some(true);
    // A name this host's sender token proved (`sender_token.rs`) is no self-declared label.
    let token = sender.get(crate::sender_token::VERIFIED_BY_KEY).and_then(Value::as_str)
        == Some(crate::sender_token::VERIFIED_BY);
    match (label, declared, authenticated) {
        (Some(label), true, false) if token => label.to_owned(),
        (Some(label), true, false) => format!("{label} (self-declared, unauthenticated)"),
        (Some(label), true, true) if fallback.is_empty() || label == fallback => label.to_owned(),
        (Some(label), true, true) => format!("{fallback} (label: {label})"),
        // A session with a given name reads by it, with the name it was known by
        // (`Mango · HOST/NAME`, `prompt_provenance::display_label`).
        _ => crate::prompt_provenance::display_label(
            sender.get("displayName").and_then(Value::as_str),
            fallback,
        ),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "inbox_shown_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
mod claimed_label_tests {
    use super::claimed_harness_label;

    #[test]
    fn a_harness_sender_label_gives_its_host_and_conversation() {
        assert_eq!(
            claimed_harness_label("Claude Code on cosmic-gray \u{b7} b8f1cc08"),
            Some(("cosmic-gray", "b8f1cc08"))
        );
        assert_eq!(claimed_harness_label("Claude Code on h"), None);
        assert_eq!(claimed_harness_label("Claude Code on a b \u{b7} b8f1cc08"), None);
        assert_eq!(claimed_harness_label("Codex on h \u{b7} xyz"), None);
        assert_eq!(claimed_harness_label("host/abc (label: x)"), None);
    }
}
