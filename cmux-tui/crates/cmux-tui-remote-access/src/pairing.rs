use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::net::IpAddr;
use std::sync::Mutex;
use std::sync::mpsc::{Receiver, SyncSender, sync_channel};
use std::time::{Duration, Instant};

use base64::Engine;

const CHALLENGE_TTL: Duration = Duration::from_secs(60);
const CREDENTIAL_TTL: Duration = Duration::from_secs(8 * 60 * 60);
const RATE_WINDOW: Duration = Duration::from_secs(60);
const MAX_REQUESTS_PER_WINDOW: usize = 5;
const MAX_PENDING: usize = 16;
const MAX_CREDENTIALS: usize = 64;
/// A page credential (`issue`) is for one WebSocket handshake that follows at once.
const PAGE_CREDENTIAL_TTL: Duration = Duration::from_secs(120);
const MAX_PAGE_CREDENTIALS: usize = 16;
/// Page-bound credentials (`issue_for_page`) have their own bound: any trusted local
/// process may ask for one, so they never evict the verified app's own.
const MAX_SCOPED_PAGE_CREDENTIALS: usize = 16;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingChallenge {
    pub id: u64,
    pub code: String,
    pub peer: String,
    pub expires_in: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PairingDecision {
    Approved { credential: String },
    Denied,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PairingError {
    RateLimited,
    AlreadyPending,
    Busy,
    RandomnessUnavailable,
}

impl PairingError {
    pub fn code(self) -> &'static str {
        match self {
            Self::RateLimited => "rate_limited",
            Self::AlreadyPending => "already_pending",
            Self::Busy => "busy",
            Self::RandomnessUnavailable => "unavailable",
        }
    }
}

impl fmt::Display for PairingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            // retry-prompt-ok: a rate limit the person must wait out (5 a minute per address).
            Self::RateLimited => {
                "too many pairing requests from this address (5 a minute); try again in a minute"
            }
            Self::AlreadyPending => "a pairing request from this address is already pending",
            Self::Busy => "too many pairing requests are pending",
            Self::RandomnessUnavailable => "secure randomness is unavailable",
        })
    }
}

struct PendingPairing {
    challenge: PairingChallenge,
    peer: IpAddr,
    expires_at: Instant,
    response: SyncSender<PairingDecision>,
}

struct Credential {
    value: String,
    expires_at: Instant,
    /// A page credential bound to one page (`issue_for_page`): it admits only
    /// a handshake whose Origin names that page, and never as the person.
    page: Option<String>,
}

/// What a presented credential is (`authenticate_for`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CredentialMatch {
    /// No credential of this store.
    None,
    /// An approved pairing, or the verified app's own page credential: the person.
    Person,
    /// A page credential bound to the handshake's page: that page only, not the person.
    Page,
}

#[derive(Default)]
struct PairingState {
    pending: HashMap<u64, PendingPairing>,
    recent: HashMap<IpAddr, VecDeque<Instant>>,
    credentials: VecDeque<Credential>,
    /// Single-use page credentials (`issue`), kept apart so they never evict a pairing.
    page_credentials: VecDeque<Credential>,
    /// Single-use page-bound credentials (`issue_for_page`), apart from both.
    scoped_page_credentials: VecDeque<Credential>,
}

/// The broker's clock (an injected one in tests, so expiry needs no sleep).
type Clock = Box<dyn Fn() -> Instant + Send + Sync>;

pub struct PairingBroker {
    state: Mutex<PairingState>,
    clock: Clock,
}

impl PairingBroker {
    // Move-only crate split: `new` became pub for core; a Default impl would be a new API.
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self { state: Mutex::new(PairingState::default()), clock: Box::new(Instant::now) }
    }

    /// A broker on an injected clock (tests of expiry without sleeps).
    #[cfg(any(test, feature = "test-support"))]
    pub fn with_clock(clock: impl Fn() -> Instant + Send + Sync + 'static) -> Self {
        Self { state: Mutex::new(PairingState::default()), clock: Box::new(clock) }
    }

    pub fn begin(
        &self,
        peer: IpAddr,
    ) -> Result<(PairingChallenge, Receiver<PairingDecision>), PairingError> {
        let now = (self.clock)();
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::prune(&mut state, now);
        if state.pending.values().any(|request| request.peer == peer) {
            return Err(PairingError::AlreadyPending);
        }
        if state.pending.len() >= MAX_PENDING {
            return Err(PairingError::Busy);
        }
        {
            let recent = state.recent.entry(peer).or_default();
            while recent.front().is_some_and(|created| now.duration_since(*created) >= RATE_WINDOW)
            {
                recent.pop_front();
            }
            if recent.len() >= MAX_REQUESTS_PER_WINDOW {
                return Err(PairingError::RateLimited);
            }
        }

        let id = loop {
            let candidate = random_u64()?;
            if candidate != 0 && !state.pending.contains_key(&candidate) {
                break candidate;
            }
        };
        let number = random_u64()? % 1_000_000;
        let code = format_pairing_code(number);
        let challenge = PairingChallenge {
            id,
            code,
            peer: peer.to_string(),
            expires_in: CHALLENGE_TTL.as_secs(),
        };
        // A pairing request produces exactly one decision, so a one-slot
        // bounded channel prevents abandoned requests from growing memory
        // without changing delivery semantics.
        let (tx, rx) = sync_channel(1);
        state.recent.entry(peer).or_default().push_back(now);
        state.pending.insert(
            id,
            PendingPairing {
                challenge: challenge.clone(),
                peer,
                expires_at: now.checked_add(CHALLENGE_TTL).unwrap_or(now),
                response: tx,
            },
        );
        Ok((challenge, rx))
    }

    pub fn respond(&self, id: u64, approve: bool) -> bool {
        self.respond_after(id, approve, |_| Ok(())).ok().flatten().is_some()
    }

    /// Run a durable commit while this exact pending request is reserved,
    /// then publish the decision. Credential allocation happens before the
    /// commit, and every step after it succeeds is infallible.
    pub fn respond_after<R>(
        &self,
        id: u64,
        approve: bool,
        commit: impl FnOnce(&PairingChallenge) -> anyhow::Result<R>,
    ) -> anyhow::Result<Option<R>> {
        let now = (self.clock)();
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::prune(&mut state, now);
        let Some(challenge) = state.pending.get(&id).map(|request| request.challenge.clone())
        else {
            return Ok(None);
        };
        let credential = if approve {
            Some(random_credential().map_err(|error| anyhow::anyhow!(error.to_string()))?)
        } else {
            None
        };
        if credential.is_some() {
            state.credentials.try_reserve(1).map_err(|error| {
                anyhow::anyhow!("could not reserve pairing credential: {error}")
            })?;
        }
        let committed = commit(&challenge)?;
        let Some(request) = state.pending.remove(&id) else {
            return Ok(None);
        };
        let decision = if let Some(value) = credential {
            state.credentials.push_back(Credential {
                value: value.clone(),
                expires_at: now.checked_add(CREDENTIAL_TTL).unwrap_or(now),
                page: None,
            });
            while state.credentials.len() > MAX_CREDENTIALS {
                state.credentials.pop_front();
            }
            PairingDecision::Approved { credential: value }
        } else {
            PairingDecision::Denied
        };
        // The requesting connection may already be gone. A nonblocking send
        // keeps the pairing mutex available even if its receiver stopped
        // polling; the decision is advisory because resolution is already
        // authoritative and the credential remains valid.
        let _ = request.response.try_send(decision);
        Ok(Some(committed))
    }

    /// A credential the verified app asks for its own page (`page-credential`):
    /// single use, for the WebSocket handshake that follows at once (2 min),
    /// in its own bounded store so it never evicts an approved pairing.
    pub fn issue(&self) -> Result<(String, u64), PairingError> {
        self.issue_page_credential(None)
    }

    /// A page credential bound to `page` (`page-credential {page}`): single
    /// use and 2 min like `issue`, in a bounded store of its own, but it admits
    /// only a handshake whose Origin names `page` and never as the person.
    pub fn issue_for_page(&self, page: &str) -> Result<(String, u64), PairingError> {
        self.issue_page_credential(Some(page.to_owned()))
    }

    fn issue_page_credential(&self, page: Option<String>) -> Result<(String, u64), PairingError> {
        let now = (self.clock)();
        let value = random_credential()?;
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::prune(&mut state, now);
        let (store, bound) = if page.is_some() {
            (&mut state.scoped_page_credentials, MAX_SCOPED_PAGE_CREDENTIALS)
        } else {
            (&mut state.page_credentials, MAX_PAGE_CREDENTIALS)
        };
        store.push_back(Credential {
            value: value.clone(),
            expires_at: now.checked_add(PAGE_CREDENTIAL_TTL).unwrap_or(now),
            page,
        });
        while store.len() > bound {
            store.pop_front();
        }
        Ok((value, PAGE_CREDENTIAL_TTL.as_secs()))
    }

    pub fn cancel(&self, id: u64) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .pending
            .remove(&id)
            .is_some()
    }

    pub fn authenticate(&self, provided: &str) -> bool {
        self.authenticate_for(provided, None) == CredentialMatch::Person
    }

    /// Checks `provided` for a handshake whose Origin names `handshake_page`
    /// (none: no page Origin). A page credential is used up by any match,
    /// even one this handshake may not use.
    pub fn authenticate_for(
        &self,
        provided: &str,
        handshake_page: Option<&str>,
    ) -> CredentialMatch {
        let now = (self.clock)();
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::prune_credentials(&mut state, now);
        if state
            .credentials
            .iter()
            .any(|credential| constant_time_eq(provided.as_bytes(), credential.value.as_bytes()))
        {
            return CredentialMatch::Person;
        }
        // A page credential authenticates one handshake, then it is gone.
        let matches = |credential: &Credential| {
            constant_time_eq(provided.as_bytes(), credential.value.as_bytes())
        };
        if let Some(index) = state.page_credentials.iter().position(matches) {
            state.page_credentials.remove(index);
            return CredentialMatch::Person;
        }
        let Some(index) = state.scoped_page_credentials.iter().position(matches) else {
            return CredentialMatch::None;
        };
        match state.scoped_page_credentials.remove(index).and_then(|credential| credential.page) {
            Some(page) if handshake_page == Some(page.as_str()) => CredentialMatch::Page,
            _ => CredentialMatch::None,
        }
    }

    pub fn pending(&self) -> Vec<PairingChallenge> {
        let now = (self.clock)();
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::prune(&mut state, now);
        state.pending.values().map(|request| request.challenge.clone()).collect()
    }

    fn prune_credentials(state: &mut PairingState, now: Instant) {
        state.credentials.retain(|credential| credential.expires_at > now);
        state.page_credentials.retain(|credential| credential.expires_at > now);
        state.scoped_page_credentials.retain(|credential| credential.expires_at > now);
    }

    fn prune(state: &mut PairingState, now: Instant) {
        state.pending.retain(|_, request| request.expires_at > now);
        Self::prune_credentials(state, now);
        state.recent.retain(|_, requests| {
            while requests
                .front()
                .is_some_and(|created| now.duration_since(*created) >= RATE_WINDOW)
            {
                requests.pop_front();
            }
            !requests.is_empty()
        });
    }
}

fn random_u64() -> Result<u64, PairingError> {
    let mut bytes = [0_u8; 8];
    getrandom::fill(&mut bytes).map_err(|_| PairingError::RandomnessUnavailable)?;
    Ok(u64::from_le_bytes(bytes))
}

fn random_credential() -> Result<String, PairingError> {
    let mut bytes = [0_u8; 32];
    getrandom::fill(&mut bytes).map_err(|_| PairingError::RandomnessUnavailable)?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

#[inline]
fn digit(value: u64) -> u8 {
    b'0'.wrapping_add(u8::try_from(value % 10).unwrap_or(0))
}

#[inline]
fn format_pairing_code(number: u64) -> String {
    let buf = [
        digit(number / 100_000),
        digit(number / 10_000),
        digit(number / 1_000),
        b' ',
        digit(number / 100),
        digit(number / 10),
        digit(number),
    ];
    std::str::from_utf8(&buf).unwrap_or_default().to_owned()
}

#[inline]
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() == b.len() {
        let mut diff = 0u8;
        for (&x, &y) in a.iter().zip(b.iter()) {
            diff |= x ^ y;
        }
        return diff == 0;
    }
    let mut difference = a.len() ^ b.len();
    let length = a.len().max(b.len());
    for index in 0..length {
        difference |=
            usize::from(a.get(index).copied().unwrap_or(0) ^ b.get(index).copied().unwrap_or(0));
    }
    difference == 0
}

#[cfg(test)]
#[path = "pairing_tests.rs"]
mod tests;
