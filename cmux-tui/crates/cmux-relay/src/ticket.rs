use std::fmt;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use cmux_remote_protocol::{CircuitId, LaneToken, RelayPermission, RelayRole, RelayTicketClaims};
use hmac::{Hmac, Mac};
use sha2::Sha256;

const SIGNED_TICKET_PREFIX: &str = "v2";
const OPAQUE_TICKET_PREFIX: &str = "o2";
const DEFAULT_ISSUER: &str = "cmux-relay";
const MINIMUM_SECRET_BYTES: usize = 32;
const MAXIMUM_TICKET_BYTES: usize = 4 * 1024;
const OPAQUE_CAPABILITY_BYTES: usize = 32;
const MAXIMUM_SCOPE_BYTES: usize = 256;
const STACK_PAYLOAD_DECODE_BYTES: usize = 1024;
const STACK_SIGNATURE_DECODE_BYTES: usize = 96;

type HmacSha256 = Hmac<Sha256>;

/// Ticket equality without an early exit on the first differing byte (the
/// length is not secret). Register and join tickets are compared with it.
/// `black_box` keeps the compiler from turning the fold into an early exit.
pub(crate) fn tickets_equal(left: &str, right: &str) -> bool {
    left.len() == right.len()
        && std::hint::black_box(
            left.bytes()
                .zip(right.bytes())
                .fold(0_u8, |acc, (a, b)| std::hint::black_box(acc | (a ^ b))),
        ) == 0
}

#[derive(Clone)]
pub struct TicketAuthority {
    issuer: String,
    secret: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct TicketExpectation<'a> {
    pub permission: RelayPermission,
    pub role: RelayRole,
    pub slot: &'a str,
    pub circuit: Option<&'a CircuitId>,
    pub lane: Option<&'a LaneToken>,
    pub generation: Option<u64>,
    pub require_route_binding: bool,
}

impl TicketAuthority {
    pub fn open() -> Self {
        // DEFAULT_ISSUER passes validate_issuer (a unit test checks it).
        Self { issuer: DEFAULT_ISSUER.into(), secret: None }
    }

    pub fn open_with_issuer(issuer: String) -> Result<Self, TicketError> {
        validate_issuer(&issuer)?;
        Ok(Self { issuer, secret: None })
    }

    pub fn hmac(secret: Vec<u8>) -> Result<Self, TicketError> {
        Self::hmac_with_issuer(secret, DEFAULT_ISSUER.into())
    }

    pub fn hmac_with_issuer(secret: Vec<u8>, issuer: String) -> Result<Self, TicketError> {
        validate_issuer(&issuer)?;
        if secret.len() < MINIMUM_SECRET_BYTES {
            return Err(TicketError::InvalidSecret);
        }
        Ok(Self { issuer, secret: Some(secret) })
    }

    pub fn from_optional_secret(
        secret: Option<Vec<u8>>,
        issuer: String,
    ) -> Result<Self, TicketError> {
        match secret {
            Some(secret) => Self::hmac_with_issuer(secret, issuer),
            None => Self::open_with_issuer(issuer),
        }
    }

    pub fn issuer(&self) -> &str {
        &self.issuer
    }

    pub const fn uses_hmac(&self) -> bool {
        self.secret.is_some()
    }

    pub fn issue(&self, claims: &RelayTicketClaims) -> Result<String, TicketError> {
        let secret = self.secret.as_ref().ok_or(TicketError::SigningDisabled)?;
        validate_issuable_claims(claims, &self.issuer)?;
        let json = serde_json::to_vec(claims).map_err(|_| TicketError::Claims)?;
        let mut mac = HmacSha256::new_from_slice(secret).map_err(|_| TicketError::InvalidSecret)?;
        mac.update(&claims.signing_payload());
        let digest = mac.finalize().into_bytes();
        let encoded_payload_len = base64::encoded_len(json.len(), false).unwrap_or(0);
        let encoded_sig_len = base64::encoded_len(digest.len(), false).unwrap_or(43);
        let mut ticket = String::with_capacity(
            SIGNED_TICKET_PREFIX
                .len()
                .saturating_add(2)
                .saturating_add(encoded_payload_len)
                .saturating_add(encoded_sig_len),
        );
        ticket.push_str(SIGNED_TICKET_PREFIX);
        ticket.push('.');
        URL_SAFE_NO_PAD.encode_string(&json, &mut ticket);
        ticket.push('.');
        URL_SAFE_NO_PAD.encode_string(digest, &mut ticket);
        Ok(ticket)
    }

    pub fn issue_join_capability(&self, claims: &RelayTicketClaims) -> Result<String, TicketError> {
        if self.uses_hmac() {
            return self.issue(claims);
        }
        validate_issuable_claims(claims, &self.issuer)?;
        if claims.permission != RelayPermission::Join {
            return Err(TicketError::Scope);
        }
        let mut capability = [0_u8; OPAQUE_CAPABILITY_BYTES];
        getrandom::fill(&mut capability).map_err(|_| TicketError::RandomnessUnavailable)?;
        let encoded_len = base64::encoded_len(capability.len(), false).unwrap_or(43);
        let mut ticket = String::with_capacity(
            OPAQUE_TICKET_PREFIX.len().saturating_add(1).saturating_add(encoded_len),
        );
        ticket.push_str(OPAQUE_TICKET_PREFIX);
        ticket.push('.');
        URL_SAFE_NO_PAD.encode_string(capability, &mut ticket);
        Ok(ticket)
    }

    pub(crate) fn verify_provider(
        &self,
        ticket: &str,
        expected: TicketExpectation<'_>,
        now: SystemTime,
    ) -> Result<Option<RelayTicketClaims>, TicketError> {
        if !matches!(expected.permission, RelayPermission::Register | RelayPermission::Connect) {
            return Err(TicketError::Scope);
        }
        if self.secret.is_none() {
            if ticket.is_empty() {
                return Err(TicketError::Empty);
            }
            if ticket.len() > MAXIMUM_TICKET_BYTES {
                return Err(TicketError::Encoding);
            }
            return Ok(None);
        }
        self.verify_signed(ticket, expected, now).map(Some)
    }

    pub(crate) fn verify_join(
        &self,
        ticket: &str,
        expected: TicketExpectation<'_>,
        now: SystemTime,
    ) -> Result<Option<RelayTicketClaims>, TicketError> {
        if expected.permission != RelayPermission::Join || !expected.require_route_binding {
            return Err(TicketError::Scope);
        }
        if self.secret.is_none() {
            return Ok(None);
        }
        self.verify_signed(ticket, expected, now).map(Some)
    }

    fn verify_signed(
        &self,
        ticket: &str,
        expected: TicketExpectation<'_>,
        now: SystemTime,
    ) -> Result<RelayTicketClaims, TicketError> {
        let secret = self.secret.as_ref().ok_or(TicketError::SigningDisabled)?;
        if ticket.len() > MAXIMUM_TICKET_BYTES {
            return Err(TicketError::Encoding);
        }
        let mut fields = ticket.split('.');
        if fields.next() != Some(SIGNED_TICKET_PREFIX) {
            return Err(TicketError::Encoding);
        }
        let payload = fields.next().ok_or(TicketError::Encoding)?;
        let signature = fields.next().ok_or(TicketError::Encoding)?;
        if fields.next().is_some() {
            return Err(TicketError::Encoding);
        }
        let mut payload_stack = [0_u8; STACK_PAYLOAD_DECODE_BYTES];
        let payload_heap;
        let payload_bytes: &[u8] = if base64::decoded_len_estimate(payload.len())
            <= payload_stack.len()
        {
            let decoded_len = URL_SAFE_NO_PAD
                .decode_slice(payload, &mut payload_stack)
                .map_err(|_| TicketError::Encoding)?;
            payload_stack.get(..decoded_len).ok_or(TicketError::Encoding)?
        } else {
            payload_heap = URL_SAFE_NO_PAD.decode(payload).map_err(|_| TicketError::Encoding)?;
            &payload_heap
        };
        let claims: RelayTicketClaims =
            serde_json::from_slice(payload_bytes).map_err(|_| TicketError::Claims)?;
        validate_claim_shape(&claims, &self.issuer)?;
        let mut signature_stack = [0_u8; STACK_SIGNATURE_DECODE_BYTES];
        let signature_heap;
        let signature_bytes: &[u8] =
            if base64::decoded_len_estimate(signature.len()) <= signature_stack.len() {
                let decoded_len = URL_SAFE_NO_PAD
                    .decode_slice(signature, &mut signature_stack)
                    .map_err(|_| TicketError::Encoding)?;
                signature_stack.get(..decoded_len).ok_or(TicketError::Encoding)?
            } else {
                signature_heap =
                    URL_SAFE_NO_PAD.decode(signature).map_err(|_| TicketError::Encoding)?;
                &signature_heap
            };
        let mut mac = HmacSha256::new_from_slice(secret).map_err(|_| TicketError::InvalidSecret)?;
        mac.update(&claims.signing_payload());
        mac.verify_slice(signature_bytes).map_err(|_| TicketError::InvalidSignature)?;

        let now = now.duration_since(UNIX_EPOCH).map_err(|_| TicketError::InvalidClock)?.as_secs();
        if claims.expires_at_unix <= now {
            return Err(TicketError::Expired);
        }
        if !claims.is_temporally_valid_at(now) {
            return Err(TicketError::Claims);
        }
        if !scope_matches(&claims, expected) {
            return Err(TicketError::Scope);
        }
        Ok(claims)
    }
}

fn validate_issuer(issuer: &str) -> Result<(), TicketError> {
    if !valid_scope_component(issuer) { Err(TicketError::InvalidIssuer) } else { Ok(()) }
}

fn validate_claim_shape(
    claims: &RelayTicketClaims,
    expected_issuer: &str,
) -> Result<(), TicketError> {
    if claims.version != RelayTicketClaims::VERSION {
        return Err(TicketError::UnsupportedVersion);
    }
    if claims.issuer != expected_issuer
        || !valid_scope_component(&claims.slot)
        || claims.issued_at_unix == 0
        || claims.expires_at_unix == 0
    {
        return Err(TicketError::Claims);
    }
    if claims.circuit.as_ref().is_some_and(|value| !valid_scope_component(&value.0))
        || claims.lane.as_ref().is_some_and(|value| !valid_scope_component(&value.0))
    {
        return Err(TicketError::Claims);
    }
    match claims.permission {
        RelayPermission::Register => {
            if claims.role != RelayRole::Daemon
                || claims.circuit.is_some()
                || claims.lane.is_some()
                || claims.generation.is_some()
            {
                return Err(TicketError::Claims);
            }
        }
        RelayPermission::Connect => {
            if claims.role != RelayRole::Client || claims.circuit.is_some() {
                return Err(TicketError::Claims);
            }
        }
        RelayPermission::Join => {
            if claims.circuit.is_none() || claims.lane.is_none() || claims.generation.is_none() {
                return Err(TicketError::Claims);
            }
        }
    }
    Ok(())
}

fn validate_issuable_claims(
    claims: &RelayTicketClaims,
    expected_issuer: &str,
) -> Result<(), TicketError> {
    validate_claim_shape(claims, expected_issuer)?;
    if !claims.has_valid_lifetime() {
        return Err(TicketError::Claims);
    }
    Ok(())
}

fn valid_scope_component(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAXIMUM_SCOPE_BYTES
        && !value.bytes().any(|byte| matches!(byte, b'\n' | b'\r'))
}

fn scope_matches(claims: &RelayTicketClaims, expected: TicketExpectation<'_>) -> bool {
    if claims.permission != expected.permission
        || claims.role != expected.role
        || claims.slot != expected.slot
    {
        return false;
    }
    let circuit_matches = optional_scope_matches(claims.circuit.as_ref(), expected.circuit);
    let lane_matches = optional_scope_matches(claims.lane.as_ref(), expected.lane);
    let generation_matches = match claims.generation {
        Some(claimed) => Some(claimed) == expected.generation,
        None => !expected.require_route_binding,
    };
    circuit_matches
        && lane_matches
        && generation_matches
        && (!expected.require_route_binding
            || (claims.circuit.is_some() && claims.lane.is_some() && claims.generation.is_some()))
}

fn optional_scope_matches<T: PartialEq>(claimed: Option<&T>, expected: Option<&T>) -> bool {
    match claimed {
        Some(claimed) => Some(claimed) == expected,
        None => true,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TicketError {
    Empty,
    Encoding,
    Claims,
    Expired,
    InvalidSignature,
    InvalidSecret,
    InvalidIssuer,
    InvalidClock,
    UnsupportedVersion,
    SigningDisabled,
    RandomnessUnavailable,
    Scope,
}

impl fmt::Display for TicketError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Empty => "relay ticket is empty",
            Self::Encoding => "relay ticket encoding is invalid",
            Self::Claims => "relay ticket claims are invalid",
            Self::Expired => "relay ticket has expired",
            Self::InvalidSignature => "relay ticket signature is invalid",
            Self::InvalidSecret => "relay HMAC secret must contain at least 32 bytes",
            Self::InvalidIssuer => {
                "relay ticket issuer must contain 1 to 256 bytes without newline"
            }
            Self::InvalidClock => "system clock cannot represent a relay ticket expiry",
            Self::UnsupportedVersion => "relay ticket claims version is unsupported",
            Self::SigningDisabled => "relay ticket signing is not configured",
            Self::RandomnessUnavailable => "secure randomness is unavailable",
            Self::Scope => "relay ticket does not authorize this operation",
        })
    }
}

impl std::error::Error for TicketError {}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn sample_claims(now_unix: u64, slot: &str) -> RelayTicketClaims {
        RelayTicketClaims {
            version: RelayTicketClaims::VERSION,
            issuer: DEFAULT_ISSUER.into(),
            permission: RelayPermission::Register,
            role: RelayRole::Daemon,
            slot: slot.into(),
            circuit: None,
            lane: None,
            generation: None,
            issued_at_unix: now_unix,
            expires_at_unix: now_unix.saturating_add(60),
            grant: None,
            region: None,
            home: None,
        }
    }

    #[test]
    fn issue_and_verify_signed_covers_stack_and_heap_paths_and_error_parity() {
        let authority =
            TicketAuthority::hmac(b"0123456789abcdef0123456789abcdef".to_vec()).unwrap();
        let now_unix = 1_700_000_000_u64;
        let now = UNIX_EPOCH + Duration::from_secs(now_unix);
        let claims = sample_claims(now_unix, "slot-fast");
        let ticket = authority.issue(&claims).unwrap();
        assert!(ticket.starts_with("v2."));

        let expectation = TicketExpectation {
            permission: RelayPermission::Register,
            role: RelayRole::Daemon,
            slot: "slot-fast",
            circuit: None,
            lane: None,
            generation: None,
            require_route_binding: false,
        };
        let verified = authority.verify_provider(&ticket, expectation, now).unwrap().unwrap();
        assert_eq!(verified.slot, "slot-fast");

        // Wrong-length valid-base64 signature must still yield InvalidSignature, not Encoding.
        let mut parts = ticket.split('.');
        let prefix = parts.next().unwrap();
        let payload = parts.next().unwrap();
        let short_sig = format!("{prefix}.{payload}.{}", URL_SAFE_NO_PAD.encode([1_u8; 16]));
        assert_eq!(
            authority.verify_provider(&short_sig, expectation, now).unwrap_err(),
            TicketError::InvalidSignature
        );
        let long_sig = format!("{prefix}.{payload}.{}", URL_SAFE_NO_PAD.encode([2_u8; 128]));
        assert_eq!(
            authority.verify_provider(&long_sig, expectation, now).unwrap_err(),
            TicketError::InvalidSignature
        );
        let bad_sig = format!("{prefix}.{payload}.***invalid***");
        assert_eq!(
            authority.verify_provider(&bad_sig, expectation, now).unwrap_err(),
            TicketError::Encoding
        );

        // Open join capability uses o2.<43 base64url chars>.
        let open = TicketAuthority::open();
        let join_claims = RelayTicketClaims {
            version: RelayTicketClaims::VERSION,
            issuer: DEFAULT_ISSUER.into(),
            permission: RelayPermission::Join,
            role: RelayRole::Client,
            slot: "slot-fast".into(),
            circuit: Some(CircuitId("circ-1".into())),
            lane: Some(LaneToken("lane-1".into())),
            generation: Some(1),
            issued_at_unix: now_unix,
            expires_at_unix: now_unix.saturating_add(30),
            grant: None,
            region: None,
            home: None,
        };
        let opaque = open.issue_join_capability(&join_claims).unwrap();
        assert!(opaque.starts_with("o2."));
        assert_eq!(opaque.len(), 3 + 43);
    }
}
