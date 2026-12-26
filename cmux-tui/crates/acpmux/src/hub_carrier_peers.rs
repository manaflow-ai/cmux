//! Who a circuit to the hub carrier may come from: this person's other live machines, per the
//! platform's Register answer, asked again when an unlisted key arrives (`HubCarrier::dialer`), and
//! the browsers that person enrolled.

use super::*;

/// At most this often a circuit from a key the last Register answer did not list asks the
/// platform for this machine's peers again: a machine that joined after that answer was minted
/// (it registered a second later) is otherwise refused until this one re-registers.
const PEER_REFRESH_EVERY: Duration = Duration::from_secs(5);
/// The longest such an ask is waited for (capped at half the handshake's own bound).
// timeout: capped at half the handshake's own bound; past it the circuit is refused as before the refresh.
const PEER_REFRESH_WAIT: Duration = Duration::from_secs(5);

/// The keys the last Register answer let in, and when it came.
#[derive(Default)]
pub(super) struct Allowed {
    pub(super) machines: HashSet<[u8; 32]>,
    /// Never a key of [`Self::machines`].
    pub(super) browsers: HashSet<[u8; 32]>,
    pub(super) answered: Option<Instant>,
}

/// Let in the keys `answer`, a Register answer just given, names. A key it names as a machine is
/// a machine's, whatever `web_peers` says.
pub(super) fn set_allowed(allowed: &RwLock<Allowed>, answer: &CarrierAnswer) {
    let machines: HashSet<_> = answer.peers.iter().filter_map(|k| key_bytes(k)).collect();
    let mut browsers: HashSet<_> = answer.web_peers.iter().filter_map(|k| key_bytes(k)).collect();
    browsers.retain(|key| !machines.contains(key));
    *allowed.write().unwrap_or_else(|e| e.into_inner()) =
        Allowed { machines, browsers, answered: Some(Instant::now()) };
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
    pub(super) async fn dialer(&self, key: &[u8; 32]) -> Option<Dialer> {
        if let Some(known) = self.listed(key) {
            return Some(known);
        }
        self.refresh_peers().await;
        self.listed(key)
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
        *last = Some(Instant::now());
        let wait = PEER_REFRESH_WAIT.min(self.timings.handshake / 2);
        match tokio::time::timeout(wait, self.tickets.register()).await {
            Ok(Ok(answer)) => {
                set_allowed(&self.allowed, &answer);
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
