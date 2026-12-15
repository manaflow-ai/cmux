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
    /// answer never waits on an HTTP round trip.
    Api {
        base_url: String,
        build_space: Option<BuildSpace>,
        tokens: Arc<Tokens>,
        cache: Arc<IceCache>,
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
        Self::Api { base_url, build_space, tokens, cache: Arc::new(IceCache::new()) }
    }

    /// The servers and whether they came from the cache.
    pub(crate) async fn servers(&self) -> (Vec<IceServer>, bool) {
        match self {
            Self::Fixed(servers) => (servers.clone(), true),
            Self::Api { base_url, build_space, tokens, cache } => {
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
                cache.get(&api, ICE_BUDGET).await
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
    run_with_changes(config, crate::netwatch::changes(), control::going_offline_requests()).await
}

/// How long hostd waits for the service to keep a `going_offline` before it answers the app
/// anyway: under the app's own wait (a quit has a deadline), and far over a healthy round trip.
pub const OFFLINE_WAIT: Duration = Duration::from_millis(250);

/// Says each `going_offline` the app sends on the signaling socket that is open then, and answers
/// the app `went_offline` (PROTOCOL.md "Why a Mac is offline"). With no socket open there is
/// nothing to say it on: answered at once, not kept.
async fn say_offline(
    signaling: tokio::sync::watch::Receiver<Option<SignalingClient>>,
    mut requests: tokio::sync::broadcast::Receiver<control::OfflineReason>,
) {
    loop {
        let reason = match requests.recv().await {
            Ok(reason) => reason,
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
            Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
        };
        let current = signaling.borrow().clone();
        let noted = said_offline(current, reason).await;
        control::emit(&Event::WentOffline { reason, noted });
    }
}

/// Says `reason` on `signaling` and waits up to [`OFFLINE_WAIT`] for the service to keep it.
async fn said_offline(signaling: Option<SignalingClient>, reason: control::OfflineReason) -> bool {
    let Some(signaling) = signaling else {
        tracing::info!(reason = reason.as_str(), "going offline with no signaling socket; nothing to tell");
        return false;
    };
    let started = std::time::Instant::now();
    let note = signaling.going_offline(reason.as_str(), OFFLINE_WAIT).await;
    tracing::info!(
        reason = reason.as_str(),
        ?note,
        waited_ms = started.elapsed().as_millis() as u64,
        "said going offline"
    );
    matches!(note, cmux_mobile_link::signaling::OfflineNote::Noted(_))
}

async fn run_with_changes(
    config: HostConfig,
    mut changes: tokio::sync::watch::Receiver<u64>,
    offline: tokio::sync::broadcast::Receiver<control::OfflineReason>,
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
    // Home Screen widgets follow this Mac (widget_push.rs): fed by the notifier's watchers, so
    // only with them, and only with the app (the identity key, the paired phones).
    let widgets =
        services.pairing.as_ref().filter(|_| crate::notify::enabled() && crate::widget_push::enabled()).map(
            |pairing| {
                let feed = Arc::new(crate::widget_push::Feed::default());
                let task = AbortTask(tokio::spawn(crate::widget_push::run(crate::widget_push::Sender {
                    feed: Arc::clone(&feed),
                    base_url: config.base_url.clone(),
                    build_space: config.build_space.clone(),
                    mac: pairing.mac_device_id.clone(),
                    mac_name: config.device_name.clone(),
                    tokens: Arc::clone(&tokens),
                    identity: pairing.identity.clone(),
                    trust: pairing.trust.clone(),
                    push_keys: Arc::clone(&pairing.push_keys),
                    session_exposure: config.session_exposure.clone(),
                })));
                (feed, task)
            },
        );
    let (widget_feed, _widget_push) = widgets.map_or((None, None), |(feed, task)| (Some(feed), Some(task)));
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
            widget_feed,
        ))))
    } else {
        None
    };
    let mailbox = mailbox_for(&services, config.session_exposure.clone());
    // This Mac reaching the person's other machines through the same warm
    // socket (`link_socket.rs`); only with the app, which holds the identity key.
    let (signaling_now, signaling_watch) = tokio::sync::watch::channel(None::<SignalingClient>);
    // The app's word before it lets hostd go, said on the socket open then.
    let _offline = AbortTask(tokio::spawn(say_offline(signaling_watch.clone(), offline)));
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
            // A cold Mac: its folder is the daemon's, which a daemon still starting may not have made.
            crate::daemon_ready::ready().await;
            if let Err(error) = crate::link_socket::serve(path, dialer).await {
                tracing::warn!("machine link socket stopped: {error:#}");
            }
        }))
    });
    // Per-service byte rates for `cmux device traffic` (traffic.rs).
    let _traffic = AbortTask(tokio::spawn(crate::traffic::run_sampler()));
    // The Mac's half of the verbose session timeline: on only when the service grants it to this account.
    let _timeline = AbortTask(tokio::spawn(crate::timeline::run(config.clone(), Arc::clone(&tokens))));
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
                crate::timeline::Event::new("signal", "down")
                    .reason(&reason)
                    .num("ms", u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX))
                    .emit();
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
            name: config.device_name.clone(),
            team_id: config.team_id.clone(),
            wg_public_key: None,
            machine_id,
            sibling_device_ids,
        })
        .await
        .context("POST /v1/devices")?;
    tracing::info!(device = %device, "registered");
    crate::standby_setup::mark_registered();
    let signaling = SignalingClient::connect_in(
        &config.base_url,
        &token,
        &config.team_id,
        &config.device_id,
        config.build_space.as_ref(),
    )
    .await
    .context("signaling connect")?;
    // Cancellation on wake/network change must close the old socket and stop
    // its auxiliary tasks; dropping a SignalingClient alone does neither.
    signaling_now.send_replace(Some(signaling.clone()));
    let mut lifetime = ConnectionLifetime {
        signaling: signaling.clone(),
        tasks: Vec::new(),
        published: signaling_now.clone(),
    };
    tracing::info!(device_id = config.device_id, "signaling connected");
    crate::timeline::Event::new("signal", "up").emit();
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
        key_wait: crate::pairing::TRUST_WAIT,
        applier: Arc::new(crate::mailbox_apply::LiveApplier {
            acpmux: services.acpmux.clone(),
            daemon_socket,
            chief_socket: services.chief_socket.as_ref().map(|chief| chief.path.clone()),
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
        Ok(connected) => connected,
        Err(error) => {
            tracing::warn!(session_id, ?kind, %error, timings = %timeline.summary(), "answer failed");
            crate::timeline::Event::new("dial", "answer_failed")
                .code("outcome", "failure")
                .hashed("link_id", &session_id)
                .reason(&error.to_string())
                .emit();
            return;
        }
    };
    let path = *connected.path.borrow();
    if let Some(cmux_mobile_link::media::MediaLane::Out(video)) = connected.link.media() {
        peer.video = Some(video);
    }
    let report =
        connected.link.report(connected.transport, path, *connected.peer.borrow(), *connected.route.borrow());
    tracing::info!(
        session_id,
        ?kind,
        ?path,
        label = report.path.as_str(),
        local = report.candidates.local.map(|kind| kind.as_str()),
        remote = report.candidates.remote.map(|kind| kind.as_str()),
        phone = peer.device_id,
        video = peer.video.is_some(),
        timings = %timeline.summary(),
        "link up"
    );
    let link_started = std::time::Instant::now();
    crate::timeline::Event::new("link", "up")
        .phone(&peer.device_id)
        .hashed("link_id", &session_id)
        .code("path", crate::timeline::path_word(report.path.as_str()))
        .code("transport", crate::bandwidth::transport_word(kind))
        .id("route", report.path.as_str())
        .emit();
    // `cmux-mobile-host links` reads this phone's line until the link ends.
    let _board = crate::link_board::register(
        &crate::config::default_state_dir(),
        &session_id,
        &peer.device_id,
        &connected,
    );
    control::emit(&Event::PhoneUp {
        session_id: session_id.clone(),
        phone_device_id: peer.device_id.clone(),
        transport: control::transport_name(kind).into(),
        path: control::path_name(path).into(),
    });
    let mut paths = connected.path.clone();
    let path_peer = connected.peer.clone();
    let path_session = session_id.clone();
    let path_phone = peer.device_id.clone();
    let path_watch = tokio::spawn(async move {
        while paths.changed().await.is_ok() {
            let path = *paths.borrow_and_update();
            // A WireGuard link can move between direct, TURN and TURN over
            // TLS after link up (roams, a direct path found again); this says when.
            let label = cmux_mobile_link::link_report::path_label(path, *path_peer.borrow());
            tracing::info!(session_id = path_session, ?path, label = label.as_str(), "link path changed");
            crate::timeline::Event::new("link", "path")
                .phone(&path_phone)
                .hashed("link_id", &path_session)
                .code("path", crate::timeline::path_word(label.as_str()))
                .code("to", crate::timeline::path_word(label.as_str()))
                .id("route", label.as_str())
                .emit();
            control::emit(&Event::PhonePath {
                session_id: path_session.clone(),
                path: control::path_name(path).into(),
            });
        }
    });
    // What this Mac could send the phone and what waited behind what, in windows (the session timeline).
    let bandwidth_watch = crate::bandwidth::watch(
        connected.link.clone(),
        crate::bandwidth::Tags {
            phone: peer.device_id.clone(),
            session: session_id.clone(),
            transport: crate::bandwidth::transport_word(kind),
        },
        connected.path.clone(),
        connected.peer.clone(),
    );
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
    let removable = connected.link.clone();
    let drop_watch = close_on_removal(&peer.device_id, move || removable.close("removed"));
    // A replacement approved-device list can revoke or re-key this phone
    // without a separate `drop_phone` message (for example, a new pairing).
    // Check the newest list after auth too, so an update during pairing is not missed.
    let trust_watch = context.services.pairing.as_ref().map(|pairing| {
        let trust = pairing.trust.clone();
        let auth = Arc::clone(&auth);
        let removable = connected.link.clone();
        let phone = peer.device_id.clone();
        let activity = Arc::clone(&pairing.activity);
        tokio::spawn(async move {
            if crate::pairing::trust_watch_requires_reauthentication(&auth, &phone, trust).await {
                // A machine's activity records the revocation that ends its link, before the
                // link closes: no later open reaches the per-open `revoked` refusal.
                if let Some((kind, _)) = auth.peer().filter(|(kind, _)| kind.is_machine()) {
                    activity.record(crate::activity::Entry {
                        at_ms: crate::activity::now_ms(),
                        peer: phone.clone(),
                        kind: kind.as_str(),
                        direction: "in",
                        service: "link".to_owned(),
                        decision: "revoked".to_owned(),
                        target: None,
                    });
                }
                removable.close("removed");
            }
        })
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
    // The watcher records the window in progress on the link's close, then ends itself.
    let _ = tokio::time::timeout(Duration::from_secs(1), bandwidth_watch).await;
    path_watch.abort();
    drop_watch.abort();
    if let Some(trust_watch) = trust_watch {
        trust_watch.abort();
    }
    tracing::info!(session_id, reason, "link down");
    crate::timeline::Event::new("link", "down")
        .phone(&peer.device_id)
        .hashed("link_id", &session_id)
        .reason(&reason)
        .num("ms", u64::try_from(link_started.elapsed().as_millis()).unwrap_or(u64::MAX))
        .emit();
    control::emit(&Event::PhoneDown { session_id, reason });
}

/// Runs `close` once the app removes `phone` ([`control::drops`]): the phone's link ends, and with
/// it every channel spliced over it, its daemon lane included (T45: a removed phone keeps no lane
/// into the Mac's agents). A missed removal may have been for this phone, so a lagged watch
/// closes too: a new auth checks the current approved-device list before any more channels open.
fn close_on_removal(phone: &str, close: impl FnOnce() + Send + 'static) -> tokio::task::JoinHandle<()> {
    let mut drops = control::drops();
    let phone = phone.to_lowercase();
    tokio::spawn(async move {
        if drop_watch_requires_reauthentication(&mut drops, &phone).await {
            close();
        }
    })
}

async fn drop_watch_requires_reauthentication(
    drops: &mut tokio::sync::broadcast::Receiver<String>,
    phone: &str,
) -> bool {
    loop {
        match drops.recv().await {
            Ok(id) if id == phone => return true,
            Ok(_) => {}
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => return true,
            Err(tokio::sync::broadcast::error::RecvError::Closed) => return false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// T45: removing a phone ends its link (and so its daemon lane); another phone's removal
    /// leaves it, and the id matches whatever its case.
    #[tokio::test]
    async fn removing_a_phone_closes_its_link_and_no_other() {
        let (closed_tx, mut closed) = tokio::sync::oneshot::channel();
        let watch = close_on_removal("4F1C2B7A-T45-REMOVAL", move || {
            let _ = closed_tx.send(());
        });
        tokio::task::yield_now().await;
        control::drop_phone_for_test("another-t45-phone");
        let other = tokio::time::timeout(std::time::Duration::from_millis(100), &mut closed).await;
        assert!(other.is_err(), "another phone's removal closed this link");
        control::drop_phone_for_test("4f1c2b7a-t45-removal");
        tokio::time::timeout(std::time::Duration::from_secs(5), closed)
            .await
            .expect("the removal closed the link")
            .unwrap();
        watch.await.unwrap();
    }

    #[tokio::test]
    async fn a_lagged_drop_watch_requires_reauthentication() {
        let (sender, mut drops) = tokio::sync::broadcast::channel(2);
        sender.send("removed-phone".to_owned()).unwrap();
        sender.send("other-phone-1".to_owned()).unwrap();
        sender.send("other-phone-2".to_owned()).unwrap();

        assert!(drop_watch_requires_reauthentication(&mut drops, "removed-phone").await);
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
