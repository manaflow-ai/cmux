//! Freestyle wake (hq docs/design/autocloud-hub.md, "Freestyle wake"): when a Connect that asked
//! for a wake targets a slot that was registered here and has gone (its machine paused), the
//! relay asks the platform to resume the machine, then waits up to the RFD 0063 bound for the
//! slot to register again before it allocates as usual.
//!
//! The relay holds no provider key and cannot map a slot to a machine: it POSTs the slot and the
//! client's verified Connect ticket to `CMUX_RELAY_WAKE_URL`, signed with its own ticket key
//! (`x-cmux-relay-signature`, hex HMAC-SHA256 of the body), and the platform resumes the machine.
//!
//! Only an explicit `wake: true` on the Connect starts one; the dialer sets it only while a
//! message waits (acpmux `peer_wanted.rs`, `PAUSING_NOTE`), so a registration, a lease sweep or a
//! routine reconnect never keeps a VM awake.

use std::sync::Arc;
use std::time::{Duration, Instant};

use hmac::{Hmac, Mac};
use sha2::Sha256;

use super::RelayState;

/// How long a slot that went away is remembered as wakeable.
pub(super) const GONE_REMEMBERED: Duration = Duration::from_secs(24 * 60 * 60);
const WAKE_REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
pub(super) const SIGNATURE_HEADER: &str = "x-cmux-relay-signature";

/// Asks something to resume the machine behind a slot. Fire and forget: the relay learns the
/// machine is back when its daemon registers again.
pub(crate) trait Waker: Send + Sync {
    fn wake(&self, slot: &str, ticket: &str);
}

pub(super) struct HttpWaker {
    url: String,
    hmac: Option<Hmac<Sha256>>,
    issuer: String,
    client: reqwest::Client,
    tasks: cmux_scope::Scope,
}

impl HttpWaker {
    pub(super) fn new(url: String, secret: Vec<u8>, issuer: String) -> anyhow::Result<Self> {
        // The operator named this host (`CMUX_RELAY_WAKE_URL`), so the egress gate lets it pass.
        cmux_egress::allow_named(&url);
        let client = cmux_egress::client_builder("cmux_relay::wake")
            .timeout(WAKE_REQUEST_TIMEOUT)
            .build()?;
        let hmac = <Hmac<Sha256> as Mac>::new_from_slice(&secret).ok();
        Ok(Self { url, hmac, issuer, client, tasks: cmux_scope::Scope::new("cmux_relay::wake") })
    }
}

#[derive(serde::Serialize)]
struct WakeBody<'a> {
    issuer: &'a str,
    slot: &'a str,
    ticket: &'a str,
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

fn hex_lower_32(digest: &[u8]) -> String {
    let mut out = String::with_capacity(digest.len().saturating_mul(2));
    for &byte in digest {
        let hi = usize::from(byte >> 4);
        let lo = usize::from(byte & 0x0f);
        if let (Some(&h), Some(&l)) = (HEX_LOWER.get(hi), HEX_LOWER.get(lo)) {
            out.push(char::from(h));
            out.push(char::from(l));
        }
    }
    out
}

fn is_json_plain_ascii(s: &str) -> bool {
    s.bytes().all(|b| (0x20..0x7f).contains(&b) && b != b'"' && b != b'\\')
}

fn encode_wake_body(issuer: &str, slot: &str, ticket: &str) -> Vec<u8> {
    if is_json_plain_ascii(issuer) && is_json_plain_ascii(slot) && is_json_plain_ascii(ticket) {
        let cap = 36_usize
            .saturating_add(issuer.len())
            .saturating_add(slot.len())
            .saturating_add(ticket.len());
        let mut body = Vec::with_capacity(cap);
        body.extend_from_slice(b"{\"issuer\":\"");
        body.extend_from_slice(issuer.as_bytes());
        body.extend_from_slice(b"\",\"slot\":\"");
        body.extend_from_slice(slot.as_bytes());
        body.extend_from_slice(b"\",\"ticket\":\"");
        body.extend_from_slice(ticket.as_bytes());
        body.extend_from_slice(b"\"}");
        return body;
    }
    serde_json::to_vec(&WakeBody { issuer, slot, ticket }).unwrap_or_default()
}

fn signed_body_with_mac(
    hmac: Option<&Hmac<Sha256>>,
    slot: &str,
    ticket: &str,
    issuer: &str,
) -> (Vec<u8>, String) {
    let body = encode_wake_body(issuer, slot, ticket);
    let Some(template) = hmac else {
        return (body, String::new());
    };
    let mut mac = template.clone();
    mac.update(&body);
    let signature = hex_lower_32(&mac.finalize().into_bytes());
    (body, signature)
}

/// The wake request body and its signature header value.
#[cfg(test)]
pub(super) fn signed_body(
    secret: &[u8],
    slot: &str,
    ticket: &str,
    issuer: &str,
) -> (Vec<u8>, String) {
    let hmac = <Hmac<Sha256> as Mac>::new_from_slice(secret).ok();
    signed_body_with_mac(hmac.as_ref(), slot, ticket, issuer)
}

impl Waker for HttpWaker {
    fn wake(&self, slot: &str, ticket: &str) {
        let (body, signature) =
            signed_body_with_mac(self.hmac.as_ref(), slot, ticket, &self.issuer);
        let request = self
            .client
            .post(&self.url)
            .header("content-type", "application/json")
            .header(SIGNATURE_HEADER, signature)
            .body(body);
        self.tasks.spawn_named("wake-request", async move {
            match request.send().await {
                Ok(response) if response.status().is_success() => {}
                Ok(response) => {
                    eprintln!("cmux-relay: wake request answered {}", response.status());
                }
                Err(error) => eprintln!("cmux-relay: wake request failed: {error}"),
            }
        });
    }
}

pub(super) fn build(config: &super::RelayConfig) -> anyhow::Result<Option<Arc<dyn Waker>>> {
    let (Some(url), Some(secret)) = (&config.wake_url, &config.ticket_secret) else {
        return Ok(None);
    };
    Ok(Some(Arc::new(HttpWaker::new(url.clone(), secret.clone(), config.ticket_issuer.clone())?)))
}

/// Remembers that `slot`'s registration ended while its daemon was not lapsed: its machine may be
/// paused, so a Connect that asks may wake it. Bounded by `max_slots`.
pub(super) fn remember_gone(state: &mut RelayState, slot: String, now: Instant, max_slots: usize) {
    if state.gone.len() >= max_slots && !state.gone.contains_key(&slot) {
        state.gone.retain(|_, at| now.saturating_duration_since(*at) < GONE_REMEMBERED);
        if state.gone.len() >= max_slots {
            return;
        }
    }
    state.gone.insert(slot, now);
}

pub(super) fn expire(state: &mut RelayState, now: Instant, wait: Duration) {
    state.gone.retain(|_, at| now.saturating_duration_since(*at) < GONE_REMEMBERED);
    state.wake_sent.retain(|_, at| now.saturating_duration_since(*at) < wait);
}

/// Under the state lock: whether a wake request should go out for `slot` now. True only for a
/// slot that is gone (not registered, not lapsed) and has had no request in the last `wait`, so
/// concurrent Connects send one request.
pub(super) fn claim_wake(
    state: &mut RelayState,
    slot: &str,
    now: Instant,
    wait: Duration,
) -> WakeDecision {
    let registered = state.controls.get(slot).is_some_and(|control| control.deadline > now);
    if registered {
        return WakeDecision::Online;
    }
    if !state.gone.contains_key(slot) || state.lapsed.contains_key(slot) {
        return WakeDecision::NotWakeable;
    }
    match state.wake_sent.get(slot) {
        Some(at) if now.saturating_duration_since(*at) < wait => WakeDecision::Waiting,
        _ => {
            state.wake_sent.insert(slot.to_owned(), now);
            WakeDecision::Send
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum WakeDecision {
    Online,
    NotWakeable,
    /// Another Connect already asked; wait with it.
    Waiting,
    Send,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signed_body_matches_json_dom_bytes_and_lowercase_hex_hmac() {
        let (body, signature) = signed_body(
            b"0123456789abcdef0123456789abcdef",
            "slot/\"a\"",
            "v2.payload.sig",
            "cmux-relay",
        );
        let expected_body = serde_json::to_vec(&serde_json::json!({
            "slot": "slot/\"a\"",
            "ticket": "v2.payload.sig",
            "issuer": "cmux-relay",
        }))
        .unwrap();
        assert_eq!(body, expected_body);
        assert_eq!(signature.len(), 64);
        assert!(signature.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));

        let mut mac =
            <Hmac<Sha256> as Mac>::new_from_slice(b"0123456789abcdef0123456789abcdef").unwrap();
        mac.update(&expected_body);
        let expected_sig: String =
            mac.finalize().into_bytes().iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(signature, expected_sig);
    }
}
