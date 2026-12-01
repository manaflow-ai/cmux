//! Our own relay as a second link relay (RFD 0164 B7 / CF3): a `cmux-relay` serving the
//! LinkRelay join (`GET /v1/relay/<session>?deviceId=`, `cmux-relay --link-relay`) beside the
//! Cloudflare one, so a link still comes up when Cloudflare's relay cannot be reached.
//!
//! Off by default: [`urls`] is empty unless [`URLS_ENV`] names one or more relay base URLs
//! (comma separated) or a host sets them with [`set_urls`]. With none, every join is what it
//! was: one dial to the endpoint's own base URL. With some, a join races the endpoint's base
//! URL first and each of these after a short stagger ([`super::dial::relay::RelayRung::join`]),
//! and the first relay to admit the device carries the link.
//!
//! Both ends must land on the same relay: each side races the same list in the same order, so
//! when Cloudflare's relay is down for both they both fall through to ours. When only one side
//! cannot reach it, the side that joined ours says which in its `wg-relay` cue (`relayUrl`):
//! the peer's next join races that one first, and a peer already held on the service's relay
//! moves there (between two of ours, the Mac follows the phone). A URL not on this side's own
//! list is ignored.

use std::sync::{LazyLock, RwLock};

/// Relay base URLs to race after the endpoint's own (`https://relay.example,https://...`).
/// Unset or empty: off.
pub const URLS_ENV: &str = "CMUX_MOBILE_OWN_RELAY_URLS";

static FROM_ENV: LazyLock<Vec<String>> =
    LazyLock::new(|| parse(&std::env::var(URLS_ENV).unwrap_or_default()));
static OVERRIDE: RwLock<Option<Vec<String>>> = RwLock::new(None);

/// The relay URLs a join races after its endpoint's own: [`set_urls`] when a host set them,
/// else [`URLS_ENV`]. Empty (the default): off.
pub fn urls() -> Vec<String> {
    match OVERRIDE.read().map(|guard| guard.clone()) {
        Ok(Some(urls)) => urls,
        _ => FROM_ENV.clone(),
    }
}

/// Set this process's own relay URLs (`None`: back to [`URLS_ENV`]; an empty list: off).
pub fn set_urls(urls: Option<Vec<String>>) {
    if let Ok(mut guard) = OVERRIDE.write() {
        *guard = urls;
    }
}

/// A comma-separated list, blanks dropped.
pub fn parse(text: &str) -> Vec<String> {
    text.split(',').map(str::trim).filter(|url| !url.is_empty()).map(str::to_owned).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_list_parses_and_blanks_are_off() {
        assert!(parse("").is_empty());
        assert!(parse(" , ").is_empty());
        assert_eq!(parse("https://a, wss://b:8443"), vec!["https://a", "wss://b:8443"]);
    }
}
