use std::fmt;
use std::io;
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
/// `base64::decoded_len_estimate(MAXIMUM_TICKET_BYTES)` = `(4096 / 4 + 1) * 3` = 3075.
const MAX_DECODED_PAYLOAD_STACK: usize = 3080;
const JSON_STACK_BYTES: usize = 1024;
const HMAC_TAG_BYTES: usize = 32;
const HMAC_TAG_B64_BYTES: usize = 43;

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

struct StackOrVec {
    stack: [u8; JSON_STACK_BYTES],
    len: usize,
    heap: Option<Vec<u8>>,
}
impl StackOrVec {
    const fn new() -> Self {
        Self { stack: [0_u8; JSON_STACK_BYTES], len: 0, heap: None }
    }
    fn as_slice(&self) -> &[u8] {
        self.heap.as_deref().unwrap_or_else(|| self.stack.get(..self.len).unwrap_or_default())
    }
    fn push(&mut self, bytes: &[u8]) {
        let _ = io::Write::write(self, bytes);
    }
}
impl io::Write for StackOrVec {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if let Some(vec) = &mut self.heap {
            vec.extend_from_slice(buf);
            return Ok(buf.len());
        }
        let next = self.len.saturating_add(buf.len());
        if let Some(dst) = self.stack.get_mut(self.len..next) {
            dst.copy_from_slice(buf);
            self.len = next;
        } else {
            let mut vec = Vec::with_capacity(next);
            vec.extend_from_slice(self.stack.get(..self.len).unwrap_or_default());
            vec.extend_from_slice(buf);
            self.heap = Some(vec);
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn format_u64_stack(buf: &mut [u8; 20], mut value: u64) -> &[u8] {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(value % 10).unwrap_or(0));
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    buf.get(pos..).unwrap_or_default()
}

fn is_json_plain_ascii(s: &str) -> bool {
    s.bytes().all(|b| (0x20..0x7f).contains(&b) && b != b'"' && b != b'\\')
}

fn push_opt_json_str(buf: &mut StackOrVec, key: &[u8], val: Option<&str>) {
    buf.push(key);
    match val {
        Some(s) => {
            buf.push(b"\"");
            buf.push(s.as_bytes());
            buf.push(b"\"");
        }
        None => buf.push(b"null"),
    }
}

fn encode_claims_json(buf: &mut StackOrVec, claims: &RelayTicketClaims) -> Result<(), TicketError> {
    let circuit = claims.circuit.as_ref().map(|v| v.0.as_str());
    let lane = claims.lane.as_ref().map(|v| v.0.as_str());
    let all_plain = [
        Some(claims.issuer.as_str()),
        Some(claims.slot.as_str()),
        circuit,
        lane,
        claims.grant.as_deref(),
        claims.region.as_deref(),
        claims.home.as_deref(),
    ]
    .into_iter()
    .flatten()
    .all(is_json_plain_ascii);
    if !all_plain {
        return serde_json::to_writer(buf, claims).map_err(|_| TicketError::Claims);
    }
    let mut num = [0_u8; 20];
    let perm: &[u8] = match claims.permission {
        RelayPermission::Register => b"register",
        RelayPermission::Connect => b"connect",
        RelayPermission::Join => b"join",
    };
    let role: &[u8] = match claims.role {
        RelayRole::Daemon => b"daemon",
        RelayRole::Client => b"client",
    };
    buf.push(b"{\"version\":");
    buf.push(format_u64_stack(&mut num, u64::from(claims.version)));
    buf.push(b",\"issuer\":\"");
    buf.push(claims.issuer.as_bytes());
    buf.push(b"\",\"permission\":\"");
    buf.push(perm);
    buf.push(b"\",\"role\":\"");
    buf.push(role);
    buf.push(b"\",\"slot\":\"");
    buf.push(claims.slot.as_bytes());
    push_opt_json_str(buf, b"\",\"circuit\":", circuit);
    push_opt_json_str(buf, b",\"lane\":", lane);
    buf.push(b",\"generation\":");
    match claims.generation {
        Some(g) => buf.push(format_u64_stack(&mut num, g)),
        None => buf.push(b"null"),
    }
    buf.push(b",\"issued_at_unix\":");
    buf.push(format_u64_stack(&mut num, claims.issued_at_unix));
    buf.push(b",\"expires_at_unix\":");
    buf.push(format_u64_stack(&mut num, claims.expires_at_unix));
    for (k, v) in [
        (b",\"grant\":\"".as_slice(), &claims.grant),
        (b",\"region\":\"", &claims.region),
        (b",\"home\":\"", &claims.home),
    ] {
        if let Some(s) = v {
            buf.push(k);
            buf.push(s.as_bytes());
            buf.push(b"\"");
        }
    }
    buf.push(b"}");
    Ok(())
}

/// Streams the exact byte sequence of [`RelayTicketClaims::signing_payload`] into `mac`
/// via one stack buffer, eliminating intermediate `String`/`Vec<u8>` allocations and
/// per-field `mac.update` calls.
fn update_signing_payload(mac: &mut HmacSha256, claims: &RelayTicketClaims) {
    let permission: &[u8] = match claims.permission {
        RelayPermission::Register => b"register",
        RelayPermission::Connect => b"connect",
        RelayPermission::Join => b"join",
    };
    let role: &[u8] = match claims.role {
        RelayRole::Daemon => b"daemon",
        RelayRole::Client => b"client",
    };
    let mut num = [0_u8; 20];
    let mut buf = StackOrVec::new();
    buf.push(b"cmux-relay-ticket-v2");
    for part in [
        format_u64_stack(&mut num, u64::from(claims.version)),
        claims.issuer.as_bytes(),
        permission,
        role,
        claims.slot.as_bytes(),
        claims.circuit.as_ref().map_or(b"".as_slice(), |v| v.0.as_bytes()),
        claims.lane.as_ref().map_or(b"".as_slice(), |v| v.0.as_bytes()),
    ] {
        buf.push(b"\n");
        buf.push(part);
    }
    buf.push(b"\n");
    if let Some(g) = claims.generation {
        buf.push(format_u64_stack(&mut num, g));
    }
    buf.push(b"\n");
    buf.push(format_u64_stack(&mut num, claims.issued_at_unix));
    buf.push(b"\n");
    buf.push(format_u64_stack(&mut num, claims.expires_at_unix));
    if let Some(grant) = &claims.grant {
        buf.push(b"\ngrant:");
        buf.push(grant.as_bytes());
    }
    if let Some(region) = &claims.region {
        buf.push(b"\nregion:");
        buf.push(region.as_bytes());
    }
    mac.update(buf.as_slice());
}

#[derive(Clone)]
pub struct TicketAuthority {
    issuer: String,
    hmac: Option<HmacSha256>,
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
        Self { issuer: DEFAULT_ISSUER.into(), hmac: None }
    }

    pub fn open_with_issuer(issuer: String) -> Result<Self, TicketError> {
        validate_issuer(&issuer)?;
        Ok(Self { issuer, hmac: None })
    }
    pub fn hmac(secret: Vec<u8>) -> Result<Self, TicketError> {
        Self::hmac_with_issuer(secret, DEFAULT_ISSUER.into())
    }
    pub fn hmac_with_issuer(secret: Vec<u8>, issuer: String) -> Result<Self, TicketError> {
        validate_issuer(&issuer)?;
        if secret.len() < MINIMUM_SECRET_BYTES {
            return Err(TicketError::InvalidSecret);
        }
        let hmac = HmacSha256::new_from_slice(&secret).map_err(|_| TicketError::InvalidSecret)?;
        Ok(Self { issuer, hmac: Some(hmac) })
    }
    pub fn from_optional_secret(
        secret: Option<Vec<u8>>,
        issuer: String,
    ) -> Result<Self, TicketError> {
        match secret {
            Some(s) => Self::hmac_with_issuer(s, issuer),
            None => Self::open_with_issuer(issuer),
        }
    }
    pub fn issuer(&self) -> &str {
        &self.issuer
    }
    pub const fn uses_hmac(&self) -> bool {
        self.hmac.is_some()
    }

    pub fn issue(&self, claims: &RelayTicketClaims) -> Result<String, TicketError> {
        let template = self.hmac.as_ref().ok_or(TicketError::SigningDisabled)?;
        validate_issuable_claims(claims, &self.issuer)?;
        let mut json_buf = StackOrVec::new();
        encode_claims_json(&mut json_buf, claims)?;
        let json = json_buf.as_slice();
        let payload_b64_len = base64::encoded_len(json.len(), false).unwrap_or(0);
        let total = SIGNED_TICKET_PREFIX
            .len()
            .saturating_add(2)
            .saturating_add(payload_b64_len)
            .saturating_add(HMAC_TAG_B64_BYTES);
        let mut out = String::with_capacity(total);
        out.push_str(SIGNED_TICKET_PREFIX);
        out.push('.');
        URL_SAFE_NO_PAD.encode_string(json, &mut out);
        out.push('.');
        let mut mac = template.clone();
        update_signing_payload(&mut mac, claims);
        let tag = mac.finalize().into_bytes();
        URL_SAFE_NO_PAD.encode_string(tag, &mut out);
        Ok(out)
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
        let mut out = String::with_capacity(
            OPAQUE_TICKET_PREFIX.len().saturating_add(1).saturating_add(HMAC_TAG_B64_BYTES),
        );
        out.push_str(OPAQUE_TICKET_PREFIX);
        out.push('.');
        URL_SAFE_NO_PAD.encode_string(capability, &mut out);
        Ok(out)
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
        if self.hmac.is_none() {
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
        if self.hmac.is_none() {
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
        let template = self.hmac.as_ref().ok_or(TicketError::SigningDisabled)?;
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
        let mut payload_buf = [0_u8; MAX_DECODED_PAYLOAD_STACK];
        let payload_len = URL_SAFE_NO_PAD
            .decode_slice(payload, &mut payload_buf)
            .map_err(|_| TicketError::Encoding)?;
        let claims: RelayTicketClaims =
            serde_json::from_slice(payload_buf.get(..payload_len).unwrap_or_default())
                .map_err(|_| TicketError::Claims)?;
        validate_claim_shape(&claims, &self.issuer)?;
        let mut sig_buf = [0_u8; 64];
        let sig_len = if signature.len() <= 80 {
            URL_SAFE_NO_PAD
                .decode_slice(signature, &mut sig_buf)
                .map_err(|_| TicketError::Encoding)?
        } else {
            let decoded = URL_SAFE_NO_PAD.decode(signature).map_err(|_| TicketError::Encoding)?;
            if decoded.len() != HMAC_TAG_BYTES {
                return Err(TicketError::InvalidSignature);
            }
            if let Some(dst) = sig_buf.get_mut(..HMAC_TAG_BYTES) {
                dst.copy_from_slice(&decoded);
            }
            HMAC_TAG_BYTES
        };
        let mut mac = template.clone();
        update_signing_payload(&mut mac, &claims);
        mac.verify_slice(sig_buf.get(..sig_len).unwrap_or_default())
            .map_err(|_| TicketError::InvalidSignature)?;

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
        || claims.circuit.as_ref().is_some_and(|v| !valid_scope_component(&v.0))
        || claims.lane.as_ref().is_some_and(|v| !valid_scope_component(&v.0))
    {
        return Err(TicketError::Claims);
    }
    let bad = match claims.permission {
        RelayPermission::Register => {
            claims.role != RelayRole::Daemon
                || claims.circuit.is_some()
                || claims.lane.is_some()
                || claims.generation.is_some()
        }
        RelayPermission::Connect => claims.role != RelayRole::Client || claims.circuit.is_some(),
        RelayPermission::Join => {
            claims.circuit.is_none() || claims.lane.is_none() || claims.generation.is_none()
        }
    };
    if bad { Err(TicketError::Claims) } else { Ok(()) }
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
    claimed.is_none_or(|c| Some(c) == expected)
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
