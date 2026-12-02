//! How a relay's refusals and failures read (split from `relay.rs`): which codes are
//! authentication, which are retryable, and the words a dial shows for each.

use cmux_remote_protocol::VERSION_INCOMPATIBLE;

use super::{LinkError, ProviderError};

pub(super) fn relay_authentication_error(code: &str) -> bool {
    matches!(code, "unauthorized" | "invalid-ticket" | "ticket-expired" | "registration-expired")
}

/// A Connect refused for its credential: the ticket (`relay_authentication_error`) or the
/// CarrierGrant beside it (cmux-platform `workers/cmux-remote-relay/src/grant.rs`
/// `GrantRefusal::code`: spent on this lane already, out of lanes, expired, not the ticket's, or
/// missing). A fresh ticket and grant cure each, and the dial's next attempt fetches both
/// afresh, so the refusal is a retryable carrier failure ([`relay_credential_rejection`]); a relay
/// with no grant keyset (`grant-unverifiable`) is not cured by one and stays terminal.
pub(super) fn relay_credential_refusal(code: &str) -> bool {
    relay_authentication_error(code)
        || matches!(code, "grant-replayed" | "grant-expired" | "grant-rejected" | "grant-required")
}

pub(super) fn relay_carrier_error(message: impl Into<String>) -> ProviderError {
    ProviderError::Link(LinkError::Transport(message.into()))
}

pub(super) fn relay_operation_rejection(
    code: &str,
    retryable: bool,
    retryable_message: &'static str,
) -> ProviderError {
    if retryable && !relay_authentication_error(code) {
        relay_unavailable(retryable_message, code)
    } else {
        relay_rejection(code)
    }
}

pub(super) fn relay_reconnect_error(
    control_error: &ProviderError,
    reconnect_error: ProviderError,
) -> ProviderError {
    let message =
        format!("relay control failed ({control_error}); reconnect failed: {reconnect_error}");
    if reconnect_error.is_retryable_carrier_failure() {
        relay_carrier_error(message)
    } else {
        ProviderError::Transport(message)
    }
}

/// The relay's code for a slot whose daemon's ticket ran out with no renewal: the machine's
/// relay credential is unavailable (its mint is down or stalled).
pub(super) const RELAY_CREDENTIAL_UNAVAILABLE: &str = "credential-unavailable";

/// A retryable refusal, naming the relay's error code: a short word the
/// relay sets (`slot-busy`), kept only when it looks like one. A lapsed
/// registration (`credential-unavailable`) leads with that reason, the words a
/// link's offline reason is read from (acpmux `peer_carrier::reason`), so the
/// dial says why the machine is offline instead of reading as still connecting.
pub(super) fn relay_unavailable(message: &str, code: &str) -> ProviderError {
    if code == RELAY_CREDENTIAL_UNAVAILABLE {
        return relay_carrier_error(format!(
            "{RELAY_CREDENTIAL_UNAVAILABLE}: the machine's relay ticket expired and was not \
             renewed (relay code {RELAY_CREDENTIAL_UNAVAILABLE})"
        ));
    }
    relay_carrier_error(format!("{message} (relay code {})", sanitize_relay_code(code)))
}

/// `relay_unavailable` with the relay's own message after the code, so a refusal says which limit it hit (a
/// `slot-circuit-capacity` refusal names the live or rate limit and its counts). The message is shown only when
/// it is short printable ASCII; the code stays in its `(relay code ...)` parenthetical for parsers.
pub(super) fn relay_unavailable_detail(message: &str, code: &str, detail: &str) -> ProviderError {
    let error = relay_unavailable(message, code);
    match (error, sanitize_relay_detail(detail)) {
        (ProviderError::Link(LinkError::Transport(text)), Some(detail)) => {
            relay_carrier_error(format!("{text}: {detail}"))
        }
        (error, _) => error,
    }
}

pub(super) fn sanitize_relay_detail(detail: &str) -> Option<&str> {
    let detail = detail.trim();
    (!detail.is_empty()
        && detail.len() <= 200
        && detail.bytes().all(|b| b.is_ascii_graphic() || b == b' '))
    .then_some(detail)
}

/// A relay's error code as shown: a short word as is, anything else `other`.
pub(super) fn sanitize_relay_code(code: &str) -> &str {
    let word = code.len() <= 32
        && !code.is_empty()
        && code.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if word { code } else { "other" }
}

/// The relay's typed refusal of this build's remote protocol (hq RFD 0224): kept with its code and
/// its "update <side>" words, never folded into a generic rejection. No redial cures it.
pub(super) fn relay_version_refusal(message: &str) -> ProviderError {
    ProviderError::Transport(format!("{VERSION_INCOMPATIBLE}: {message}"))
}

/// A Connect refused for its ticket or grant ([`relay_credential_refusal`]): retryable, so the
/// dial's next attempt asks the platform for a fresh pair inside the dial's own deadline instead
/// of failing the dial (cloud-link-connect-production, 2026-11-30 09:55Z: dial 19 of both runners
/// ended on its second attempt's refusal, as did dials 16-19 of the Mac's 2026-11-29 22:05Z run).
pub(super) fn relay_credential_rejection(code: &str) -> ProviderError {
    relay_carrier_error(format!(
        "relay refused the connection's credential (relay code {})",
        sanitize_relay_code(code)
    ))
}

/// A refusal no retry here cures, naming the relay's code (`sanitize_relay_code`): production
/// probes showed only "relay rejected the authenticated operation" (cloud-link-connect, 2026-11-30
/// 09:55Z, both runners' dial 19), and the production relay's own log lines are not readable, so
/// the dial's error is the only place the code can show.
pub(super) fn relay_rejection(code: &str) -> ProviderError {
    ProviderError::Transport(format!(
        "relay rejected the authenticated operation (relay code {})",
        sanitize_relay_code(code)
    ))
}
