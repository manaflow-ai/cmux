//! The carrier grant: how a person's Mac proves itself to a Cloud machine's
//! session daemon over the relay carrier (design/cloud-carrier.md, "One
//! carrier", item 3).
//!
//! A grant is a compact JWS (`alg: EdDSA`, `typ: cmux-carrier+jwt`) signed by
//! the same Cloud keyset as the link token ([`crate::keyset`]). Its claims are
//! exactly:
//!
//! | claim | meaning |
//! |---|---|
//! | `iss` | the issuer this host trusts |
//! | `aud` | this machine's id |
//! | `team` | the team the machine belongs to |
//! | `sub` | the person the grant is for |
//! | `svc` | the cmux-remote service names the session may open |
//! | `nk` | base64url SHA-256 of the client's Noise static public key |
//! | `jti` | 16 random bytes, base64url |
//! | `iat`, `exp` | NumericDate seconds, `0 < exp - iat <= 300` |
//! | `vmk` | optional: `owner` when the person owns the machine, else `team` or absent |
//! | `chats` | optional: the acpmux sessions a teammate may reach, 1 to [`MAX_GRANT_CHATS`] names |
//! | `name` | optional: the person's display name, 1 to [`MAX_NAME_CHARS`] printable characters |
//!
//! `vmk` follows the link token's convention ([`VmKind`]): absent never means
//! owner, and an explicit `null` or another value is malformed. Only an
//! owner's grant reaches the machine's owner-only services (the desktop
//! socket, cmux-remote's `local-socket`).
//!
//! `chats` and `name` are for the acpmux service (cmux-remote's `acpmux`
//! bridge): a teammate's grant reaches only the chats it names, and acpmux
//! shows `name` (or `sub` without one) as the author of their prompts. Like
//! `vmk`, an explicit `null` is malformed; an owner's grant needs neither.
//!
//! The verifier checks the signature, every claim, that `nk` names the key
//! that just finished the Noise handshake, and that the `jti` was not spent.
//! A grant only admits a session: nothing here re-checks it afterwards, so an
//! established session outlives the grant's `exp`.
//!
//! `aud` and `team` must equal the machine id and team this verifier was
//! built with, which the daemon's owner reads from the machine's own bind
//! record, never from anything a client sends.
//!
//! Every physical link of one new session runs its own handshake and
//! presents the same grant. A `jti` may therefore be presented again only by
//! the same Noise key for the same link group (the daemon's digest of the
//! session, generation and connection attempt), and at most
//! [`MAX_PRESENTATIONS`] times; any other use is a replay. The daemon fences
//! generations, and once the session a link group formed registers, the
//! daemon seals that group ([`CarrierGrantVerifier::seal`]): it admits no
//! further link, also after the session closes. A resume of an admitted session needs no grant: the
//! daemon re-admits the same Noise key (cmux-remote `grant.rs`).

use std::borrow::Cow;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::Deserialize;
use sha2::{Digest as _, Sha256};

use crate::jws::{decode_jti, valid_keys, with_verified_claims};
use crate::keyset::Keyset;
use crate::token::{TokenRefusal, TokenRefused, VmKind};

/// The JWS `typ` of a carrier grant.
pub const GRANT_TYP: &str = "cmux-carrier+jwt";

/// The longest a grant may live (`exp - iat`), in seconds.
pub const MAX_GRANT_LIFETIME_SECS: u64 = 300;

/// The longest grant this verifier reads: room for [`MAX_GRANT_CHATS`]
/// chats of 128 bytes and a [`MAX_NAME_CHARS`] name of 4-byte characters,
/// base64url-encoded, within cmux-remote's 16 KiB handshake payload.
pub const MAX_GRANT_BYTES: usize = 16 * 1024 - 2 * 1024;

/// The most service names a grant may carry.
pub const MAX_GRANT_SERVICES: usize = 16;

/// The most unexpired spent grants held; past it new grants are refused
/// (never evict a live `jti`).
pub const MAX_SPENT_GRANTS: usize = 4096;

/// The most acpmux sessions a grant's `chats` may name.
pub const MAX_GRANT_CHATS: usize = 64;

/// The longest display `name`, in characters (acpmux's author name limit).
pub const MAX_NAME_CHARS: usize = 64;

/// The most handshakes one grant may admit: one per physical lane link of
/// one new session (cmux-remote has four lanes).
pub const MAX_PRESENTATIONS: u8 = 4;

const MAX_SAFE_INTEGER: u64 = 9_007_199_254_740_991;

/// A grant that passed every check.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CarrierGrant {
    pub team: String,
    /// The person (`sub`).
    pub subject: String,
    /// The `svc` names as signed; the daemon maps them to its services.
    pub services: Vec<String>,
    /// `exp`, NumericDate seconds. Informational: admission is the only use.
    pub expires_at: u64,
    /// `vmk` as signed; `None` when the grant has none.
    pub vm_kind: Option<VmKind>,
    /// `chats` as signed: the acpmux sessions a teammate may reach; `None`
    /// when the grant has none.
    pub chats: Option<Vec<String>>,
    /// `name` as signed: the person's display name, if the grant has one.
    pub name: Option<String>,
}

impl CarrierGrant {
    /// Whether the grant marks the person as the machine's owner.
    pub fn owner(&self) -> bool {
        self.vm_kind == Some(VmKind::Owner)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Claims<'a> {
    #[serde(borrow)]
    iss: Cow<'a, str>,
    #[serde(borrow)]
    aud: Cow<'a, str>,
    team: String,
    sub: String,
    svc: Vec<String>,
    #[serde(borrow)]
    nk: Cow<'a, str>,
    #[serde(borrow)]
    jti: Cow<'a, str>,
    iat: u64,
    exp: u64,
    #[serde(default, deserialize_with = "present_vm_kind")]
    vmk: Option<VmKind>,
    #[serde(default, deserialize_with = "present")]
    chats: Option<Vec<String>>,
    #[serde(default, deserialize_with = "present")]
    name: Option<String>,
}

/// A missing `vmk` is `None`; a present one must be a signed role (an
/// explicit `null` is malformed), as in the link token.
fn present_vm_kind<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<VmKind>, D::Error> {
    VmKind::deserialize(deserializer).map(Some)
}

/// A missing claim is `None`; a present one must have its type (an explicit
/// `null` is malformed).
fn present<'de, D: serde::Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(deserializer).map(Some)
}

struct Spent {
    noise_key: [u8; 32],
    link_group: [u8; 32],
    presentations: u8,
    /// The session this grant's link group formed has registered: no
    /// further presentation counts.
    sealed: bool,
}

struct State {
    keys: Keyset,
    spent: HashMap<[u8; 16], Spent>,
    /// Min-heap of `(exp, jti)` for amortized O(1) expiry pruning instead of O(N) map scans.
    expiry: BinaryHeap<Reverse<(u64, [u8; 16])>>,
    /// Unsealed spent JTIs per `link_group` so `seal()` is O(1) instead of O(N).
    by_group: HashMap<[u8; 32], Vec<[u8; 16]>>,
    /// The latest time the clock gave. Time never runs back for the
    /// verifier: a clock stepped backwards after a spent `jti` was purged
    /// must not make that grant valid again.
    high_water: u64,
}

impl State {
    fn purge_expired(&mut self, now: u64) {
        while let Some(&Reverse((exp, jti))) = self.expiry.peek() {
            if exp > now {
                break;
            }
            self.expiry.pop();
            if let Some(removed) = self.spent.remove(&jti)
                && !removed.sealed
                && let Some(group) = self.by_group.get_mut(&removed.link_group)
            {
                if let Some(pos) = group.iter().position(|id| *id == jti) {
                    group.swap_remove(pos);
                }
                if group.is_empty() {
                    self.by_group.remove(&removed.link_group);
                }
            }
        }
    }
}

type Clock = dyn Fn() -> Option<u64> + Send + Sync;

/// Verifies carrier grants for one machine. Keep one instance for the
/// daemon's lifetime so its replay history survives a keyset change.
pub struct CarrierGrantVerifier {
    issuer: String,
    machine: String,
    team: String,
    state: Mutex<State>,
    clock: Box<Clock>,
    replay_capacity: usize,
}

impl std::fmt::Debug for CarrierGrantVerifier {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("CarrierGrantVerifier")
            .field("issuer", &self.issuer)
            .field("machine", &self.machine)
            .field("team", &self.team)
            .finish_non_exhaustive()
    }
}

impl CarrierGrantVerifier {
    /// A verifier for grants from `issuer` with audience `machine` and team
    /// `team`, both from the machine's bind record. `clock` answers the
    /// current Unix time in seconds (`None` refuses every grant).
    pub fn new(
        issuer: impl Into<String>,
        machine: impl Into<String>,
        team: impl Into<String>,
        keys: Keyset,
        clock: impl Fn() -> Option<u64> + Send + Sync + 'static,
        replay_capacity: usize,
    ) -> Result<Self, TokenRefused> {
        let issuer = issuer.into();
        let machine = machine.into();
        let team = team.into();
        if issuer.is_empty()
            || machine.is_empty()
            || !name(&team)
            || !valid_keys(&keys)
            || !(1..=MAX_SPENT_GRANTS).contains(&replay_capacity)
        {
            return Err(TokenRefused::Invalid);
        }
        Ok(Self {
            issuer,
            machine,
            team,
            state: Mutex::new(State {
                keys,
                spent: HashMap::new(),
                expiry: BinaryHeap::new(),
                by_group: HashMap::new(),
                high_water: 0,
            }),
            clock: Box::new(clock),
            replay_capacity,
        })
    }

    /// [`CarrierGrantVerifier::new`] with the system clock.
    pub fn with_system_clock(
        issuer: impl Into<String>,
        machine: impl Into<String>,
        team: impl Into<String>,
        keys: Keyset,
    ) -> Result<Self, TokenRefused> {
        Self::new(
            issuer,
            machine,
            team,
            keys,
            || SystemTime::now().duration_since(UNIX_EPOCH).ok().map(|now| now.as_secs()),
            MAX_SPENT_GRANTS,
        )
    }

    /// The machine id grants must name as `aud`.
    pub fn machine(&self) -> &str {
        &self.machine
    }

    /// Install a refreshed keyset; spent grants stay spent.
    pub fn replace_keys(&self, keys: Keyset) -> Result<(), TokenRefused> {
        if !valid_keys(&keys) {
            return Err(TokenRefused::Invalid);
        }
        self.state.lock().map_err(|_| TokenRefused::Invalid)?.keys = keys;
        Ok(())
    }

    /// Check `token` for the client whose Noise handshake finished with
    /// `noise_key`, for the daemon's `link_group` (one new session's
    /// physical links). A refusal spends nothing.
    pub fn verify(
        &self,
        token: &str,
        noise_key: &[u8; 32],
        link_group: [u8; 32],
    ) -> Result<CarrierGrant, TokenRefusal> {
        self.verify_with(token, noise_key, link_group, |_| true)
    }

    /// [`Self::verify`], with the caller's own last check: a grant `accept`
    /// refuses (one naming no service this daemon serves) is refused as
    /// `no_known_service` before its `jti` is spent.
    pub fn verify_with(
        &self,
        token: &str,
        noise_key: &[u8; 32],
        link_group: [u8; 32],
        accept: impl FnOnce(&CarrierGrant) -> bool,
    ) -> Result<CarrierGrant, TokenRefusal> {
        use TokenRefused::{Expired, Invalid};
        let no = TokenRefusal::new;
        if token.is_empty() || token.len() > MAX_GRANT_BYTES {
            return Err(no(Invalid, "token_size"));
        }
        let clock = (self.clock)().ok_or(no(Invalid, "clock"))?;
        let mut state = self.state.lock().map_err(|_| no(Invalid, "state"))?;
        state.high_water = state.high_water.max(clock);
        let now = state.high_water;
        let (jti_raw, grant) = with_verified_claims(token, GRANT_TYP, &state.keys, |claims| {
            let c: Claims<'_> =
                serde_json::from_slice(claims).map_err(|_| no(Invalid, "claims_malformed"))?;
            if c.iss.as_ref() != self.issuer {
                return Err(TokenRefusal {
                    kind: Invalid,
                    reason: "issuer",
                    detail: Some(format!(
                        "expected {:?}, received {:?}",
                        self.issuer,
                        c.iss.chars().take(64).collect::<String>()
                    )),
                });
            }
            if c.aud.as_ref() != self.machine {
                return Err(no(Invalid, "audience"));
            }
            if c.team != self.team {
                return Err(no(Invalid, "team"));
            }
            if !name(&c.sub) {
                return Err(no(Invalid, "subject"));
            }
            if c.iat == 0 || c.iat > MAX_SAFE_INTEGER || c.exp > MAX_SAFE_INTEGER {
                return Err(no(Invalid, "claims_range"));
            }
            if c.iat > now {
                return Err(no(Invalid, "iat_in_future"));
            }
            if c.exp <= c.iat || c.exp.saturating_sub(c.iat) > MAX_GRANT_LIFETIME_SECS {
                return Err(no(Invalid, "lifetime"));
            }
            let Some(jti_raw) = decode_jti(&c.jti) else {
                return Err(no(Invalid, "jti"));
            };
            if c.chats.as_ref().is_some_and(|chats| {
                chats.is_empty()
                    || chats.len() > MAX_GRANT_CHATS
                    || !chats.iter().all(|chat| name(chat))
            }) {
                return Err(no(Invalid, "chats"));
            }
            if c.name.as_deref().is_some_and(|value| !display_name(value)) {
                return Err(no(Invalid, "name"));
            }
            if c.exp <= now {
                return Err(no(Expired, "token_expired"));
            }
            if !noise_key_matches(noise_key, &c.nk) {
                return Err(no(Invalid, "noise_key"));
            }
            if c.svc.is_empty()
                || c.svc.len() > MAX_GRANT_SERVICES
                || !c.svc.iter().all(|service| name(service))
            {
                return Err(no(Invalid, "services"));
            }
            Ok((
                jti_raw,
                CarrierGrant {
                    team: c.team,
                    subject: c.sub,
                    services: c.svc,
                    expires_at: c.exp,
                    vm_kind: c.vmk,
                    chats: c.chats,
                    name: c.name,
                },
            ))
        })?;
        if !accept(&grant) {
            return Err(no(Invalid, "no_known_service"));
        }
        state.purge_expired(now);
        match state.spent.get_mut(&jti_raw) {
            Some(spent)
                if !spent.sealed
                    && spent.noise_key == *noise_key
                    && spent.link_group == link_group
                    && spent.presentations < MAX_PRESENTATIONS =>
            {
                spent.presentations = spent.presentations.saturating_add(1);
            }
            Some(_) => return Err(TokenRefused::Replayed.into()),
            None => {
                if state.spent.len() >= self.replay_capacity {
                    return Err(TokenRefused::ReplayCapacity.into());
                }
                state.spent.insert(
                    jti_raw,
                    Spent { noise_key: *noise_key, link_group, presentations: 1, sealed: false },
                );
                state.expiry.push(Reverse((grant.expires_at, jti_raw)));
                state.by_group.entry(link_group).or_default().push(jti_raw);
            }
        }
        Ok(grant)
    }

    /// The session `link_group` was presenting for has registered: the
    /// grants spent in it admit no further link, so closing that session
    /// and presenting the same grant again opens nothing.
    pub fn seal(&self, link_group: [u8; 32]) {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(jtis) = state.by_group.remove(&link_group) {
            for jti in jtis {
                if let Some(spent) = state.spent.get_mut(&jti) {
                    spent.sealed = true;
                }
            }
        }
    }
}

/// Checks `nk == noise_key_digest(noise_key)` using a 43-byte stack buffer (zero heap alloc).
#[inline]
fn noise_key_matches(noise_key: &[u8; 32], nk: &str) -> bool {
    if nk.len() != 43 {
        return false;
    }
    let digest = Sha256::digest(noise_key);
    let mut encoded = [0u8; 43];
    URL_SAFE_NO_PAD.encode_slice(digest, &mut encoded) == Ok(43) && nk.as_bytes() == encoded
}

/// The `nk` claim for a Noise static public key: base64url (no padding) of
/// its SHA-256.
pub fn noise_key_digest(noise_key: &[u8; 32]) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(noise_key))
}

/// A team, person or service name: 1 to 128 of `A-Z a-z 0-9 . _ -`. No `:`,
/// so a device id built from it parses back unambiguously.
fn name(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// A display name: 1 to [`MAX_NAME_CHARS`] characters, none of them a
/// control or bidirectional formatting character, and not only spaces.
fn display_name(value: &str) -> bool {
    let mut count = 0usize;
    let mut has_non_space = false;
    for c in value.chars() {
        count = count.saturating_add(1);
        if count > MAX_NAME_CHARS
            || c.is_control()
            || matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        {
            return false;
        }
        if !c.is_whitespace() {
            has_non_space = true;
        }
    }
    count >= 1 && has_non_space
}

#[cfg(test)]
#[path = "carrier_grant_tests.rs"]
mod tests;
