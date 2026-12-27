//! Who a circuit to the hub carrier may come from: this person's other live machines, per the
//! platform's Register answer, asked again when an unlisted key arrives (`HubCarrier::admits`).

use super::*;

/// At most this often a circuit from a key the last Register answer did not list asks the
/// platform for this machine's peers again: a machine that joined after that answer was minted
/// (it registered a second later) is otherwise refused until this one re-registers.
const PEER_REFRESH_EVERY: Duration = Duration::from_secs(5);
/// The longest such an ask is waited for (capped at half the handshake's own bound).
// timeout: capped at half the handshake's own bound; past it the circuit is refused as before the refresh.
const PEER_REFRESH_WAIT: Duration = Duration::from_secs(5);

impl HubCarrier {
    /// Whether `key` is one of this person's machines: in the last Register answer's peers,
    /// or, when it is not, in a fresh answer asked now (at most once per
    /// [`PEER_REFRESH_EVERY`]). A key the platform still does not list is refused.
    pub(super) async fn admits(&self, key: &[u8; 32]) -> bool {
        if self.allowed.read().unwrap_or_else(|e| e.into_inner()).contains(key) {
            return true;
        }
        self.refresh_peers().await;
        self.allowed.read().unwrap_or_else(|e| e.into_inner()).contains(key)
    }

    /// Ask the platform for this machine's peers again, unless an ask ran within
    /// [`PEER_REFRESH_EVERY`]; a circuit that arrives while one runs waits for it.
    async fn refresh_peers(&self) {
        let mut last = self.peer_refresh.lock().await;
        if last.is_some_and(|at| at.elapsed() < PEER_REFRESH_EVERY) {
            return;
        }
        *last = Some(Instant::now());
        let wait = PEER_REFRESH_WAIT.min(self.timings.handshake / 2);
        match tokio::time::timeout(wait, self.tickets.register()).await {
            Ok(Ok(answer)) => {
                set_allowed(&self.allowed, &answer.peers);
                set_peer_services(&self.peer_services, &answer);
            }
            Ok(Err(e)) => tracing::debug!("hub carrier: asking for peers again failed: {e}"),
            Err(_) => tracing::debug!("hub carrier: asking for peers again took over {wait:?}"),
        }
    }
}

/// The keys a circuit may come from: this person's other live machines, per the platform
/// ([`HubCarrier::admits`]), and the key the handshake proved once it is admitted.
pub(super) struct PeerKeys {
    pub(super) carrier: Arc<HubCarrier>,
    pub(super) proved: Mutex<Option<[u8; 32]>>,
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
        if !self.carrier.admits(&request.device_public_key).await {
            return Err("not one of this person's machines".into());
        }
        *self.proved.lock().unwrap_or_else(|e| e.into_inner()) = Some(request.device_public_key);
        Ok(AuthGrant {
            device_id: public_key_fingerprint(&request.device_public_key),
            daemon_name: DEVICE_NAME.into(),
            revocation_generation: 0,
            authority: ServiceAuthority::none(),
        })
    }
}

/// Keep the services the Register answer named for each machine (none when it named none).
pub(super) fn set_peer_services(
    known: &RwLock<HashMap<String, HashSet<String>>>,
    answer: &CarrierAnswer,
) {
    let named = answer
        .peer_services
        .iter()
        .map(|(key, names)| (key.clone(), names.iter().cloned().collect()))
        .collect();
    *known.write().unwrap_or_else(|e| e.into_inner()) = named;
}

pub(super) fn set_allowed(allowed: &RwLock<HashSet<[u8; 32]>>, peers: &[String]) {
    let keys = peers.iter().filter_map(|k| key_bytes(k)).collect();
    *allowed.write().unwrap_or_else(|e| e.into_inner()) = keys;
}
