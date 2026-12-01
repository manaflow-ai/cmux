//! The host loop: register, hold the signaling socket, admit and answer
//! dials, and serve each link's channels.

use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use cmux_mobile_link::api::{ApiClient, DeviceRegistration, IceCache, IceServer};
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::signaling::{SignalEnvelope, SignalPayload};
use cmux_mobile_link::{BuildSpace, DialOptions, LinkConfig, SignalingClient, Timeline, TransportKind};

use crate::auth::{Tokens, claims};
use crate::config::{HostConfig, ServiceConfig};
use crate::control::{self, Event};
use crate::services::{self, Peer};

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
    /// answer never waits on an HTTP round trip. After a wake or a network
    /// change the last servers stay, stale: an answer uses them at once and
    /// a refresh runs beside it, for the next answer.
    Api {
        base_url: String,
        build_space: Option<BuildSpace>,
        tokens: Arc<Tokens>,
        cache: Arc<IceCache>,
        /// A background refresh is running (one at a time).
        refreshing: Arc<std::sync::atomic::AtomicBool>,
    },
}

/// A signaling socket up at least this long reconnects after `QUICK_RECONNECT`.
const LONG_LIVED: Duration = Duration::from_secs(20);
const QUICK_RECONNECT: Duration = Duration::from_millis(150);

/// How long an answer waits for `GET /v1/ice` when nothing was ever fetched
/// (the first answer of this process, or after a failed first fetch).
const ICE_BUDGET: Duration = Duration::from_secs(5);

/// Measurement only: answer as before stale ICE servers were kept (a wake
/// or a network change drops them, and the next answer waits for
/// `GET /v1/ice`). Off by default; tests turn it on for their baseline.
static FETCH_AFTER_WAKE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Measurement only (see [`FETCH_AFTER_WAKE`]).
pub fn set_fetch_after_wake(on: bool) {
    FETCH_AFTER_WAKE.store(on, std::sync::atomic::Ordering::Relaxed);
}

/// The timelines of this process's latest answers, newest last, so a test
/// can read why an answer took its time from its marks (where the ICE
/// servers came from, whether `wg-resp` waited for the STUN gather) and
/// not from a stopwatch that a busy machine stretches.
static ANSWER_TIMELINES: std::sync::Mutex<std::collections::VecDeque<(String, Timeline)>> =
    std::sync::Mutex::new(std::collections::VecDeque::new());
const ANSWER_TIMELINES_KEPT: usize = 32;

fn keep_answer_timeline(session_id: &str, timeline: &Timeline) {
    let mut kept = ANSWER_TIMELINES.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if kept.len() == ANSWER_TIMELINES_KEPT {
        kept.pop_front();
    }
    kept.push_back((session_id.to_owned(), timeline.clone()));
}

/// The Mac-side timeline of the answer to session `session_id`, while it
/// is one of the latest [`ANSWER_TIMELINES_KEPT`] answers.
pub fn answer_timeline(session_id: &str) -> Option<Timeline> {
    let kept = ANSWER_TIMELINES.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    kept.iter().rev().find(|(id, _)| id == session_id).map(|(_, timeline)| timeline.clone())
}

/// Where an answer's ICE servers came from (its timeline mark).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IceOrigin {
    /// Fresh in the cache (or fixed).
    Cached,
    /// The last ones, past a wake, a network change or their lifetime; a
    /// refresh runs in the background.
    Stale,
    /// Fetched while the answer waited.
    Fetched,
}

impl IceOrigin {
    fn mark(self) -> &'static str {
        match self {
            Self::Cached => "ice_servers_cached",
            Self::Stale => "ice_servers_stale",
            Self::Fetched => "ice_servers_fetched",
        }
    }
}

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
            refreshing: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        }
    }

    /// The servers for an answer and where they came from. Only with
    /// nothing ever fetched does this wait (at most [`ICE_BUDGET`]).
    pub async fn servers(&self) -> (Vec<IceServer>, IceOrigin) {
        match self {
            Self::Fixed(servers) => (servers.clone(), IceOrigin::Cached),
            Self::Api { cache, .. } => {
                if let Some(servers) = cache.fresh() {
                    return (servers, IceOrigin::Cached);
                }
                if !FETCH_AFTER_WAKE.load(std::sync::atomic::Ordering::Relaxed)
                    && let Some(servers) = cache.last()
                {
                    self.refresh_in_background();
                    return (servers, IceOrigin::Stale);
                }
                (self.fetch().await, IceOrigin::Fetched)
            }
        }
    }

    /// `GET /v1/ice` within [`ICE_BUDGET`], into the cache; no servers when
    /// it fails.
    async fn fetch(&self) -> Vec<IceServer> {
        let Self::Api { base_url, build_space, tokens, cache, .. } = self else { return Vec::new() };
        let token = match tokens.access_token().await {
            Ok(token) => token,
            Err(error) => {
                tracing::warn!("no access token for GET /v1/ice ({error:#}); host candidates only");
                return Vec::new();
            }
        };
        let api = ApiClient::new(base_url, &token).with_build_space(build_space.clone());
        cache.get(&api, ICE_BUDGET).await.0
    }

    /// Fetch fresh servers beside the caller, unless a refresh runs already.
    fn refresh_in_background(&self) {
        let Self::Api { refreshing, .. } = self else { return };
        if refreshing.swap(true, std::sync::atomic::Ordering::AcqRel) {
            return;
        }
        let source = self.clone();
        let flag = Arc::clone(refreshing);
        tokio::spawn(async move {
            source.fetch().await;
            flag.store(false, std::sync::atomic::Ordering::Release);
        });
    }

    /// A sleep can outlast TURN credentials while the platform's monotonic
    /// clock stands still, and a network change may need other servers: the
    /// cached ones are stale now. They are kept for the next answer, which
    /// would otherwise wait for `GET /v1/ice`, and a refresh starts at once.
    pub fn invalidate(&self) {
        if let Self::Api { cache, .. } = self {
            if FETCH_AFTER_WAKE.load(std::sync::atomic::Ordering::Relaxed) {
                cache.clear();
                return;
            }
            cache.mark_stale();
            self.refresh_in_background();
        }
    }

    /// Measurement support (`CMUX_MOBILE_BASELINE`): fetch per answer, as before the cache.
    async fn servers_uncached(&self) -> (Vec<IceServer>, IceOrigin) {
        if let Self::Api { cache, .. } = self {
            cache.clear();
        }
        self.servers().await
    }

    /// Keep the cache filled while the host runs: fetch now, then again
    /// whenever it is about to go stale.
    fn keep_fresh(&self) -> Option<tokio::task::JoinHandle<()>> {
        let Self::Api { cache, .. } = self else { return None };
        let source = self.clone();
        let cache = Arc::clone(cache);
        Some(tokio::spawn(async move {
            loop {
                let servers = match cache.fresh() {
                    Some(servers) => servers,
                    None => source.fetch().await,
                };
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
    // Off the first keystroke's path (services::warm_contract).
    let _ = crate::services::warm_contract();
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
    // The relay cache's copy of this Mac's chats for phones to read while it sleeps
    // (`relay_feed.rs`); only with `LINK_RELAY_CACHE=on` and the app's identity key.
    let _relay_feed = (crate::relay_feed::enabled() && services.pairing.is_some()).then(|| {
        AbortTask(tokio::spawn(crate::relay_feed::run(
            Arc::clone(&services),
            crate::relay_feed::cache_base_url(&config.base_url),
            config.build_space.clone(),
            config.device_id.clone(),
            Arc::clone(&tokens),
            config.session_exposure.clone(),
            crate::relay_feed::FeedTiming::default(),
        )))
    });
    let mailbox = mailbox_for(&services, config.session_exposure.clone());
    // Phones beside this Mac link through its local hub with no Worker and
    // no internet (local_link.rs); it outlives every Worker reconnect.
    let _local_link = crate::local_link::start(&config, &services, &mailbox).await;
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
            pairing: Some(pairing.clone()),
        });
        let path = crate::link_socket::socket_path(&services.daemon_socket());
        AbortTask(tokio::spawn(async move {
            if let Err(error) = crate::link_socket::serve(path, dialer).await {
                tracing::warn!("machine link socket stopped: {error:#}");
            }
        }))
    });
    // The app signed out: the service hears it too (PROTOCOL.md "Signed-out Macs").
    let _signed_out = AbortTask(tokio::spawn(crate::needs_you::tell_service(signaling_watch.clone())));
    // Per-service byte rates for `cmux device traffic` (traffic.rs).
    let _traffic = AbortTask(tokio::spawn(crate::traffic::run_sampler()));
    // Phones keep their WireGuard sessions when the Mac changes networks.
    let _network_watch = AbortTask(tokio::spawn(crate::netwatch::run()));
    // NAT port mapping (portmap.rs): sessions answered from now on ask the
    // home router for a public port, in the background; off with
    // CMUX_MOBILE_PORTMAP=0. A network change roams each session, which maps
    // its new socket and deletes the old mapping.
    crate::portmap::install();
    // Live tunnels can roam even while signaling is unreachable. Rehome resends
    // their latest endpoint announcements once the replacement socket connects.
    let _endpoint_refresh = AbortTask(tokio::spawn(crate::netwatch::refresh_endpoints(changes.clone())));
    // Test-only signal hooks, never in a normal install: only when the state
    // folder holds a `test-signals` file a rig created (PR #22555 review).
    if crate::config::default_state_dir().join("test-signals").exists() {
        tracing::warn!("test signals on (SIGUSR1 media black hole, SIGUSR2 media kill)");
        crate::media_session::spawn_test_signals();
    }
    // The LAN direct path (lan.rs): runs whether or not signaling is up, so a
    // phone on this Mac's network reaches it with the internet down.
    let _lan =
        crate::lan::start(Arc::clone(&services), config.include_loopback, config.session_exposure.clone())
            .await
            .map(AbortTask);
    let mut backoff = Duration::from_secs(1);
    loop {
        control::emit(&Event::Connecting);
        let started = std::time::Instant::now();
        let attempt = tokio::select! {
            // Process a server removal first if both events are ready.
            biased;
            result = connect_once(&config, &tokens, &services, &ice, &mailbox, &signaling_now) => result,
            Ok(()) = changes.changed() => {
                ice.invalidate();
                backoff = Duration::from_secs(1);
                continue;
            }
        };
        let reason = match attempt {
            Ok(reason) if removed(&reason) => {
                // Registering again would undo the owner's removal: stop for good.
                tracing::warn!(reason, "this Mac was removed from the account's devices; stopping");
                control::emit(&Event::Removed);
                return Ok(Stopped::Removed);
            }
            Ok(reason) => {
                tracing::warn!(reason, "signaling ended; reconnecting");
                // A socket that was up for a while and then reset (every Worker
                // deploy resets all sockets) comes back at once, so a phone
                // dialing now finds the Mac; quick repeated failures back off.
                backoff =
                    if started.elapsed() > LONG_LIVED { QUICK_RECONNECT } else { Duration::from_secs(1) };
                reason
            }
            Err(error) if not_owner(&error) => {
                // Another account registered this device id (an id an older build kept for
                // whoever signed in first, say): the same id is refused every time.
                tracing::warn!("the service says another account owns this Mac's device id; stopping");
                control::emit(&Event::DeviceNotOwned);
                return Ok(Stopped::DeviceNotOwned);
            }
            Err(error) => {
                tracing::warn!("connection attempt failed: {error:#}");
                // Only a refusal of the token itself marks it refused; a network error or a
                // server error keeps it (the supervising app would otherwise refresh on every retry).
                if unauthorized(&error) {
                    tokens.invalidate().await;
                }
                backoff = (backoff * 2).min(Duration::from_secs(60));
                format!("{error:#}")
            }
        };
        control::emit(&Event::Waiting { reason, retry_in_seconds: backoff.as_secs() });
        tokio::select! {
            () = tokio::time::sleep(backoff) => {},
            Ok(()) = changes.changed() => {
                ice.invalidate();
                backoff = Duration::from_secs(1);
            }
        }
    }
}

async fn connect_once(
    config: &HostConfig,
    tokens: &Arc<Tokens>,
    services: &Arc<ServiceConfig>,
    ice: &IceSource,
    mailbox: &Option<Arc<crate::mailbox::Mailbox>>,
    signaling_now: &tokio::sync::watch::Sender<Option<SignalingClient>>,
) -> Result<String> {
    let token = tokens.access_token().await.context("access token")?;
    let owner = config
        .owner_user_id
        .clone()
        .or_else(|| claims(&token).sub)
        .context("the access token has no sub; set CMUX_MOBILE_OWNER_USER_ID")?;
    let api = ApiClient::new(&config.base_url, &token).with_build_space(config.build_space.clone());
    let (machine_id, sibling_device_ids) = config.machine(&owner);
    let device = api
        .register_device(&DeviceRegistration {
            device_id: config.device_id.clone(),
            kind: "mac".into(),
            model_kind: config.device_kind.clone(),
            name: config.device_name.clone(),
            team_id: config.team_id.clone(),
            wg_public_key: None,
            machine_id,
            sibling_device_ids,
        })
        .await
        .context("POST /v1/devices")?;
    tracing::info!(device = %device, "registered");
    let signaling = SignalingClient::connect_in(
        &config.base_url,
        &token,
        &config.team_id,
        &config.device_id,
        config.build_space.as_ref(),
    )
    .await
    .context("signaling connect")?;
    // Relay first (the answers' default): a phone's early `wg-relay` opens its session.
    signaling.accept_early_relay_cue(DialOptions::default().relay_first);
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
    Ok(serve_signaling(signaling, context).await)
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
        cursor: Arc::clone(&pairing.mailbox_cursor),
        order: Default::default(),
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

/// Whether this Mac takes relay-held sends (RFD 0142 R8; `CMUX_MOBILE_RELAY_HOLD=1`, off by default).
fn relay_hold() -> bool {
    std::env::var("CMUX_MOBILE_RELAY_HOLD").is_ok_and(|v| v == "1")
}

/// Relay-held sends on answered session `session_id` (RFD 0142 R8): each `held_item` the relay drains to this
/// Mac's socket goes through the mailbox like a mailbox frame (its spent ids apply an id once, whichever
/// route carried it), and every settled one is acked over the relay. Ends with the session.
pub fn drain_relay_held(session_id: &str, mailbox: Arc<crate::mailbox::Mailbox>) {
    let Some(ports) = cmux_mobile_link::dial::wireguard::relay_hold_port(session_id, false) else { return };
    let session = session_id.to_owned();
    tokio::spawn(cmux_mobile_link::hold_route::drain_held(ports, move |items| {
        let (mailbox, session) = (Arc::clone(&mailbox), session.clone());
        async move {
            let items: Vec<_> = items
                .into_iter()
                .map(|item| cmux_mobile_link::signaling::MailboxItem {
                    id: item.id,
                    from: item.from,
                    sealed: item.sealed,
                    at: None,
                    seq: None,
                })
                .collect();
            let count = items.len();
            let handled = mailbox.handle(items, crate::mailbox::now()).await;
            tracing::info!(
                session_id = session,
                held = count,
                settled = handled.results.len(),
                "relay-held items"
            );
            handled.results.into_iter().map(|result| result.id).collect()
        }
    }));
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
    // Before anything that waits (the ICE fetch): a LAN link that comes up
    // meanwhile still ends this answer.
    let lan_up = lan_link_up_of(&first.from);
    let peer = Peer {
        device_id: first.from.clone(),
        session_id: first.session_id.clone(),
        video: None,
        session_exposure: context.session_exposure.clone(),
        route: None,
        path: None,
        viewport: None,
    };
    let session_id = first.session_id.clone();
    let timeline = Timeline::new();
    timeline.mark("offer_received");
    keep_answer_timeline(&session_id, &timeline);
    let baseline = std::env::var_os("CMUX_MOBILE_BASELINE").is_some();
    let (ice_servers, origin) =
        if baseline { context.ice.servers_uncached().await } else { context.ice.servers().await };
    timeline.mark(origin.mark());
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
        // The reliable link (per-channel seq/ack/replay; a dropped carrier
        // resumes): off unless CMUX_MOBILE_RELIABLE=1, and on only when the
        // phone offers it too.
        reliable: reliable_link(),
        resume_registry: reliable_link().then(|| resume_registry(&peer.device_id)),
        ..DialOptions::default()
    };
    let answer = dial::answer(&signaling, first, events, &options, LinkConfig::default());
    let Some(answered) = unless_lan_wins(lan_up, answer).await else {
        // The phone raced this relayed dial against its LAN one and kept the
        // LAN link; it drops the relayed dial without a `bye`, so this
        // answer would hold the relay and TURN allocations until its timeout
        // and then log a failure that was a lost race.
        tracing::info!(session_id, ?kind, phone = peer.device_id, timings = %timeline.summary(), "answer dropped: the phone's LAN link came up");
        signaling.unsubscribe(&session_id);
        let _ = signaling.send_signal(
            &peer.device_id,
            &session_id,
            SignalPayload::Bye { reason: "lan_won".into() },
        );
        return;
    };
    let connected = match answered {
        Ok(connected) => connected,
        Err(error) => {
            tracing::warn!(session_id, ?kind, %error, timings = %timeline.summary(), "answer failed");
            return;
        }
    };
    if let Some(mailbox) = context.mailbox.clone().filter(|_| relay_hold()) {
        drain_relay_held(&session_id, mailbox);
    }
    if connected.resumed {
        // A new carrier under a link this phone already has: its channels
        // and services run on, served where it was first answered.
        tracing::info!(session_id, ?kind, phone = peer.device_id, timings = %timeline.summary(), "link resumed");
        return;
    }
    serve_link(connected, kind, peer, timeline, context.services).await;
}

/// Each phone's LAN link coming up (`lan.rs`, lowercased device ids). The
/// phone dials its Mac on the LAN and through signaling at once and keeps
/// the first link up (`cmux-mobile-link-ffi` `lan::race`), dropping the
/// other dial without a word, so an answer to that phone still running
/// ends when its LAN link comes up ([`unless_lan_wins`]).
static LAN_UPS: std::sync::LazyLock<tokio::sync::broadcast::Sender<String>> =
    std::sync::LazyLock::new(|| tokio::sync::broadcast::channel(64).0);

/// `device_id`'s LAN link is up (`lan.rs`).
pub(crate) fn lan_link_up(device_id: &str) {
    let _ = LAN_UPS.send(device_id.to_lowercase());
}

/// Resolves when `device_id`'s LAN link comes up after this call (it
/// subscribes at once, not when first polled); never otherwise.
fn lan_link_up_of(device_id: &str) -> impl std::future::Future<Output = ()> + Send + 'static {
    use tokio::sync::broadcast::error::RecvError;
    let mut ups = LAN_UPS.subscribe();
    let device = device_id.to_lowercase();
    async move {
        loop {
            match ups.recv().await {
                Ok(id) if id == device => return,
                Ok(_) | Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => std::future::pending::<()>().await,
            }
        }
    }
}

/// `answer`'s result, or `None` when `lan_up` resolves first.
async fn unless_lan_wins<T>(
    lan_up: impl std::future::Future<Output = ()>,
    answer: impl std::future::Future<Output = T>,
) -> Option<T> {
    tokio::select! {
        biased;
        answered = answer => Some(answered),
        () = lan_up => None,
    }
}

/// Serve a link that is up (answered through signaling, or accepted on the
/// LAN mesh, `lan.rs`) until it closes.
pub(crate) async fn serve_link(
    connected: dial::Connected,
    kind: TransportKind,
    mut peer: Peer,
    timeline: Timeline,
    service_config: Arc<ServiceConfig>,
) {
    let session_id = peer.session_id.clone();
    let path = *connected.path.borrow();
    peer.route =
        Some(crate::services::LinkRoute { path: connected.path.clone(), peer: connected.peer.clone() });
    peer.path = Some(connected.path.clone());
    if let Some(cmux_mobile_link::media::MediaLane::Out(video)) = connected.link.media() {
        peer.video = Some(video);
    }
    // The overlay's viewport sync port, bound on the first channel that syncs.
    peer.viewport =
        connected.overlay.clone().map(|overlay| Arc::new(crate::viewport_link::LinkHub::new(overlay)));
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
    // Path and srtt on every path change and every 10 s (path_report.rs): a
    // relay link, its resets and its round trip, readable from this log.
    let report_session = session_id.clone();
    let path_report = tokio::spawn(cmux_mobile_link::path_report::run(
        connected.path.clone(),
        connected.link.rtt(),
        move |line| {
            tracing::info!(
                session_id = report_session,
                path = ?line.path,
                srtt_ms = ?line.srtt_ms(),
                rtt_ms = ?line.rtt_ms(),
                changes = line.changes,
                reason = ?line.reason,
                "link path rtt"
            );
        },
    ));
    let auth = Arc::new(crate::pairing::LinkAuth::with_tunnel_keys(connected.tunnel_keys.clone()));
    // The phone may open a WebRTC media session for this link's video.
    let _hybrid = match (&peer.video, connected.webrtc_media) {
        (Some(video), true) => Some(crate::media_session::register(
            &session_id,
            &peer.device_id,
            video.clone(),
            Arc::clone(&auth),
            service_config.pairing.is_some(),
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
        }
        // In open order: a channel opened after `auth` waits for it. One
        // `auth` runs at a time per link.
        if incoming.service == "auth" && service_config.pairing.is_some() && !auth.try_begin() {
            tokio::spawn(services::refuse(incoming, "busy", "this iPhone's pairing is already running"));
            continue;
        }
        if incoming.service == "auth" && service_config.pairing.is_none() {
            auth.begin();
        }
        tokio::spawn(services::serve(Arc::clone(&service_config), peer.clone(), Arc::clone(&auth), incoming));
    }
    let reason = connected.link.closed().await;
    path_watch.abort();
    path_report.abort();
    drop_watch.abort();
    let quiet = connected.link.received_ago();
    let parked = connected.link.is_parked();
    let cause = drop_cause(&reason, quiet, parked);
    let quiet_ms = u64::try_from(quiet.as_millis()).unwrap_or(u64::MAX);
    tracing::info!(session_id, reason, cause, quiet_ms, parked, "link down");
    control::emit(&Event::PhoneDown { session_id, reason });
}

/// How long a phone link may go unheard before its close counts as the phone
/// having gone silent: the phone pings every 15 s and its tunnel keeps alive
/// every 10 s, so two missed pings.
const PHONE_SILENT: Duration = Duration::from_secs(30);

/// Why a phone link dropped, from the Mac's side, for the `link down` line.
/// A close reason alone ("read failed: the tunnel connection was reset,
/// timed out or lost its peer") reads the same for a phone that went quiet a
/// minute ago and one that reset a link it was still talking on.
/// - `parked_phone_silent`: the phone parked the link (it left the
///   foreground) and the hold or the transport ran out.
/// - `phone_silent`: nothing from the phone for [`PHONE_SILENT`] or more on a
///   link it never parked: it was suspended without a park, or lost the path.
/// - `reset_while_heard`: the transport failed while the phone was still
///   heard: a reset, the phone's replacement link taking the tunnel, or the
///   Mac's own side.
/// - `closed`: an orderly close (the phone closed, removed, replaced).
fn drop_cause(reason: &str, quiet: Duration, parked: bool) -> &'static str {
    if parked {
        "parked_phone_silent"
    } else if quiet >= PHONE_SILENT {
        "phone_silent"
    } else if reason.starts_with("read failed") || reason.starts_with("write failed") {
        "reset_while_heard"
    } else {
        "closed"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_link_down_says_whether_the_phone_went_silent_or_was_reset() {
        let lost = "read failed: the tunnel connection was reset, timed out or lost its peer";
        // The office Wi-Fi drops: a minute of nothing from the phone, then the
        // tunnel's timeout. Not a reset, though the reason says one.
        assert_eq!(drop_cause(lost, Duration::from_secs(60), false), "phone_silent");
        assert_eq!(drop_cause("keepalive timed out", Duration::from_secs(60), false), "phone_silent");
        // A new link from the same phone took the tunnel while this one was heard.
        assert_eq!(drop_cause(lost, Duration::from_secs(1), false), "reset_while_heard");
        assert_eq!(drop_cause(lost, PHONE_SILENT - Duration::from_millis(1), false), "reset_while_heard");
        assert_eq!(drop_cause(lost, Duration::from_secs(60), true), "parked_phone_silent");
        assert_eq!(drop_cause("park expired", Duration::from_secs(600), true), "parked_phone_silent");
        assert_eq!(drop_cause("removed", Duration::from_secs(1), false), "closed");
    }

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

    /// A phone that won its LAN race drops the relayed dial without a `bye`;
    /// the Mac's answer to it ended only at its timeout ("answer failed ...
    /// timed out" with TURN allocations held 25 s, 2026-12-01).
    #[tokio::test]
    async fn the_phones_lan_link_ends_its_relayed_answer() {
        let mine = lan_link_up_of("LAN-RACE-PHONE-A");
        let other = lan_link_up_of("lan-race-phone-b");
        let answer = unless_lan_wins(mine, std::future::pending::<()>());
        lan_link_up("lan-race-phone-a");
        let answered = tokio::time::timeout(Duration::from_secs(5), answer).await;
        assert_eq!(answered, Ok(None), "the phone's own LAN link ends the answer");
        let theirs = unless_lan_wins(other, std::future::pending::<()>());
        let still = tokio::time::timeout(Duration::from_millis(50), theirs).await;
        assert!(still.is_err(), "another phone's LAN link does not");
    }

    #[tokio::test]
    async fn an_answer_that_finishes_is_kept_and_a_later_lan_link_is_not_counted() {
        lan_link_up("lan-race-phone-c");
        // Subscribed after that LAN link: only a later one counts.
        let lan_up = lan_link_up_of("lan-race-phone-c");
        assert_eq!(unless_lan_wins(lan_up, async { 7 }).await, Some(7));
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

/// Whether this Mac accepts the reliable link (CMUX_MOBILE_RELIABLE=1).
fn reliable_link() -> bool {
    std::env::var("CMUX_MOBILE_RELIABLE").is_ok_and(|v| v == "1")
}

/// The resume registry of one paired phone: its links wait there for its
/// resume, and no other device's carrier can resume them.
fn resume_registry(device_id: &str) -> Arc<cmux_mobile_link::ResumeRegistry> {
    static REGISTRIES: std::sync::LazyLock<
        std::sync::Mutex<std::collections::HashMap<String, Arc<cmux_mobile_link::ResumeRegistry>>>,
    > = std::sync::LazyLock::new(Default::default);
    let mut registries = REGISTRIES.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    Arc::clone(registries.entry(device_id.to_lowercase()).or_default())
}
