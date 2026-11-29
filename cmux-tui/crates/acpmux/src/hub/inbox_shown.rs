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
        _ => (target.clone(), target),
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
mod tests {
    use super::super::display_sender;
    use super::*;
    /// An authenticated sender whose label is its name reads as the name alone: `NAME (label: NAME)`
    /// read as an address an agent replied to and bounced (2026-11-29, leo-relay). A label that is
    /// not the name still shows, and the shown string maps back to the address it decorates; a
    /// self-declared label never does.
    #[test]
    fn a_shown_sender_is_its_address_or_maps_back_to_it() {
        let name = "lane-host-b/start-matrix-phone";
        let sender = json!({"label": name, "labelDeclared": true, "authenticated": true});
        assert_eq!(display_sender(&sender, name), name);
        let other = json!({"label": "Riley", "labelDeclared": true, "authenticated": true});
        let shown = display_sender(&other, name);
        assert_eq!(shown, format!("{name} (label: Riley)"));
        assert_eq!(address_of_shown(&shown), Some(name));
        assert_eq!(address_of_shown(&format!("{name} (label: {name})")), Some(name));
        assert_eq!(address_of_shown(name), None);
        assert_eq!(address_of_shown("dot (self-declared, unauthenticated)"), None);
        assert_eq!(address_of_shown(" (label: x)"), None);
    }
}
