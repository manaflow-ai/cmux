//! Who a circuit to the hub carrier may come from: this person's other live machines, per the
//! platform's Register answer, asked again when an unlisted key arrives (`HubCarrier::dialer`), and
//! the browsers that person enrolled, each only by an answer asked for after its circuit came.

use super::*;

/// At most this often a circuit from a key the last Register answer did not list asks the
/// platform for this machine's peers again: a machine that joined after that answer was minted
/// (it registered a second later) is otherwise refused until this one re-registers.
const PEER_REFRESH_EVERY: Duration = Duration::from_secs(5);
/// The longest such an ask is waited for (capped at half the handshake's own bound).
// timeout: capped at half the handshake's own bound; past it the circuit is refused as before the refresh.
const PEER_REFRESH_WAIT: Duration = Duration::from_secs(5);

/// The keys the last Register answer let in, and when it was asked for.
#[derive(Default)]
pub(super) struct Allowed {
    pub(super) machines: HashSet<[u8; 32]>,
    /// Never a key of [`Self::machines`].
    pub(super) browsers: HashSet<[u8; 32]>,
    /// Before the platform was asked, never when its answer came: what it says may be as old.
    pub(super) asked: Option<Instant>,
}

/// Let in the keys `answer`, the Register answer to an ask made at `asked`, names. A key it names
/// as a machine is a machine's, whatever `web_peers` says. An answer to an earlier ask than the one
/// already held changes nothing: it came late, and may name a browser revoked since.
pub(super) fn set_allowed(allowed: &RwLock<Allowed>, answer: &CarrierAnswer, asked: Instant) {
    let machines: HashSet<_> = answer.peers.iter().filter_map(|k| key_bytes(k)).collect();
    let mut browsers: HashSet<_> = answer.web_peers.iter().filter_map(|k| key_bytes(k)).collect();
    browsers.retain(|key| !machines.contains(key));
    let mut held = allowed.write().unwrap_or_else(|e| e.into_inner());
    if held.asked.is_none_or(|at| at <= asked) {
        *held = Allowed { machines, browsers, asked: Some(asked) };
    }
}

/// Whose key a circuit proved.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Dialer {
    Machine,
    /// A browser the person enrolled: `hub_carrier_web.rs` serves it, and nothing else does.
    Browser,
}

impl HubCarrier {
    /// Whose key `key` is: one the last Register answer names, or, when it names it not, a fresh
    /// answer asked now (at most once per [`PEER_REFRESH_EVERY`]). A key the platform still does
    /// not name is None, refused.
    ///
    /// A browser's key passes only by an answer asked for after this call: the person may have
    /// revoked it since the last one. No such answer, no browser.
    pub(super) async fn dialer(&self, key: &[u8; 32]) -> Option<Dialer> {
        let came = Instant::now();
        if self.listed(key).is_none() {
            self.refresh_peers().await;
        }
        match self.listed(key) {
            Some(Dialer::Browser) if !self.asked_since(came).await => None,
            Some(Dialer::Browser) => self.listed(key),
            known => known,
        }
    }

    /// Whether the held answer was asked for at `came` or later, asking now when it was not.
    /// Circuits that wait here together share the first one's ask that began after they came.
    async fn asked_since(&self, came: Instant) -> bool {
        let fresh = || {
            let allowed = self.allowed.read().unwrap_or_else(|e| e.into_inner());
            allowed.asked.is_some_and(|at| at >= came)
        };
        let mut last = self.peer_refresh.lock().await;
        if !fresh() {
            self.ask_for_peers(&mut last).await;
        }
        fresh()
    }

    /// [`Self::dialer`], from the last Register answer alone.
    pub(super) fn listed(&self, key: &[u8; 32]) -> Option<Dialer> {
        let allowed = self.allowed.read().unwrap_or_else(|e| e.into_inner());
        if allowed.machines.contains(key) {
            Some(Dialer::Machine)
        } else {
            allowed.browsers.contains(key).then_some(Dialer::Browser)
        }
    }

    /// Whether `key` is one of this person's machines.
    #[cfg(test)]
    pub(super) async fn admits(&self, key: &[u8; 32]) -> bool {
        self.dialer(key).await == Some(Dialer::Machine)
    }

    /// Ask the platform for this machine's peers again, unless an ask ran within
    /// [`PEER_REFRESH_EVERY`]; a circuit that arrives while one runs waits for it.
    pub(super) async fn refresh_peers(&self) {
        let mut last = self.peer_refresh.lock().await;
        if last.is_some_and(|at| at.elapsed() < PEER_REFRESH_EVERY) {
            return;
        }
        self.ask_for_peers(&mut last).await;
    }

    /// One ask, noted in `last` (held by the caller, so one runs at a time).
    async fn ask_for_peers(&self, last: &mut Option<Instant>) {
        let asked = Instant::now();
        *last = Some(asked);
        let wait = PEER_REFRESH_WAIT.min(self.timings.handshake / 2);
        match tokio::time::timeout(wait, self.tickets.register()).await {
            Ok(Ok(answer)) => {
                set_allowed(&self.allowed, &answer, asked);
                set_peer_services(&self.peer_services, &answer);
            }
            Ok(Err(e)) => tracing::debug!("hub carrier: asking for peers again failed: {e}"),
            Err(_) => tracing::debug!("hub carrier: asking for peers again took over {wait:?}"),
        }
    }
}

/// The keys a circuit may come from: this person's other live machines, per the platform
/// ([`HubCarrier::dialer`]), and the key the handshake proved once it is admitted.
pub(super) struct PeerKeys {
    pub(super) carrier: Arc<HubCarrier>,
    /// Where the circuit came from: a browser's key is good over the relay only.
    pub(super) via: NetworkPeer,
    pub(super) proved: Mutex<Option<([u8; 32], Dialer)>>,
}

#[async_trait]
impl ServerAuthenticator for PeerKeys {
    async fn invitation_secret(&self, _id: &str) -> Result<Option<[u8; 32]>, CryptoError> {
        Ok(None)
    }

    async fn authorize(&self, request: AuthRequest) -> Result<AuthGrant, String> {
        if request.mode != AuthKind::Enrolled {
            return Err("the hub carrier takes a machine key only".into());
        }
        let key = request.device_public_key;
        let dialer = match self.carrier.dialer(&key).await {
            Some(Dialer::Browser) if self.via != NetworkPeer::Relay => None,
            dialer => dialer,
        }
        .ok_or("not one of this person's machines")?;
        *self.proved.lock().unwrap_or_else(|e| e.into_inner()) = Some((key, dialer));
        Ok(AuthGrant {
            device_id: public_key_fingerprint(&request.device_public_key),
            daemon_name: DEVICE_NAME.into(),
            revocation_generation: 0,
            authority: ServiceAuthority::none(),
        })
    }
}
