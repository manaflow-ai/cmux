//! How an inbox's shown sender maps back to an address. A label that is the name itself is shown
//! as the name alone (`display_sender_name`): `NAME (label: NAME)` reads as an address and is none.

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
