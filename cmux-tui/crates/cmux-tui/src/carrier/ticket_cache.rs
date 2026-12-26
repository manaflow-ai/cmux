//! The relay credential a Cloud dial presents for each control connect and lane allocation,
//! renewed make-before-break at 2/3 of its life (RFD 0082 path 14; tests in
//! `ticket_cache_tests.rs`).

use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use cmux_remote::provider::BoundCredential;
use serde_json::Value;
use zeroize::Zeroizing;

use super::answer::{CarrierAnswer, CarrierSource, SourceError, now_unix};

/// A cached ticket is reused until this long before it expires.
pub(super) const TICKET_MARGIN_SECS: u64 = 30;

/// The relay credential for each control connect and allocation, renewed make-before-break
/// (durability section 4.2, RFD 0082 path 14): the held ticket serves every take until
/// [`TICKET_MARGIN_SECS`] before it expires, and a take past 2/3 of its life
/// ([`cmux_deadline::renew_after`], the relay registration's rule) starts one fetch beside it,
/// which replaces it when it lands. A take waits on the platform only when nothing usable is
/// held (no take came in the last third of its life, or every renewal in it failed).
///
/// A ticket that names its grant (`bind_grant`, cmuxterm-hq#19075) travels with that grant,
/// which the relay spends once per lane, for at most [`GRANT_LANES`] lanes: the take that spends
/// the last one also starts the renewal, with the device key, which mints a new grant. An
/// unbound ticket is renewed by a ticket-only fetch.
///
/// The platform starts a paused machine when it is asked for a ticket, and a held ticket asks
/// nothing. So a link that dropped while somebody uses it asks once beside its redial
/// ([`Self::link_dropped`]).
pub(super) struct TicketCache {
    source: Arc<dyn CarrierSource>,
    machine: String,
    key: [u8; 32],
    held: Mutex<Option<Held>>,
    renewal: Mutex<Renewal>,
    /// [`TICKET_MARGIN_SECS`]; shorter in the handoff-gap harness's 6 s tickets.
    margin: Duration,
}

/// The lanes the relay admits on one grant (cmux-platform
/// workers/cmux-remote-relay/src/grant.rs `MAX_GRANT_LANES`).
pub(super) const GRANT_LANES: u32 = 4;

/// The longest wait before a failed renewal is tried again (a 300 s ticket's: 5 s, as the relay
/// registration's `RENEWAL_RETRY`); a shorter ticket waits a thirtieth of its life.
const RENEWAL_RETRY: Duration = Duration::from_secs(5);

/// How often a dropped link's ask is tried until the platform answers it, and the wait between
/// two tries: they end inside the session's resume window (`client::RESUME_DEADLINE`, 10 s),
/// after which the next dial asks anyway.
const DROP_TRIES: u32 = 3;
const DROP_RETRY: Duration = Duration::from_secs(2);

struct Held {
    ticket: Zeroizing<String>,
    grant: Option<Zeroizing<String>>,
    /// When its life began and how long it is, on the monotonic clock.
    since: tokio::time::Instant,
    life: Duration,
    /// Allocations this pair was handed out for (counted only when bound).
    uses: u32,
}

impl Held {
    fn of(answer: CarrierAnswer) -> Self {
        let grant = answer.grant.filter(|_| ticket_names_grant(&answer.ticket));
        let life = Duration::from_secs(answer.expires_at.saturating_sub(now_unix()));
        Self { ticket: answer.ticket, grant, since: tokio::time::Instant::now(), life, uses: 0 }
    }

    fn left(&self) -> Duration {
        self.life.saturating_sub(self.since.elapsed())
    }

    /// Past its renew point, or a bound pair whose last grant is spent.
    fn due(&self) -> bool {
        tokio::time::Instant::now() >= cmux_deadline::renew_point(self.since, self.life)
            || (self.grant.is_some() && self.uses >= GRANT_LANES)
    }
}

#[derive(Default)]
struct Renewal {
    running: bool,
    /// A failed renewal: none starts before this.
    not_before: Option<tokio::time::Instant>,
    /// The generation of the last dropped link that asked ([`TicketCache::link_dropped`]).
    asked_for: Option<u64>,
    /// A link dropped while a fetch ran, which may have been answered before the drop: ask
    /// again when that one ends.
    owed: bool,
}

/// Whether a `v2.<claims>.<mac>` relay ticket's claims name a grant. The
/// claims are not secret; the relay checks the MAC.
pub(super) fn ticket_names_grant(ticket: &str) -> bool {
    let mut parts = ticket.split('.');
    let (Some("v2"), Some(claims), Some(_), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    URL_SAFE_NO_PAD
        .decode(claims)
        .ok()
        .and_then(|claims| serde_json::from_slice::<Value>(&claims).ok())
        .is_some_and(|claims| claims.get("grant").is_some_and(Value::is_string))
}

impl TicketCache {
    pub(super) fn new(
        source: Arc<dyn CarrierSource>,
        machine: String,
        key: [u8; 32],
        first: &CarrierAnswer,
    ) -> Arc<Self> {
        Self::with_margin(source, machine, key, first, Duration::from_secs(TICKET_MARGIN_SECS))
    }

    pub(super) fn with_margin(
        source: Arc<dyn CarrierSource>,
        machine: String,
        key: [u8; 32],
        first: &CarrierAnswer,
        margin: Duration,
    ) -> Arc<Self> {
        Arc::new(Self {
            source,
            machine,
            key,
            held: Mutex::new(Some(Held::of(first.clone()))),
            renewal: Mutex::default(),
            margin,
        })
    }

    /// A ticket that is good for at least the margin at `now` (Unix seconds).
    pub(super) fn usable(expires_at: u64, now: u64) -> bool {
        now.saturating_add(TICKET_MARGIN_SECS) < expires_at
    }

    /// The ticket alone, for a control socket's authentication: it spends no
    /// grant.
    #[cfg(test)]
    pub(super) async fn ticket(self: &Arc<Self>) -> Result<String, ()> {
        self.take(false).await.map(|credential| credential.ticket.to_string())
    }

    /// The ticket and its grant, for one lane's allocation.
    pub(super) async fn credential(self: &Arc<Self>) -> Result<BoundCredential, ()> {
        self.take(true).await
    }

    async fn take(self: &Arc<Self>, allocation: bool) -> Result<BoundCredential, ()> {
        {
            let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(pair) = held.as_mut()
                && pair.left() > self.margin
                && (pair.grant.is_none() || !allocation || pair.uses < GRANT_LANES)
            {
                if allocation && pair.grant.is_some() {
                    pair.uses += 1;
                }
                let credential =
                    BoundCredential { ticket: pair.ticket.clone(), grant: pair.grant.clone() };
                let due = pair.due().then_some((pair.grant.is_some(), pair.life));
                drop(held);
                if let Some((bound, life)) = due {
                    self.renew_beside(bound, life);
                }
                return Ok(credential);
            }
        }
        let bound = self
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .is_some_and(|pair| pair.grant.is_some());
        let key = bound.then_some(&self.key);
        let answer = self.source.fetch(&self.machine, key).await.map_err(|_| ())?;
        let mut pair = Held::of(answer);
        if allocation && pair.grant.is_some() {
            pair.uses = 1;
        }
        let credential = BoundCredential { ticket: pair.ticket.clone(), grant: pair.grant.clone() };
        *self.held.lock().unwrap_or_else(PoisonError::into_inner) = Some(pair);
        Ok(credential)
    }

    /// One fetch beside the held pair (none while one runs or after a failure's wait); it
    /// replaces the held pair when it lands, and a failure leaves the held pair serving.
    fn renew_beside(self: &Arc<Self>, bound: bool, life: Duration) {
        {
            let mut renewal = self.renewal.lock().unwrap_or_else(PoisonError::into_inner);
            let waiting = renewal.not_before.is_some_and(|at| tokio::time::Instant::now() < at);
            if renewal.running || waiting {
                return;
            }
            renewal.running = true;
        }
        let me = self.clone();
        renewals().spawn_named("carrier ticket renewal", async move {
            let _ = me.renew(bound, life).await;
            me.ask_if_owed(bound, life).await;
        });
    }

    /// The link of `generation` is gone and somebody uses the session. One ask goes out beside
    /// the redial, which starts a machine that paused; the redial goes on with the held ticket
    /// and waits for nothing. One ask per dropped link, however often it is redialed; one the
    /// platform did not answer is tried up to [`DROP_TRIES`] times.
    pub(super) fn link_dropped(self: &Arc<Self>, generation: u64) {
        let (bound, life) = self
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .map_or((true, Duration::ZERO), |pair| (pair.grant.is_some(), pair.life));
        {
            let mut renewal = self.renewal.lock().unwrap_or_else(PoisonError::into_inner);
            if renewal.asked_for == Some(generation) {
                return;
            }
            renewal.asked_for = Some(generation);
            renewal.owed = true;
            if renewal.running {
                return;
            }
            renewal.running = true;
        }
        let me = self.clone();
        renewals().spawn_named("carrier dropped link ask", async move {
            me.ask_if_owed(bound, life).await;
        });
    }

    /// Asks for a link that dropped, if one did, and ends the running fetch.
    async fn ask_if_owed(&self, bound: bool, life: Duration) {
        loop {
            {
                let mut renewal = self.renewal.lock().unwrap_or_else(PoisonError::into_inner);
                if !std::mem::take(&mut renewal.owed) {
                    renewal.running = false;
                    return;
                }
            }
            for attempt in 1..=DROP_TRIES {
                match self.renew(bound, life).await {
                    Err(error) if error.retryable && attempt < DROP_TRIES => {
                        tokio::time::sleep(DROP_RETRY).await;
                    }
                    _ => break,
                }
            }
        }
    }

    /// One fetch, which replaces the held pair; a failure leaves the held pair serving.
    async fn renew(&self, bound: bool, life: Duration) -> Result<(), SourceError> {
        let key = bound.then_some(&self.key);
        let answer = self.source.fetch(&self.machine, key).await;
        let mut renewal = self.renewal.lock().unwrap_or_else(PoisonError::into_inner);
        match answer {
            Ok(answer) => {
                *self.held.lock().unwrap_or_else(PoisonError::into_inner) = Some(Held::of(answer));
                renewal.not_before = None;
                Ok(())
            }
            Err(error) => {
                renewal.not_before =
                    Some(tokio::time::Instant::now() + RENEWAL_RETRY.min(life / 30));
                Err(error)
            }
        }
    }
}

/// The owner of the background ticket renewals.
fn renewals() -> &'static cmux_scope::Scope {
    static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("carrier connect ticket renewals"))
}
