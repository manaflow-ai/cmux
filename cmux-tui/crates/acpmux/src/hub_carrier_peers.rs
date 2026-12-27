//! Who a circuit to the hub carrier may come from: this person's other live machines, per the
//! platform's Register answer, asked for again as each circuit arrives (`HubCarrier::admits`).

use std::sync::atomic::AtomicBool;
use std::time::SystemTime;

use super::*;

/// At most this often a circuit from a key the last Register answer did not list asks the
/// platform for this machine's peers again: a machine that joined after that answer was minted
/// (it registered a second later) is otherwise refused until this one re-registers.
const PEER_REFRESH_EVERY: Duration = Duration::from_secs(5);
/// The longest such an ask is waited for (capped at half the handshake's own bound).
// timeout: capped at half the handshake's own bound; past it the circuit is refused as before the refresh.
const PEER_REFRESH_WAIT: Duration = Duration::from_secs(5);
/// The longest a listed key's circuit waits for a new answer before the last one decides.
// timeout: under a direct dialer's whole handshake bound (`direct::HANDSHAKE_BOUND`, 2 s), so a slow platform does not push every direct circuit to the relay.
const LISTED_WAIT: Duration = Duration::from_millis(1_500);

/// The least time between two asks while a machine's circuit is open, as a part of the lapse:
/// 30 s of its 300 s, and up to [`ASK_SPREAD`] more by chance, so a person's machines do not ask
/// together. A machine that keeps its links through an outage needs none of it.
const ASK_EVERY: f32 = 0.1;
const ASK_SPREAD: f32 = 0.07;
/// Past this part of the lapse the watch asks at every look.
const ASK_LATE: f32 = 0.8;

/// How old a listing the platform reuses in an answer may be: 45 s while its registry answers,
/// 6 min while it does not. A machine the hub's address book dropped stays out this long,
/// whatever an answer says, unless the book lists it again or an answer's list was read after
/// the drop (`CarrierAnswer::peers_age_s`): the machine moved to another team of the person.
const ANSWER_REUSE: Duration = Duration::from_secs(360);
/// How long after the drop such a list was read at least: the hub can drop a machine just
/// before the platform's registry does.
const REMOVAL_SETTLES: Duration = Duration::from_secs(10);

/// The asks a listed machine's circuits may cause at once; after them, one each
/// [`LISTED_ASK_EVERY`]. Circuits that arrive together share one ask.
const LISTED_ASKS: u32 = 10;
const LISTED_ASK_EVERY: Duration = Duration::from_secs(1);

/// What paces the asks for arriving circuits.
#[derive(Default)]
pub(super) struct Asks {
    /// The last ask for a key no answer listed.
    unlisted: Option<Instant>,
    /// When the last ask failed, until one is answered.
    failed: Option<Instant>,
    /// When each listed key that asked lately has all its [`LISTED_ASKS`] again.
    full: HashMap<[u8; 32], Instant>,
}

impl Asks {
    /// Takes one of `key`'s asks, or says how long until it has one.
    fn take(&mut self, key: &[u8; 32]) -> Result<(), Duration> {
        let now = Instant::now();
        self.full.retain(|_, at| *at > now);
        let full = self.full.get(key).copied().unwrap_or(now);
        let wait = (full + LISTED_ASK_EVERY).saturating_duration_since(now);
        match wait.checked_sub(LISTED_ASK_EVERY * LISTED_ASKS) {
            Some(over) if !over.is_zero() => Err(over),
            _ => {
                self.full.insert(*key, full + LISTED_ASK_EVERY);
                Ok(())
            }
        }
    }
}

/// When the platform was asked for an answer: before the ask, so a removal it does not show
/// happened later. By both clocks, as the monotonic one stands still while a Mac sleeps.
#[derive(Clone, Copy, Debug)]
pub(super) struct Asked {
    at: Instant,
    wall: SystemTime,
}

impl Asked {
    pub(super) fn now() -> Self {
        Self { at: Instant::now(), wall: SystemTime::now() }
    }

    pub(super) fn after(&self, other: &Self) -> bool {
        self.at > other.at
    }

    fn since(&self, other: &Self) -> Duration {
        self.at.saturating_duration_since(other.at)
    }

    pub(super) fn age(&self) -> Duration {
        self.at.elapsed().max(self.wall.elapsed().unwrap_or_default())
    }
}

/// `CarrierAnswer::peers_age_s`: a bad age is none, so it never costs the whole answer.
pub(super) fn age_or_none<'de, D: serde::Deserializer<'de>>(
    from: D,
) -> Result<Option<u64>, D::Error> {
    Ok(serde_json::Value::deserialize(from)?.as_u64())
}

/// The keys the platform's last answer lets in, and when it was asked for; none before the first.
#[derive(Default)]
pub(super) struct Held {
    /// Each with the ask for the last answer that listed it.
    keys: HashMap<[u8; 32], Asked>,
    pub(super) asked: Option<Asked>,
    /// When the platform was last asked, whatever it answered.
    tried: Option<Asked>,
    /// The machines the hub's address book listed at its last read ([`HubCarrier::book_lists`]).
    book: Option<HashSet<[u8; 32]>>,
    /// Those a later read no longer listed, and when: removed from the account.
    removed: HashMap<[u8; 32], Asked>,
    /// The machines that are target only (`hub_carrier_target_only.rs`).
    pub(super) targets: target_only::Targets,
}

impl Held {
    /// The ask for the last answer that listed the machine with `key`; None when it is not one
    /// of this person's, as far as is known.
    pub(super) fn listed(&self, key: &[u8; 32]) -> Option<Asked> {
        self.keys.get(key).copied().filter(|_| !self.removed(key))
    }

    pub(super) fn removed(&self, key: &[u8; 32]) -> bool {
        self.removed.contains_key(key)
    }

    /// Whether the platform answered since `listed` and could not check the machine then
    /// (`CarrierAnswer::unread_peers`): it answers, so this is no outage.
    fn unchecked(&self, listed: &Asked) -> bool {
        self.asked.is_some_and(|last| last.after(listed))
    }
}

/// The last answer, and a wake for the watch of the live circuits at each new one.
#[derive(Default)]
pub(super) struct Allowed {
    held: RwLock<Held>,
    pub(super) changed: tokio::sync::Notify,
}

impl Allowed {
    pub(super) fn held(&self) -> std::sync::RwLockReadGuard<'_, Held> {
        self.held.read().unwrap_or_else(|e| e.into_inner())
    }

    /// Keep the machines of an `answer` asked for at `asked`, unless one asked for later is
    /// held. One the platform names as not checked (its team's member list did not answer) stays
    /// as an earlier answer listed it, no newer; one it leaves out was removed.
    pub(super) fn set(&self, answer: &CarrierAnswer, asked: Asked) {
        {
            let mut held = self.held.write().unwrap_or_else(|e| e.into_inner());
            // An answer from before a later one still counts for this.
            let targets = held.targets.stated(answer);
            if held.asked.is_some_and(|last| last.after(&asked)) {
                return;
            }
            let unread = answer.unread_peers.iter().filter_map(|k| key_bytes(k));
            let mut keys: HashMap<_, _> =
                unread.filter_map(|key| Some((key, held.listed(&key)?))).collect();
            // The machines the platform's list names, the target-only ones too.
            let peers: HashSet<_> =
                answer.peers.iter().filter_map(|k| key_bytes(k)).chain(targets).collect();
            keys.extend(peers.iter().map(|key| (*key, asked)));
            held.keys = keys;
            held.asked = Some(asked);
            // An answer that leaves the machine out proves nothing about a later one, which may
            // rest on an older list.
            let age = answer.peers_age_s.map(Duration::from_secs);
            held.removed.retain(|key, at| match age.filter(|_| peers.contains(key)) {
                Some(age) => asked.since(at).saturating_sub(age) <= REMOVAL_SETTLES,
                None => asked.since(at) <= ANSWER_REUSE,
            });
        }
        self.changed.notify_one();
    }

    fn book_over(&self) {
        self.held.write().unwrap_or_else(|e| e.into_inner()).book = None;
    }

    fn book_lists(&self, now: HashSet<[u8; 32]>) {
        {
            let mut held = self.held.write().unwrap_or_else(|e| e.into_inner());
            let held = &mut *held;
            let at = Asked::now();
            for gone in held.book.iter().flatten().filter(|key| !now.contains(*key)) {
                held.removed.insert(*gone, at);
            }
            held.removed.retain(|key, _| !now.contains(key));
            held.book = Some(now);
        }
        self.changed.notify_one();
    }

    pub(super) fn clear(&self) {
        let mut held = self.held.write().unwrap_or_else(|e| e.into_inner());
        held.keys.clear();
        held.asked = None;
    }
}

impl HubCarrier {
    /// The answer that lets a circuit from `key` in, or None. The platform is asked now. While
    /// it does not answer, its last answer decides, at most [`Timings::lapse`] old. A key that
    /// answer does not list asks at most once per [`PEER_REFRESH_EVERY`], and is refused
    /// between. A listed key that dials faster than [`Asks`] allows waits for its next ask, and
    /// only a new answer lets it in.
    pub(super) async fn admits(&self, key: &[u8; 32]) -> Option<Asked> {
        let came = Asked::now();
        let listed = self.allowed.held().listed(key).is_some();
        let wait = if listed { LISTED_WAIT } else { PEER_REFRESH_WAIT };
        let wait = wait.min(self.timings.handshake / 2);
        let paced = AtomicBool::new(false);
        // timeout: `wait`, above; the last answer decides then.
        if tokio::time::timeout(wait, self.ask_since(came, key, listed, &paced)).await.is_err() {
            tracing::debug!("hub carrier: asking for peers again took over {wait:?}");
        }
        let (asked, lapse) = {
            let held = self.allowed.held();
            let asked = held.listed(key)?;
            (asked, self.lapse_of(&held, &asked))
        };
        let stands_in =
            || !paced.load(Ordering::SeqCst) && lapse.is_none_or(|lapse| asked.age() <= lapse);
        (!came.after(&asked) || stands_in()).then_some(asked)
    }

    /// Ask the platform for this machine's peers, unless an answer asked for since `came` is
    /// held: circuits that arrive together share one ask. `paced` says that `key` had none left.
    async fn ask_since(&self, came: Asked, key: &[u8; 32], listed: bool, paced: &AtomicBool) {
        // A pausing machine makes no call (`pause_quiet.rs`).
        if crate::pause_quiet::quiet() {
            return;
        }
        loop {
            let mut asks = self.peer_refresh.lock().await;
            if self.allowed.held().asked.is_some_and(|asked| !came.after(&asked)) {
                return;
            }
            let wait = if listed {
                // The platform just failed: its last answer stands in without another ask.
                if asks.failed.is_some_and(|at| at.elapsed() < LISTED_ASK_EVERY) {
                    return;
                }
                asks.take(key).err()
            } else {
                if asks.unlisted.is_some_and(|at| at.elapsed() < PEER_REFRESH_EVERY) {
                    return;
                }
                asks.unlisted = Some(Instant::now());
                None
            };
            let Some(wait) = wait else {
                self.ask(&mut asks).await;
                return;
            };
            drop(asks);
            paced.store(true, Ordering::SeqCst);
            // timeout: at most `LISTED_ASK_EVERY`, inside the wait of `admits`.
            tokio::time::sleep(wait).await;
        }
    }

    /// Whether the platform is asked now for the open circuits, the oldest of which rests on an
    /// answer `oldest` ago. `chance` is 0 to 1, drawn again after each ask.
    pub(super) fn ask_due(&self, oldest: Duration, chance: f32) -> bool {
        let lapse = self.timings.lapse;
        let late = oldest > lapse.mul_f32(ASK_LATE);
        if late && self.lapse().is_some() {
            return true;
        }
        let held = self.allowed.held();
        let last = [held.asked, held.tried].into_iter().flatten().map(|at| at.age()).min();
        (late || self.lapse().is_some())
            && last.is_none_or(|age| age >= lapse.mul_f32(ASK_EVERY + ASK_SPREAD * chance))
    }

    /// Ask the platform for this machine's peers now, for the circuits that are open.
    pub(super) async fn ask_for_peers(&self) {
        let ask = async {
            self.ask(&mut *self.peer_refresh.lock().await).await;
        };
        // timeout: `PEER_REFRESH_WAIT`; the watch asks again at its next look.
        if tokio::time::timeout(PEER_REFRESH_WAIT, ask).await.is_err() {
            tracing::debug!("hub carrier: asking for peers again took over {PEER_REFRESH_WAIT:?}");
        }
    }

    async fn ask(&self, asks: &mut Asks) {
        let asked = Asked::now();
        self.allowed.held.write().unwrap_or_else(|e| e.into_inner()).tried = Some(asked);
        match self.tickets.register().await {
            Ok(answer) => {
                asks.failed = None;
                self.allowed.set(&answer, asked);
                set_peer_services(&self.peer_services, &answer);
            }
            Err(e) => {
                asks.failed = Some(Instant::now());
                tracing::debug!("hub carrier: asking for peers again failed: {e}");
            }
        }
    }

    /// How old the platform's last answer may be while it stands in for a new one; None when any
    /// age does ([`Self::keep_through_outages`]).
    pub(super) fn lapse(&self) -> Option<Duration> {
        (!self.outages_kept.load(Ordering::SeqCst)).then_some(self.timings.lapse)
    }

    /// [`Self::lapse`] for a machine last listed at `listed`: one the platform answers about and
    /// cannot check has the lapse on every machine.
    pub(super) fn lapse_of(&self, held: &Held, listed: &Asked) -> Option<Duration> {
        if held.unchecked(listed) { Some(self.timings.lapse) } else { self.lapse() }
    }

    /// With `on`, a time the platform does not answer ends and refuses no circuit of a machine
    /// its last answer listed, however long: for a machine nobody sits at, whose circuits are
    /// the only way to it. A removal the platform does answer with counts as everywhere.
    pub fn keep_through_outages(&self, on: bool) {
        self.outages_kept.store(on, Ordering::SeqCst);
    }
}

impl HubCarrier {
    /// The keys of the machines the platform's last Register ticket let reach this one
    /// (standard base64, sorted). Empty before the first registration.
    pub fn registered_peers(&self) -> Vec<String> {
        let held = self.allowed.held();
        let mut keys: Vec<String> = held
            .keys
            .keys()
            .filter(|key| !held.removed(key) && !held.targets.holds(key))
            .map(|k| base64::engine::general_purpose::STANDARD.encode(k))
            .collect();
        keys.sort();
        keys
    }

    /// The services machine `daemon` advertised in the last Register ticket; None when the ticket
    /// named none for it (then nothing is refused locally).
    pub fn peer_services(&self, daemon: &str) -> Option<Vec<String>> {
        let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
        let mut names: Vec<String> = known.get(daemon)?.iter().cloned().collect();
        names.sort();
        Some(names)
    }

    /// The machines (keys, standard base64) whose last Register ticket advertised `service`,
    /// the freshest kept link first, then those with none, each group by key.
    pub fn peers_serving(&self, service: &str) -> Vec<String> {
        let mut keys: Vec<String> = {
            let known = self.peer_services.read().unwrap_or_else(|e| e.into_inner());
            known.iter().filter(|(_, s)| s.contains(service)).map(|(k, _)| k.clone()).collect()
        };
        keys.sort();
        keys.sort_by_key(|k| self.link_age(k).unwrap_or(Duration::MAX));
        keys
    }

    /// [`Self::keep_through_outages`] as this machine is joined. A Mac forgets a machine the
    /// platform cannot confirm. A machine joined from another device and with no screen of its
    /// own (a Cloud machine, a server) keeps its links through an outage.
    pub(super) async fn keep_through_outages_as_joined(&self) {
        let joined = tokio::task::spawn_blocking(crate::machine_record::joined_from_another_device);
        self.keep_through_outages(!cfg!(target_os = "macos") && joined.await.unwrap_or(false));
    }
}

impl HubCarrier {
    /// The machines of this person the hub's address book lists now, awake or asleep, by their
    /// keys (standard base64): read after each heartbeat (`server/mesh_relay.rs`). One the last
    /// read listed and this one does not was removed: its circuits end now, and it gets no new
    /// one. The book only takes machines away; the platform's answer alone lets one in.
    pub fn book_lists(&self, machines: &[String]) {
        self.allowed.book_lists(machines.iter().filter_map(|key| key_bytes(key)).collect());
    }

    /// The reads ended, or the next one may be of another team's book: it is not held against
    /// the last one.
    pub fn book_over(&self) {
        self.allowed.book_over();
    }
}

/// What the carrier learns from the hub's address book (`hub/mesh_book.rs`).
impl crate::hub::Hub {
    /// Tell the hub carrier which of this person's machines are left, awake or asleep, so it ends
    /// the circuits of a removed one. A book that does not name the sleeping ones tells nothing.
    pub(crate) fn tell_carrier_whose_machines(
        &self,
        book: &crate::mesh::AddressBook,
        own_user: &str,
    ) {
        let (Some(asleep), Some(carrier)) = (&book.asleep, self.hub_carrier.get()) else { return };
        let awake = book.daemons.iter().map(|d| (&d.user, &d.daemon_id));
        let machines: Vec<String> = awake
            .chain(asleep.iter().map(|d| (&d.user, &d.daemon_id)))
            .filter(|(user, _)| user.as_str() == own_user)
            .map(|(_, key)| key.clone())
            .collect();
        carrier.book_lists(&machines);
    }

    /// The relay stopped: no machine is listed, and none counts as removed for that.
    pub(crate) fn end_mesh_book_machines(&self) {
        self.set_mesh_book_machines(Default::default());
        if let Some(carrier) = self.hub_carrier.get() {
            carrier.book_over();
        }
    }
}

/// The keys a circuit may come from: this person's other live machines, per the platform
/// ([`HubCarrier::admits`]), and the key the handshake proved once it is admitted, with the
/// answer that listed it.
pub(super) struct PeerKeys {
    pub(super) carrier: Arc<HubCarrier>,
    pub(super) proved: Mutex<Option<([u8; 32], Asked)>>,
    pub(super) knock: knocks::Knock,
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
        let room = self.carrier.room(&request.device_public_key);
        if !self.knock.proved(request.device_public_key, room) {
            return Err("the machine opened more circuits than it may hold here".into());
        }
        let Some(listed) = self.carrier.admits(&request.device_public_key).await else {
            return Err("not one of this person's machines".into());
        };
        *self.proved.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((request.device_public_key, listed));
        Ok(AuthGrant {
            device_id: public_key_fingerprint(&request.device_public_key),
            daemon_name: DEVICE_NAME.into(),
            revocation_generation: 0,
            authority: ServiceAuthority::none(),
        })
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_peers_tests.rs"]
mod tests;
