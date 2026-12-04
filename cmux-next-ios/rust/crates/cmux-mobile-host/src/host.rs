//! The host loop: register, hold the signaling socket, admit and answer
//! dials, and serve each link's channels.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use cmux_mobile_link::api::{ApiClient, DeviceRegistration, IceCache, IceServer};
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::signaling::{SignalEnvelope, SignalPayload};
use cmux_mobile_link::{BuildSpace, DialOptions, Link, LinkConfig, SignalingClient, Timeline, TransportKind};

use crate::auth::{Tokens, claims};
use crate::config::{HostConfig, ServiceConfig};
use crate::control::{self, Event};
use crate::services::{self, Peer};

/// Live host health counters exposed over `<session>.link.sock` (`{"op":"health"}`).
pub struct HostHealth {
    started: Instant,
    signaling_connects: AtomicU64,
    signaling_disconnects: AtomicU64,
    answers_ok: AtomicU64,
    answers_failed: AtomicU64,
    superseded_links: AtomicU64,
    last_disconnect_reason: Mutex<Option<String>>,
    active_links: Mutex<HashMap<String, Vec<ActivePhoneLink>>>,
}

#[derive(Clone)]
struct ActivePhoneLink {
    session_id: String,
    opened_at: Instant,
    link: Link,
}

/// Maximum concurrent live sessions kept per phone (active + one overlapping handoff).
const MAX_LINKS_PER_PHONE: usize = 2;

impl HostHealth {
    fn new() -> Self {
        Self {
            started: Instant::now(),
            signaling_connects: AtomicU64::new(0),
            signaling_disconnects: AtomicU64::new(0),
            answers_ok: AtomicU64::new(0),
            answers_failed: AtomicU64::new(0),
            superseded_links: AtomicU64::new(0),
            last_disconnect_reason: Mutex::new(None),
            active_links: Mutex::new(HashMap::new()),
        }
    }

    pub fn shared() -> &'static HostHealth {
        static HEALTH: OnceLock<HostHealth> = OnceLock::new();
        HEALTH.get_or_init(HostHealth::new)
    }

    fn note_connect(&self) {
        self.signaling_connects.fetch_add(1, Ordering::Relaxed);
    }

    fn note_disconnect(&self, reason: &str) {
        self.signaling_disconnects.fetch_add(1, Ordering::Relaxed);
        *self.last_disconnect_reason.lock().unwrap_or_else(PoisonError::into_inner) = Some(reason.to_owned());
    }

    fn note_answer_ok(&self) {
        self.answers_ok.fetch_add(1, Ordering::Relaxed);
    }

    fn note_answer_failed(&self) {
        self.answers_failed.fetch_add(1, Ordering::Relaxed);
    }

    fn register_link(&self, phone_device_id: &str, session_id: &str, link: Link) {
        let key = phone_device_id.to_lowercase();
        let to_close: Vec<Link> = {
            let mut map = self.active_links.lock().unwrap_or_else(PoisonError::into_inner);
            let list = map.entry(key).or_default();
            list.retain(|entry| !entry.link.is_closed());
            list.push(ActivePhoneLink { session_id: session_id.to_owned(), opened_at: Instant::now(), link });
            let mut stale = Vec::new();
            while list.len() > MAX_LINKS_PER_PHONE {
                stale.push(list.remove(0).link);
            }
            stale
        };
        for old in to_close {
            self.superseded_links.fetch_add(1, Ordering::Relaxed);
            old.close("superseded by newer session");
        }
    }

    /// Once a phone opens its first channel on `session_id`, retire any older live
    /// sessions for the same phone so zombie links never fight over terminal size claims.
    fn promote_link(&self, phone_device_id: &str, session_id: &str) {
        let key = phone_device_id.to_lowercase();
        let to_close: Vec<Link> = {
            let mut map = self.active_links.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(list) = map.get_mut(&key) else { return };
            list.retain(|entry| !entry.link.is_closed());
            let Some(promoted_at) = list.iter().find(|e| e.session_id == session_id).map(|e| e.opened_at)
            else {
                return;
            };
            let mut stale = Vec::new();
            list.retain(|entry| {
                if entry.session_id != session_id && entry.opened_at <= promoted_at {
                    stale.push(entry.link.clone());
                    false
                } else {
                    true
                }
            });
            stale
        };
        for old in to_close {
            self.superseded_links.fetch_add(1, Ordering::Relaxed);
            tracing::info!(
                phone = phone_device_id,
                promoted = session_id,
                "closing superseded older phone link"
            );
            old.close("superseded by newer session");
        }
    }

    fn remove_link(&self, phone_device_id: &str, session_id: &str) {
        let key = phone_device_id.to_lowercase();
        let mut map = self.active_links.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(list) = map.get_mut(&key) {
            list.retain(|entry| entry.session_id != session_id && !entry.link.is_closed());
            if list.is_empty() {
                map.remove(&key);
            }
        }
    }

    pub fn snapshot(&self, signaling: Option<&SignalingClient>) -> serde_json::Value {
        let (active_links, active_phones) = {
            let mut map = self.active_links.lock().unwrap_or_else(PoisonError::into_inner);
            let mut links = 0usize;
            map.retain(|_, list| {
                list.retain(|entry| !entry.link.is_closed());
                links += list.len();
                !list.is_empty()
            });
            (links, map.len())
        };
        let last_disconnect =
            self.last_disconnect_reason.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let (signaling_online, signaling_quiet_ms, signaling_rtt_ms) = match signaling {
            Some(client) if client.closed_reason().is_none() => (
                true,
                Some(client.quiet_for().as_millis() as u64),
                client.rtt().map(|d| d.as_millis() as u64),
            ),
            _ => (false, None, None),
        };
        serde_json::json!({
            "uptime_s": self.started.elapsed().as_secs(),
            "signaling_online": signaling_online,
            "signaling_quiet_ms": signaling_quiet_ms,
            "signaling_rtt_ms": signaling_rtt_ms,
            "signaling_connects": self.signaling_connects.load(Ordering::Relaxed),
            "signaling_disconnects": self.signaling_disconnects.load(Ordering::Relaxed),
            "last_disconnect_reason": last_disconnect,
            "roams": crate::netwatch::roam_count(),
            "active_links": active_links,
            "active_phones": active_phones,
            "answers_ok": self.answers_ok.load(Ordering::Relaxed),
            "answers_failed": self.answers_failed.load(Ordering::Relaxed),
            "superseded_links": self.superseded_links.load(Ordering::Relaxed),
        })
    }
}

/// How the host answers dials on one signaling connection.
#[derive(Clone)]
pub struct AnswerContext {
    /// Only phones of this Stack user are admitted.
    pub owner_user_id: String,
    pub services: Arc<ServiceConfig>,
    /// ICE servers; `None` fetches `GET /v1/ice` per session.
    pub ice: IceSource,
    pub include_loopback: bool,
    pub exclude_cgnat: bool,
    /// Supervised: sealed replies the backend holds for this Mac (`mailbox.rs`).
    pub mailbox: Option<Arc<crate::mailbox::Mailbox>>,
    pub session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
}

#[derive(Clone)]
pub enum IceSource {
    Fixed(Vec<IceServer>),
    /// `GET /v1/ice` with a current access token (the signaling socket
    /// outlives any one token), cached while the credentials have half
    /// their lifetime left and refreshed ahead of the next dial, so an
    /// answer never waits on an HTTP round trip.
    Api {
        base_url: String,
        build_space: Option<BuildSpace>,
        tokens: Arc<Tokens>,
        cache: Arc<IceCache>,
        /// Singleflight lock so concurrent incoming dials share one `GET /v1/ice` fetch.
        fetching: Arc<tokio::sync::Mutex<()>>,
    },
}

/// A signaling socket up at least this long reconnects after `QUICK_RECONNECT`.
const LONG_LIVED: Duration = Duration::from_secs(20);
const QUICK_RECONNECT: Duration = Duration::from_millis(150);

/// How long an answer waits for `GET /v1/ice` when nothing is cached.
const ICE_BUDGET: Duration = Duration::from_secs(5);

impl IceSource {
    /// cmux's WebSocket relay for an answer of `device_id` (PROTOCOL.md
    /// "WebSocket relay"): on the backend this source asks for ICE servers,
    /// with a current access token at each join. `None` for fixed servers
    /// (tests, tools) and when `CMUX_MOBILE_RELAY=0` turns it off.
    pub fn relay(&self, device_id: &str) -> Option<cmux_mobile_link::dial::relay::RelayEndpoint> {
        let Self::Api { base_url, build_space, tokens, .. } = self else { return None };
        if std::env::var("CMUX_MOBILE_RELAY").is_ok_and(|value| value == "0") {
            return None;
        }
        let tokens = Arc::clone(tokens);
        Some(cmux_mobile_link::dial::relay::RelayEndpoint::new(
            base_url.clone(),
            build_space.clone(),
            device_id,
            move || {
                let tokens = Arc::clone(&tokens);
                Box::pin(async move { tokens.access_token().await.ok() })
            },
        ))
    }

    pub fn api(base_url: String, build_space: Option<BuildSpace>, tokens: Arc<Tokens>) -> Self {
        Self::Api {
            base_url,
            build_space,
            tokens,
            cache: Arc::new(IceCache::new()),
            fetching: Arc::new(tokio::sync::Mutex::new(())),
        }
    }

    /// The servers and whether they came from the cache.
    pub(crate) async fn servers(&self) -> (Vec<IceServer>, bool) {
        match self {
            Self::Fixed(servers) => (servers.clone(), true),
            Self::Api { base_url, build_space, tokens, cache, fetching } => {
                if let Some(servers) = cache.fresh() {
                    return (servers, true);
                }
                let _singleflight = fetching.lock().await;
                if let Some(servers) = cache.fresh() {
                    return (servers, true);
                }
                let token = match tokens.access_token().await {
                    Ok(token) => token,
                    Err(error) => {
                        tracing::warn!("no access token for GET /v1/ice ({error:#}); host candidates only");
                        return (Vec::new(), false);
                    }
                };
                let api = ApiClient::new(base_url, &token).with_build_space(build_space.clone());
                let (servers, cached) = cache.get(&api, ICE_BUDGET).await;
                if servers.is_empty()
                    && api.ice().await.is_err_and(|e| {
                        matches!(e, cmux_mobile_link::api::ApiError::Status { status: 401, .. })
                    })
                {
                    tokens.invalidate_token(&token).await;
                }
                (servers, cached)
            }
        }
    }

    /// A sleep can outlast TURN credentials while the platform's monotonic clock
    /// stands still. Never reuse pre-wake ICE credentials for the next phone dial.
    fn invalidate(&self) {
        if let Self::Api { cache, .. } = self {
            cache.clear();
        }
    }

    /// Measurement support (`CMUX_MOBILE_BASELINE`): fetch per answer, as before the cache.
    async fn servers_uncached(&self) -> (Vec<IceServer>, bool) {
        self.invalidate();
        self.servers().await
    }

    /// Keep the cache filled while the host runs: fetch now, then again
    /// whenever it is about to go stale.
    fn keep_fresh(&self) -> Option<tokio::task::JoinHandle<()>> {
        let Self::Api { .. } = self else { return None };
        let source = self.clone();
        Some(tokio::spawn(async move {
            loop {
                let (servers, _) = source.servers().await;
                let wait = if servers.is_empty() { Duration::from_secs(30) } else { Duration::from_secs(60) };
                tokio::time::sleep(wait).await;
            }
        }))
    }
}

/// When a phone first registered (`GET /v1/me/devices` `createdAt`), for the
/// pairing prompt. Every phone that may dial is the Mac owner's own device.
fn registration_lookup(
    base_url: String,
    build_space: Option<BuildSpace>,
    tokens: Arc<Tokens>,
) -> crate::pairing::RegistrationLookup {
    Arc::new(move |phone: String| {
        let (base_url, build_space, tokens) = (base_url.clone(), build_space.clone(), Arc::clone(&tokens));
        Box::pin(async move {
            let token = tokens.access_token().await.ok()?;
            let devices =
                ApiClient::new(&base_url, &token).with_build_space(build_space).my_devices().await.ok()?;
            devices
                .into_iter()
                .find(|d| d.device_id.eq_ignore_ascii_case(&phone) && d.kind != "mac")
                .and_then(|d| d.created_at)
                .and_then(|at| crate::pairing::epoch_millis(&at))
        })
    })
}

/// Why [`run`] returned: hostd stops for good and exits with the matching status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stopped {
    /// The owner removed this Mac (`removed`): registering again would undo that ([`EXIT_REMOVED`]).
    Removed,
    /// The service refused this Mac's device id: another account registered it (`403 not_owner`).
    /// Retrying with the same id never helps; the app makes a new id ([`EXIT_NOT_OWNED`]).
    DeviceNotOwned,
}

impl Stopped {
    /// The process exit status a supervisor reads.
    pub fn exit_status(self) -> i32 {
        match self {
            Self::Removed => EXIT_REMOVED,
            Self::DeviceNotOwned => EXIT_NOT_OWNED,
        }
    }
}

/// Run until the process is stopped, reconnecting with backoff. Returns only when
/// retrying cannot help ([`Stopped`]).
pub async fn run(config: HostConfig) -> Result<Stopped> {
    run_with_changes(config, crate::netwatch::changes()).await
}

async fn run_with_changes(
    config: HostConfig,
    mut changes: tokio::sync::watch::Receiver<u64>,
) -> Result<Stopped> {
    let tokens = Arc::new(Tokens::new(config.tokens.clone()));
    let mut services = config.services.clone();
    if let Some(pairing) = services.pairing.as_mut() {
        pairing.registration = Some(registration_lookup(
            config.base_url.clone(),
            config.build_space.clone(),
            Arc::clone(&tokens),
        ));
    }
    let services = Arc::new(services);
    // One ICE cache for the life of the process (reconnects keep it).
    let ice = IceSource::api(config.base_url.clone(), config.build_space.clone(), Arc::clone(&tokens));
    let _notifications = if crate::notify::enabled() {
        // Paired phones that gave a push key get sealed notifications (sealed_notify.rs).
        let sealer = services.pairing.as_ref().map(|pairing| {
            Arc::new(crate::sealed_notify::Sealer {
                mac: pairing.mac_device_id.clone(),
                identity: pairing.identity.clone(),
                trust: pairing.trust.clone(),
                push_keys: Arc::clone(&pairing.push_keys),
                acpmux: services.acpmux.clone(),
            })
        });
        Some(AbortTask(tokio::spawn(crate::notify::run(
            config.base_url.clone(),
            config.build_space.clone(),
            config.device_id.clone(),
            Arc::clone(&tokens),
            config.services.acpmux.clone(),
            Some(config.services.daemon_socket()),
            sealer,
            config.session_exposure.clone(),
        ))))
    } else {
        None
    };
    let mailbox = mailbox_for(&services, config.session_exposure.clone());
    // This Mac reaching the person's other machines through the same warm
    // socket (`link_socket.rs`); only with the app, which holds the identity key.
    let (signaling_now, signaling_watch) = tokio::sync::watch::channel(None::<SignalingClient>);
    let _machine_link = services.pairing.as_ref().map(|pairing| {
        let dialer = Arc::new(crate::link_socket::Dialer {
            device_id: config.device_id.clone(),
            device_name: config.device_name.clone(),
            base_url: config.base_url.clone(),
            build_space: config.build_space.clone(),
            tokens: Arc::clone(&tokens),
            ice: ice.clone(),
            signaling: signaling_watch.clone(),
            identity: pairing.identity.clone(),
            activity: Arc::clone(&pairing.activity),
            links: Default::default(),
        });
        let path = crate::link_socket::socket_path(&services.daemon_socket());
        AbortTask(tokio::spawn(async move {
            if let Err(error) = crate::link_socket::serve(path, dialer).await {
                tracing::warn!("machine link socket stopped: {error:#}");
            }
        }))
    });
    // Per-service byte rates for `cmux device traffic` (traffic.rs).
    let _traffic = AbortTask(tokio::spawn(crate::traffic::run_sampler()));
    // Phones keep their WireGuard sessions when the Mac changes networks.
    let _network_watch = AbortTask(tokio::spawn(crate::netwatch::run()));
    // Live tunnels can roam even while signaling is unreachable. Rehome resends
    // their latest endpoint announcements once the replacement socket connects.
    let _endpoint_refresh = AbortTask(tokio::spawn(crate::netwatch::refresh_endpoints(changes.clone())));
    // Test-only signal hooks, never in a normal install: only when the state
    // folder holds a `test-signals` file a rig created (PR #22555 review).
    if crate::config::default_state_dir().join("test-signals").exists() {
        tracing::warn!("test signals on (SIGUSR1 media black hole, SIGUSR2 media kill)");
        crate::media_session::spawn_test_signals();
    }
    let mut backoff = Duration::from_secs(1);
    let mut short_ok_backoff = Duration::from_secs(1);
    loop {
        control::emit(&Event::Connecting);
        let started = std::time::Instant::now();
        let attempt =
            connect_once(&config, &tokens, &services, &ice, &mailbox, &signaling_now, &mut changes).await;
        let reason = match attempt {
            Ok(reason) if removed(&reason) => {
                // Registering again would undo the owner's removal: stop for good.
                tracing::warn!(reason, "this Mac was removed from the account's devices; stopping");
                HostHealth::shared().note_disconnect(&reason);
                control::emit(&Event::Removed);
                return Ok(Stopped::Removed);
            }
            Ok(reason) if reason.starts_with("network changed") => {
                HostHealth::shared().note_disconnect(&reason);
                tracing::info!(reason, "reconnecting signaling after network change");
                backoff = Duration::from_secs(1);
                short_ok_backoff = Duration::from_secs(1);
                continue;
            }
            Ok(reason) => {
                HostHealth::shared().note_disconnect(&reason);
                tracing::warn!(reason, "signaling ended; reconnecting");
                // A socket that was up for a while and then reset (every Worker
                // deploy resets all sockets) comes back at once; repeated short-lived
                // closes back off exponentially so we never spin in a 1 s reconnect loop.
                if started.elapsed() > LONG_LIVED {
                    short_ok_backoff = Duration::from_secs(1);
                    backoff = QUICK_RECONNECT;
                } else {
                    backoff = short_ok_backoff;
                    short_ok_backoff = (short_ok_backoff * 2).min(Duration::from_secs(30));
                }
                reason
            }
            Err(error) if not_owner(&error) => {
                // Another account registered this device id (an id an older build kept for
                // whoever signed in first, say): the same id is refused every time.
                tracing::warn!("the service says another account owns this Mac's device id; stopping");
                HostHealth::shared().note_disconnect("not_owner");
                control::emit(&Event::DeviceNotOwned);
                return Ok(Stopped::DeviceNotOwned);
            }
            Err(error) => {
                let text = format!("{error:#}");
                HostHealth::shared().note_disconnect(&text);
                tracing::warn!("connection attempt failed: {text}");
                // Only a refusal of the token itself marks it refused; a network error or a
                // server error keeps it (the supervising app would otherwise refresh on every retry).
                if unauthorized(&error) {
                    tokens.invalidate().await;
                }
                backoff = (backoff * 2).min(Duration::from_secs(60));
                text
            }
        };
        control::emit(&Event::Waiting { reason, retry_in_seconds: backoff.as_secs() });
        tokio::select! {
            () = tokio::time::sleep(backoff) => {},
            Ok(()) = changes.changed() => {
                ice.invalidate();
                backoff = Duration::from_secs(1);
                short_ok_backoff = Duration::from_secs(1);
            }
        }
    }
}

/// Probe wait when a network change arrives while signaling is already connected.
const SIGNALING_NETCHANGE_PROBE: Duration = Duration::from_secs(2);

async fn connect_once(
    config: &HostConfig,
    tokens: &Arc<Tokens>,
    services: &Arc<ServiceConfig>,
    ice: &IceSource,
    mailbox: &Option<Arc<crate::mailbox::Mailbox>>,
    signaling_now: &tokio::sync::watch::Sender<Option<SignalingClient>>,
    changes: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<String> {
    let token = tokens.access_token().await.context("access token")?;
    let owner = config
        .owner_user_id
        .clone()
        .or_else(|| claims(&token).sub)
        .context("the access token has no sub; set CMUX_MOBILE_OWNER_USER_ID")?;
    let api = ApiClient::new(&config.base_url, &token).with_build_space(config.build_space.clone());
    let (machine_id, sibling_device_ids) = config.machine(&owner);
    let registration = DeviceRegistration {
        device_id: config.device_id.clone(),
        kind: "mac".into(),
        name: config.device_name.clone(),
        team_id: config.team_id.clone(),
        wg_public_key: None,
        machine_id,
        sibling_device_ids,
    };
    let register = api.register_device(&registration);
    let device = tokio::select! {
        biased;
        res = register => match res {
            Ok(device) => device,
            Err(error) => {
                if matches!(error, cmux_mobile_link::api::ApiError::Status { status: 401, .. }) {
                    tokens.invalidate_token(&token).await;
                }
                return Err(error).context("POST /v1/devices");
            }
        },
        Ok(()) = changes.changed() => {
            ice.invalidate();
            return Ok("network changed during registration".into());
        }
    };
    tracing::info!(device = %device, "registered");
    let connect = SignalingClient::connect_in(
        &config.base_url,
        &token,
        &config.team_id,
        &config.device_id,
        config.build_space.as_ref(),
    );
    let signaling = tokio::select! {
        biased;
        res = connect => match res {
            Ok(signaling) => signaling,
            Err(error) => {
                if matches!(error, cmux_mobile_link::signaling::SignalingError::Unauthorized) {
                    tokens.invalidate_token(&token).await;
                }
                return Err(error).context("signaling connect");
            }
        },
        Ok(()) = changes.changed() => {
            ice.invalidate();
            return Ok("network changed during connect".into());
        }
    };
    HostHealth::shared().note_connect();
    // Cancellation on wake/network change must close the old socket and stop
    // its auxiliary tasks; dropping a SignalingClient alone does neither.
    signaling_now.send_replace(Some(signaling.clone()));
    let mut lifetime = ConnectionLifetime {
        signaling: signaling.clone(),
        tasks: Vec::new(),
        published: signaling_now.clone(),
    };
    tracing::info!(device_id = config.device_id, "signaling connected");
    // Sessions of the previous socket (WireGuard tunnels outlive it) send
    // their `bye` on this one now.
    let moved = dial::wireguard::rehome(&signaling);
    if moved > 0 {
        tracing::info!(moved, "WireGuard sessions moved to the new signaling socket");
    }
    control::emit(&Event::Online { device_id: config.device_id.clone(), team_id: config.team_id.clone() });
    let context = AnswerContext {
        owner_user_id: owner,
        services: Arc::clone(services),
        ice: ice.clone(),
        include_loopback: config.include_loopback,
        exclude_cgnat: config.exclude_cgnat,
        mailbox: mailbox.clone(),
        session_exposure: config.session_exposure.clone(),
    };
    let refresher = if std::env::var_os("CMUX_MOBILE_BASELINE").is_some() { None } else { ice.keep_fresh() };
    if let Some(task) = refresher {
        lifetime.tasks.push(task);
    }
    let serve = serve_signaling(signaling.clone(), context);
    tokio::pin!(serve);
    loop {
        tokio::select! {
            biased;
            reason = &mut serve => return Ok(reason),
            Ok(()) = changes.changed() => {
                ice.invalidate();
                // Probe the live signaling socket before tearing it down: a non-breaking
                // network event (e.g. secondary interface change) keeps a healthy socket alive.
                if signaling.probe(SIGNALING_NETCHANGE_PROBE).await {
                    tracing::info!("signaling socket survived network change; keeping connection");
                } else {
                    tracing::info!("signaling socket did not answer probe after network change; reconnecting");
                    return Ok("network changed".into());
                }
            }
        }
    }
}

/// Owns all per-connection work, including when a wake cancels an attempt.
struct ConnectionLifetime {
    signaling: SignalingClient,
    tasks: Vec<tokio::task::JoinHandle<()>>,
    /// Where the machine link finds the socket to dial on; emptied with it.
    published: tokio::sync::watch::Sender<Option<SignalingClient>>,
}

impl Drop for ConnectionLifetime {
    fn drop(&mut self) {
        self.published.send_replace(None);
        self.signaling.close();
        for task in &self.tasks {
            task.abort();
        }
    }
}

/// hostd's exit status after the owner removed this Mac (`removed`): a supervisor must not restart it.
pub const EXIT_REMOVED: i32 = 78;

/// hostd's exit status after the service refused this Mac's device id (`not_owner`): the app
/// forgets that id for the account and starts hostd with a new one.
pub const EXIT_NOT_OWNED: i32 = 79;

/// Whether the signaling socket closed because the owner removed this device
/// (`DELETE /v1/devices/:id` closes it with 4002 `removed`, PROTOCOL.md). Only that
/// reason: a hub before 2026-11-29 also closed a Mac it had not heard from in a while
/// with 4002 `silent` (cmux#52200), which is a lost connection, not a removal; reading
/// it as one stopped hostd for good and left the Mac offline until Allow Again.
pub fn removed(reason: &str) -> bool {
    reason.trim_end() == "signaling closed by server: 4002 removed"
}

/// Whether registering this device was refused because another account owns its id
/// (`POST /v1/devices` answered `403 not_owner`, PROTOCOL.md).
pub fn not_owner(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        matches!(
            cause.downcast_ref::<cmux_mobile_link::api::ApiError>(),
            Some(cmux_mobile_link::api::ApiError::Status { status: 403, body }) if body.contains("\"not_owner\"")
        )
    })
}

/// Whether `error` is the backend refusing the access token (HTTP 401 from the API or
/// the signaling upgrade).
pub fn unauthorized(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        if let Some(cmux_mobile_link::api::ApiError::Status { status, .. }) =
            cause.downcast_ref::<cmux_mobile_link::api::ApiError>()
        {
            return *status == 401;
        }
        matches!(
            cause.downcast_ref::<cmux_mobile_link::signaling::SignalingError>(),
            Some(cmux_mobile_link::signaling::SignalingError::Unauthorized)
        )
    })
}

/// The mailbox of a supervised hostd: its pairing's keys and trust, the
/// services a link reaches, and the replies already spent (on disk).
fn mailbox_for(
    services: &ServiceConfig,
    session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) -> Option<Arc<crate::mailbox::Mailbox>> {
    let pairing = services.pairing.as_ref()?;
    let daemon_socket = services
        .default_socket
        .clone()
        .unwrap_or_else(|| services.tui_socket_dir.join(format!("{}.sock", services.default_session)));
    Some(Arc::new(crate::mailbox::Mailbox {
        mac: pairing.mac_device_id.clone(),
        trust: pairing.trust.clone(),
        identity: pairing.identity.clone(),
        spent: Arc::clone(&pairing.spent_replies),
        key_wait: crate::pairing::TRUST_WAIT,
        applier: Arc::new(crate::mailbox_apply::LiveApplier {
            acpmux: services.acpmux.clone(),
            daemon_socket,
            chief_socket: services.chief_socket.clone(),
            session_exposure,
        }),
    }))
}

/// How long hostd waits before it tries an item it could not settle again.
const MAILBOX_RETRY: std::time::Duration = std::time::Duration::from_secs(30);

/// Checks and applies a `mailbox` frame in the background, then acks every
/// settled item (signed). An item it could not settle yet (the app has not
/// sent its keys, a service is out of reach) is not acknowledged: it stays
/// queued at the backend and is tried again here while the socket lives.
/// Without pairing (unsupervised) nothing is applied.
pub fn answer_mailbox(
    signaling: &SignalingClient,
    mailbox: Option<Arc<crate::mailbox::Mailbox>>,
    items: Vec<cmux_mobile_link::signaling::MailboxItem>,
) {
    let signaling = signaling.clone();
    tokio::spawn(async move {
        let Some(mailbox) = mailbox else {
            let results = items
                .into_iter()
                .take(crate::mailbox::MAX_ITEMS)
                .map(|item| cmux_mobile_link::signaling::MailboxResult {
                    id: item.id,
                    applied: false,
                    reason: Some("not_paired".into()),
                    sig: None,
                })
                .collect();
            if let Err(error) = signaling.send_mailbox_ack(results) {
                tracing::warn!(%error, "mailbox ack not sent");
            }
            return;
        };
        let mut items = items;
        while !items.is_empty() && signaling.closed_reason().is_none() {
            let handled = mailbox.handle(items, crate::mailbox::now()).await;
            if !handled.results.is_empty()
                && let Err(error) = signaling.send_mailbox_ack(handled.results)
            {
                tracing::warn!(%error, "mailbox ack not sent");
                return;
            }
            items = handled.later;
            if !items.is_empty() {
                tokio::time::sleep(MAILBOX_RETRY).await;
            }
        }
    });
}

/// Answer every admitted dial on `signaling` until it closes; returns the
/// close reason.
pub async fn serve_signaling(signaling: SignalingClient, context: AnswerContext) -> String {
    let mut events = signaling.events();
    loop {
        let session = tokio::select! {
            session = signaling.next_session() => match session {
                Some(session) => session,
                None => return signaling.closed_reason().unwrap_or_else(|| "signaling closed".into()),
            },
            // A queue, not an event: frames sent right after `hello` wait for this loop.
            Some(items) = signaling.next_mailbox() => {
                answer_mailbox(&signaling, context.mailbox.clone(), items);
                continue;
            }
            event = events.recv() => match event {
                Ok(cmux_mobile_link::signaling::SignalingEvent::Disconnected(reason)) => return reason,
                Ok(cmux_mobile_link::signaling::SignalingEvent::Error { code, message, session_id }) => {
                    tracing::debug!(code, message, ?session_id, "backend error");
                    continue;
                }
                Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => return "signaling closed".into(),
            },
        };
        let envelope = session.first;
        let media_for = dial::media_session_for(&envelope.payload).map(str::to_owned);
        let kind = TransportKind::for_first_signal(&envelope.payload);
        if kind.is_none() && media_for.is_none() {
            continue;
        }
        if !admitted(&envelope, &context.owner_user_id) {
            tracing::warn!(from = envelope.from, user = ?envelope.from_user_id, "refusing a dial from another user");
            signaling.unsubscribe(&envelope.session_id);
            let _ = signaling.send_signal(
                &envelope.from,
                &envelope.session_id,
                SignalPayload::Bye { reason: "not_admitted".into() },
            );
            continue;
        }
        let session_events = SessionEvents {
            session: session.events,
            backend: signaling.events(),
            session_id: envelope.session_id.clone(),
        };
        match (kind, media_for) {
            (Some(kind), _) => {
                tokio::spawn(answer_session(
                    signaling.clone(),
                    envelope,
                    session_events,
                    kind,
                    context.clone(),
                ));
            }
            (None, Some(link)) => {
                tokio::spawn(crate::media_session::answer(
                    signaling.clone(),
                    envelope,
                    session_events,
                    link,
                    context.clone(),
                ));
            }
            (None, None) => {}
        }
    }
}

/// Measurement support: drop this many of every 1000 outgoing video RTP
/// packets (below the NACK responder, as a lossy path would), from
/// `CMUX_MOBILE_VIDEO_DROP_PERMILLE` or the file `$CMUX_MOBILE_STATE_DIR/video-drop-permille`
/// (the app starts hostd with its own environment; the file applies to the
/// next link without a restart).
pub(crate) fn video_drop_permille() -> u32 {
    measurement_knob("CMUX_MOBILE_VIDEO_DROP_PERMILLE", "video-drop-permille").unwrap_or(0).min(500) as u32
}

/// Measurement support (WireGuard lane only): a bottleneck for outgoing
/// video RTP in kbit/s, from `CMUX_MOBILE_VIDEO_CAP_KBPS` or the file
/// `$CMUX_MOBILE_STATE_DIR/video-cap-kbps`. 0 or absent: none.
fn video_cap_bps() -> u64 {
    measurement_knob("CMUX_MOBILE_VIDEO_CAP_KBPS", "video-cap-kbps").unwrap_or(0).min(1_000_000) * 1000
}

/// A number from the environment, else from a file in `$CMUX_MOBILE_STATE_DIR`.
pub(crate) fn measurement_knob(variable: &str, file: &str) -> Option<u64> {
    let from_file = std::env::var_os("CMUX_MOBILE_STATE_DIR")
        .and_then(|dir| std::fs::read_to_string(std::path::Path::new(&dir).join(file)).ok());
    std::env::var(variable).ok().or(from_file).and_then(|v| v.trim().parse().ok())
}

/// v1 admission (PROTOCOL.md): the dialing phone belongs to the Mac's own
/// Stack user, as stamped by the backend in `fromUserId`. Missing means deny.
pub fn admitted(envelope: &SignalEnvelope, owner_user_id: &str) -> bool {
    envelope.from_user_id.as_deref() == Some(owner_user_id)
}

async fn answer_session(
    signaling: SignalingClient,
    first: SignalEnvelope,
    events: SessionEvents,
    kind: TransportKind,
    context: AnswerContext,
) {
    let mut peer = Peer {
        device_id: first.from.clone(),
        session_id: first.session_id.clone(),
        video: None,
        session_exposure: context.session_exposure.clone(),
    };
    let session_id = first.session_id.clone();
    let timeline = Timeline::new();
    timeline.mark("offer_received");
    let baseline = std::env::var_os("CMUX_MOBILE_BASELINE").is_some();
    let (ice_servers, cached) =
        if baseline { context.ice.servers_uncached().await } else { context.ice.servers().await };
    timeline.mark(if cached { "ice_servers_cached" } else { "ice_servers_fetched" });
    let options = DialOptions {
        ice_servers,
        relay: context.ice.relay(signaling.device_id()),
        include_loopback: context.include_loopback,
        exclude_cgnat: context.exclude_cgnat,
        timeline: timeline.clone(),
        stock_ice_waits: baseline,
        // Browser video on the media lane: a WebRTC track, or RTP inside the
        // WireGuard tunnel (CMUX_MOBILE_VIDEO_LANE=0 turns it off;
        // CMUX_MOBILE_VIDEO_DROP_PERMILLE simulates a lossy path, CMUX_MOBILE_VIDEO_CAP_KBPS
        // a capped one on WireGuard).
        video_lane: std::env::var("CMUX_MOBILE_VIDEO_LANE").map_or(true, |v| v != "0"),
        video_drop_permille: video_drop_permille(),
        video_cap_bps: video_cap_bps(),
        // A WebRTC media session beside a WireGuard link carries browser
        // video while it works (media_session.rs; CMUX_MOBILE_WEBRTC_MEDIA=0 turns
        // it off).
        webrtc_media: std::env::var("CMUX_MOBILE_WEBRTC_MEDIA").map_or(true, |v| v != "0"),
        // The corporate network simulations, as on the phone (PROTOCOL.md
        // "Corporate networks"): CMUX_MOBILE_DEV_DROP_WIREGUARD=1 drops every
        // WireGuard-shaped UDP datagram, CMUX_MOBILE_DEV_PROXY_ONLY=1 lets
        // TURN over TLS out only through the system's proxy.
        drop_wireguard_udp: std::env::var_os("CMUX_MOBILE_DEV_DROP_WIREGUARD").is_some(),
        egress: cmux_mobile_link::egress::Egress {
            require_proxy: std::env::var_os("CMUX_MOBILE_DEV_PROXY_ONLY").is_some(),
            ..Default::default()
        },
        block_udp: std::env::var_os("CMUX_MOBILE_DEV_PROXY_ONLY").is_some(),
        ..DialOptions::default()
    };
    let connected = match dial::answer(&signaling, first, events, &options, LinkConfig::default()).await {
        Ok(connected) => {
            HostHealth::shared().note_answer_ok();
            connected
        }
        Err(error) => {
            if matches!(error, cmux_mobile_link::DialError::Bye(_)) {
                tracing::info!(session_id, ?kind, %error, timings = %timeline.summary(), "answer ended by peer");
            } else {
                HostHealth::shared().note_answer_failed();
                tracing::warn!(session_id, ?kind, %error, timings = %timeline.summary(), "answer failed");
            }
            return;
        }
    };
    HostHealth::shared().register_link(&peer.device_id, &session_id, connected.link.clone());
    let path = *connected.path.borrow();
    if let Some(cmux_mobile_link::media::MediaLane::Out(video)) = connected.link.media() {
        peer.video = Some(video);
    }
    tracing::info!(session_id, ?kind, ?path, phone = peer.device_id, video = peer.video.is_some(), timings = %timeline.summary(), "link up");
    control::emit(&Event::PhoneUp {
        session_id: session_id.clone(),
        phone_device_id: peer.device_id.clone(),
        transport: control::transport_name(kind).into(),
        path: control::path_name(path).into(),
    });
    let mut paths = connected.path.clone();
    let path_session = session_id.clone();
    let path_watch = tokio::spawn(async move {
        while paths.changed().await.is_ok() {
            let path = *paths.borrow_and_update();
            // A WireGuard link can move between direct, TURN and TURN over
            // TLS after link up (roams, a direct path found again); this says when.
            tracing::info!(session_id = path_session, ?path, "link path changed");
            control::emit(&Event::PhonePath {
                session_id: path_session.clone(),
                path: control::path_name(path).into(),
            });
        }
    });
    let auth = Arc::new(crate::pairing::LinkAuth::with_tunnel_keys(connected.tunnel_keys.clone()));
    // The phone may open a WebRTC media session for this link's video.
    let _hybrid = match (&peer.video, connected.webrtc_media) {
        (Some(video), true) => Some(crate::media_session::register(
            &session_id,
            &peer.device_id,
            video.clone(),
            Arc::clone(&auth),
            context.services.pairing.is_some(),
            connected.link.closed_state(),
        )),
        _ => None,
    };
    // The owner removed this phone (Settings > Mobile > Remove): end its link now.
    let mut drops = control::drops();
    let removable = connected.link.clone();
    let phone = peer.device_id.to_lowercase();
    let drop_watch = tokio::spawn(async move {
        loop {
            match drops.recv().await {
                Ok(id) if id == phone => {
                    removable.close("removed");
                    return;
                }
                Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(_) => return,
            }
        }
    });
    let mut first = true;
    while let Some(incoming) = connected.link.accept().await {
        if first {
            first = false;
            timeline.mark("first_channel");
            tracing::info!(session_id, timings = %timeline.summary(), "first channel");
            HostHealth::shared().promote_link(&peer.device_id, &session_id);
        }
        // In open order: a channel opened after `auth` waits for it. One
        // `auth` runs at a time per link.
        if incoming.service == "auth" && context.services.pairing.is_some() && !auth.try_begin() {
            tokio::spawn(services::refuse(incoming, "busy", "this iPhone's pairing is already running"));
            continue;
        }
        if incoming.service == "auth" && context.services.pairing.is_none() {
            auth.begin();
        }
        tokio::spawn(services::serve(
            Arc::clone(&context.services),
            peer.clone(),
            Arc::clone(&auth),
            incoming,
        ));
    }
    let reason = connected.link.closed().await;
    HostHealth::shared().remove_link(&peer.device_id, &session_id);
    path_watch.abort();
    drop_watch.abort();
    tracing::info!(session_id, reason, "link down");
    control::emit(&Event::PhoneDown { session_id, reason });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_4002_close_is_a_removal() {
        assert!(removed("signaling closed by server: 4002 removed"));
        // The hub's reaper of a quiet Mac is a lost connection: reconnect, never stop.
        assert!(!removed("signaling closed by server: 4002 silent"));
        assert!(!removed("signaling closed by server: 4005 silent"));
        assert!(!removed("signaling closed by server: 4000 replaced"));
        assert!(!removed("signaling closed by server: 4001 moved"));
        assert!(!removed("signaling read failed: 4002"));
        assert!(!removed("signaling socket closed"));
    }

    #[test]
    fn only_a_not_owner_refusal_of_the_registration_stops_hostd() {
        let refused = anyhow::Error::new(cmux_mobile_link::api::ApiError::Status {
            status: 403,
            body: r#"{"error":{"code":"not_owner","message":"this deviceId belongs to another user"}}"#
                .into(),
        })
        .context("POST /v1/devices");
        assert!(not_owner(&refused));
        let member = anyhow::Error::new(cmux_mobile_link::api::ApiError::Status {
            status: 403,
            body: r#"{"error":{"code":"not_member","message":"not a member"}}"#.into(),
        })
        .context("POST /v1/devices");
        assert!(!not_owner(&member));
        assert!(!not_owner(&anyhow::anyhow!("signaling connect")));
        assert_eq!(Stopped::DeviceNotOwned.exit_status(), 79);
        assert_eq!(Stopped::Removed.exit_status(), 78);
    }

    #[test]
    fn only_a_401_marks_the_token_refused() {
        let refused =
            anyhow::Error::new(cmux_mobile_link::api::ApiError::Status { status: 401, body: String::new() })
                .context("POST /v1/devices");
        assert!(unauthorized(&refused));
        assert!(unauthorized(&anyhow::Error::new(cmux_mobile_link::signaling::SignalingError::Unauthorized)));
        // Another failed upgrade (a 502 from the edge) is not a refused token.
        let upgrade = anyhow::Error::new(cmux_mobile_link::signaling::SignalingError::Connect(
            "HTTP error: 502 Bad Gateway".into(),
        ));
        assert!(!unauthorized(&upgrade));
        let server =
            anyhow::Error::new(cmux_mobile_link::api::ApiError::Status { status: 502, body: String::new() });
        assert!(!unauthorized(&server));
        assert!(!unauthorized(&anyhow::Error::new(cmux_mobile_link::api::ApiError::Http("dns".into()))));
        assert!(!unauthorized(&anyhow::anyhow!("the app sent no access token")));
    }
}

/// Scope a process watcher to the host loop, including removal and cancellation.
struct AbortTask(tokio::task::JoinHandle<()>);
impl Drop for AbortTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[cfg(test)]
#[path = "host_recovery_tests.rs"]
mod recovery_tests;
