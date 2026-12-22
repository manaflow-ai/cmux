//! Supervised mode (`CMUX_MOBILE_CONTROL=stdio`): an app (cmux-next) runs cmux-mobile-host
//! as its child and owns sign-in and the acpmux endpoint.
//!
//! stdin carries JSON lines from the app:
//! - `{"type":"network_changed"}`: the Mac woke; re-register signaling and refresh live endpoints.
//! - `{"type":"token","token":"<Stack access token>"}`: the access token to use
//!   from now on. The app sends one at start and answers every `need_token`
//!   (hostd asks whenever it needs one and its token is under a minute from
//!   expiry, or was refused).
//! - `{"type":"acpmux","url":"ws://127.0.0.1:<port>/","token":"<bearer>"}`:
//!   the app's acpmux WebSocket, sent at start and on `need_acpmux` (it moves
//!   when acpmux restarts).
//! - `{"type":"devices","devices":[{"id","identity_key","approval_key"}],
//!   "denied":[{"id","identity_key"}]}`: the phones the user approved, and those whose request
//!   the user refused (`pairing.rs`). Sent at start and on every change.
//! - `{"type":"pair_asking","requests":[{"id","identity_key","approval_key","kind"}]}`: the pairing
//!   requests the app is putting before its person now (its prompt, or a row in Settings >
//!   Mobile), the whole set each time it changes. Only those phones hear that they are asked;
//!   every other waiting phone hears that it is held while the app decides (`pairing.rs`).
//!
//! - `{"type":"mac_identity","private_key":"<hex>","public_key":"<hex>"}`: this
//!   Mac's identity key from the app's Keychain, which `auth` proves to phones
//!   that pinned it (`pairing.rs`). Sent at start; never logged.
//! - `{"type":"drop_phone","phone_device_id":"<uuid>"}`: the owner removed this
//!   phone (Settings > Mobile > Remove): hostd closes its live links now.
//! - `{"type":"phone_credentials","credentials":{"<phone device id>":"<token>"}}`: each
//!   paired phone's own acpmux credential (acpmux pairing role `phone`, which the person
//!   issued through the app), the whole set each time. That phone's `acpmux` channel
//!   presents it instead of the dashboard token, so acpmux knows which phone it is and
//!   that phone's Full-access setting can cover it (`services.rs`). Never logged.
//!
//! - `{"type":"needs_you","items":[{"id","title","body","kind","source","url","created_at_ms"}]}`:
//!   the open requests of the app's own Feed (held PRs, sign-ins, consent cards), the whole set
//!   each time it changes. hostd serves them to phones and pushes each once (`needs_you.rs`).
//! - `{"type":"appearance","theme":{"background","foreground","palette",...},
//!   "wallpaper":{"path","tint_opacity"},"terminal":[...],"look":{...}}`: the colors the app's
//!   chrome derives from, the picture its windows show, its terminal theme and the rest of its
//!   look (window style, glass, fonts, chat colors), the whole state each time it changes
//!   (`appearance.rs`).
//! - `{"type":"folder_access","enabled":bool}`: Settings > Mobile > Let iPhones Browse Folders,
//!   sent at start and on every change. Off refuses `folders` and reads beyond the shared folders,
//!   and forgets each phone's folder alert record (`folders.rs`; `drop_phone` forgets one).
//! - `{"type":"passkey_approval","enabled":bool}`: whether an approved iPhone may answer this Mac's
//!   passkey requests, sent at start and on every change; off until this line (`passkey.rs`).
//! - `{"type":"passkey_request","request","kind":"get"|"create","origin","rp_id","cross_origin",
//!   "options":{...},"timeout_ms"}`: one browser tab's request, after the person chose "Use
//!   iPhone"; answered once with `passkey_answer` or `passkey_failed`. `passkey_cancel` ends it.
//!
//! - `{"type":"daemon","state":"starting"|"restoring"|"ready","waited_ms":N}`: the app's own
//!   cmux-tui daemon while the app connects to it (a cold launch starts hostd before the daemon
//!   answers): a phone's `daemon` channel waits for `ready` and hears each step
//!   (`daemon_ready.rs`). An app that never sends it is ready from the start.
//! - `{"type":"chief","socket":"<path>"|null}`: where the app's Chief owner listens, `null` while
//!   the app is not connected to it; at start and on every change (`chief_place.rs`).
//! - `{"type":"going_offline","reason":"quit|sleep|connections_off|signed_out"}`: the app is
//!   about to let hostd go for that reason (cmux quits, the Mac goes to sleep, the person turned
//!   iPhone connections off, or signed out). hostd says so on its signaling socket and answers
//!   `went_offline` once the service kept it (or could not), within [`crate::host::OFFLINE_WAIT`],
//!   so phones say why this Mac is offline (cmux-next-ios/PROTOCOL.md "Why a Mac is offline"). After
//!   `sleep` the socket sends no application ping; a wake (`network_changed`) opens a new one.
//!
//! End of stdin means the app is gone: the process exits.
//!
//! stdout carries one JSON event per line for the app (logs go to stderr);
//! [`Event`] lists them. Tokens never appear in either stream.

use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::{broadcast, oneshot, watch};
use tokio::time::{Duration, timeout};

/// Durable per-chat phone exposure. `configured=false` preserves the legacy
/// Mac-wide master behavior until the person first uses a per-chat switch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionExposure {
    /// Whether the file was successfully read and written. This is deliberately
    /// fail closed: a corrupt or unavailable durable authority must not expose
    /// an existing chat by accident.
    #[serde(default = "default_available")]
    pub available: bool,
    pub configured: bool,
    /// Explicitly enabled sessions (kept for forward/backward compatibility).
    #[serde(default)]
    pub allowed: HashSet<String>,
    /// Explicitly disabled sessions. Missing sessions inherit the Mac-wide
    /// setting, so turning one chat off does not turn every other chat off.
    #[serde(default)]
    pub blocked: HashSet<String>,
}

impl Default for SessionExposure {
    fn default() -> Self {
        Self { available: true, configured: false, allowed: HashSet::new(), blocked: HashSet::new() }
    }
}

fn default_available() -> bool {
    true
}

fn exposure_path() -> PathBuf {
    crate::config::default_state_dir().join("remote-control-sessions.json")
}

fn load_session_exposure() -> SessionExposure {
    load_session_exposure_at(&exposure_path())
}

/// Load the durable policy from an explicit path. Keeping the path-taking
/// helper separate makes restart and fail-closed behavior testable without
/// touching the process state directory.
fn load_session_exposure_at(path: &std::path::Path) -> SessionExposure {
    match std::fs::read(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => SessionExposure::default(),
        Ok(data) => serde_json::from_slice(&data).unwrap_or_else(|_| SessionExposure {
            available: false,
            configured: true,
            ..SessionExposure::default()
        }),
        Err(_) => SessionExposure { available: false, configured: true, ..SessionExposure::default() },
    }
}

fn persist_session_exposure(state: &SessionExposure) -> Result<(), String> {
    persist_session_exposure_at(&exposure_path(), state)
}

fn persist_session_exposure_at(path: &std::path::Path, state: &SessionExposure) -> Result<(), String> {
    let Some(parent) = path.parent() else { return Err("state path has no parent".into()) };
    std::fs::create_dir_all(parent).map_err(|error| format!("creating state directory: {error}"))?;
    let data = serde_json::to_vec(state).map_err(|error| format!("encoding session exposure: {error}"))?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, data).map_err(|error| format!("writing session exposure: {error}"))?;
    std::fs::rename(&tmp, path).map_err(|error| format!("committing session exposure: {error}"))
}

/// The acpmux WebSocket the app reported: URL and bearer token.
pub type AcpmuxEndpoint = Option<(String, Option<String>)>;

static ENABLED: OnceLock<bool> = OnceLock::new();
static DROPS: OnceLock<broadcast::Sender<String>> = OnceLock::new();
/// `going_offline` lines on their way to the host loop (`host::run`).
static OFFLINE: OnceLock<broadcast::Sender<OfflineReason>> = OnceLock::new();

/// Why the app lets hostd go (`going_offline`, cmux-next-ios/PROTOCOL.md "Why a Mac is offline").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OfflineReason {
    /// cmux quits.
    Quit,
    /// The Mac goes to sleep: the signaling socket stays half open while it sleeps.
    Sleep,
    /// The person turned Settings > Mobile > Allow iPhone Connections off.
    ConnectionsOff,
    /// The person signs out of cmux on this Mac.
    SignedOut,
}

impl OfflineReason {
    /// The word on the signaling socket ([`cmux_mobile_link::signaling::OFFLINE_REASONS`]).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Quit => "quit",
            Self::Sleep => "sleep",
            Self::ConnectionsOff => "connections_off",
            Self::SignedOut => "signed_out",
        }
    }
}

/// The host loop's `going_offline` requests (`host::run` subscribes once, at its start).
pub fn going_offline_requests() -> broadcast::Receiver<OfflineReason> {
    OFFLINE.get_or_init(|| broadcast::channel(8).0).subscribe()
}

/// The app's `going_offline`: to the host loop, which says it on the signaling socket and answers
/// `went_offline`; with no host loop running yet (no socket to say it on), `went_offline` at once.
pub fn going_offline(reason: OfflineReason) {
    if OFFLINE.get_or_init(|| broadcast::channel(8).0).send(reason).is_err() {
        emit(&Event::WentOffline { reason, noted: false });
    }
}
static PHONE_CREDENTIALS: std::sync::Mutex<Option<std::collections::HashMap<String, Secret>>> =
    std::sync::Mutex::new(None);
/// Counts each `phone_credentials` line, so a phone's channel that is waiting for its
/// credential (or running without one) hears when the app hands it over.
static PHONE_CREDENTIALS_CHANGED: OnceLock<watch::Sender<u64>> = OnceLock::new();

/// A current authenticated Cloud machine link supplied by the signed-in Mac
/// app. Socket paths are never accepted from the phone.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct CloudLink {
    pub machine_id: String,
    pub team_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub socket: Option<PathBuf>,
    #[serde(default)]
    pub owner: bool,
    /// The machine's state (`CloudMachine.Status` raw value: `running`, `paused`, ...).
    /// An older app sends none: `unknown`.
    #[serde(default = "unknown_status")]
    pub status: String,
    /// Whether the machine has run at least once.
    #[serde(default)]
    pub ran: bool,
}

fn unknown_status() -> String {
    "unknown".to_owned()
}

/// One `cloud_links` snapshot: whether the account pays for cmux Cloud, whether this Mac
/// streams Cloud desktops to phones (`phone.cloudDesktop`), and its links.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CloudLinks {
    pub paid: bool,
    pub desktops: bool,
    pub links: Vec<CloudLink>,
}

#[derive(Default)]
struct CloudLinkBroker {
    next: std::sync::atomic::AtomicU64,
    pending: Mutex<HashMap<u64, oneshot::Sender<CloudLinks>>>,
}
static CLOUD_LINKS: OnceLock<Arc<CloudLinkBroker>> = OnceLock::new();
const MAX_CLOUD_LINK_REQUESTS: usize = 16;

struct PendingCloudLink {
    broker: Arc<CloudLinkBroker>,
    request: u64,
}
impl Drop for PendingCloudLink {
    fn drop(&mut self) {
        self.broker.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.request);
    }
}
fn cloud_link_broker() -> Arc<CloudLinkBroker> {
    CLOUD_LINKS.get_or_init(|| Arc::new(CloudLinkBroker::default())).clone()
}

/// Request a fresh app-owned Cloud link snapshot. A response is single-use and
/// expires quickly so a revoked link cannot be reused after sign-out.
pub async fn request_cloud_links() -> Result<CloudLinks, &'static str> {
    let broker = cloud_link_broker();
    let request = broker.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed).wrapping_add(1);
    let (sender, receiver) = oneshot::channel();
    {
        let mut pending = broker.pending.lock().unwrap_or_else(|e| e.into_inner());
        if pending.len() >= MAX_CLOUD_LINK_REQUESTS {
            return Err("too many Cloud link requests");
        }
        pending.insert(request, sender);
    }
    let _pending = PendingCloudLink { broker: Arc::clone(&broker), request };
    emit(&Event::NeedCloudLinks { request });
    match timeout(Duration::from_secs(5), receiver).await {
        Ok(Ok(links)) => Ok(links),
        Ok(Err(_)) | Err(_) => Err("Cloud link snapshot unavailable"),
    }
}
fn resolve_cloud_links(request: u64, paid: bool, desktops: bool, links: Vec<CloudLink>) {
    let links = links.into_iter().take(128).collect();
    if let Some(sender) =
        cloud_link_broker().pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&request)
    {
        let _ = sender.send(CloudLinks { paid, desktops, links });
    }
}

/// The acpmux credential the app gave phone `phone_device_id` (`phone_credentials`), if any.
pub fn phone_credential(phone_device_id: &str) -> Option<String> {
    let credentials = PHONE_CREDENTIALS.lock().unwrap_or_else(|e| e.into_inner());
    credentials.as_ref()?.get(&phone_device_id.to_lowercase()).map(|s| s.0.clone())
}

/// Replaces every phone's acpmux credential (`phone_credentials`); keys are lowercased.
pub fn set_phone_credentials(credentials: std::collections::HashMap<String, Secret>) {
    let lowered = credentials.into_iter().map(|(id, token)| (id.to_lowercase(), token)).collect();
    *PHONE_CREDENTIALS.lock().unwrap_or_else(|e| e.into_inner()) = Some(lowered);
    phone_credentials_sender().send_modify(|count| *count = count.wrapping_add(1));
}

fn phone_credentials_sender() -> &'static watch::Sender<u64> {
    PHONE_CREDENTIALS_CHANGED.get_or_init(|| watch::channel(0).0)
}

/// Ticks each time the app hands over the phones' credentials (`phone_credentials`).
pub fn phone_credentials_changed() -> watch::Receiver<u64> {
    phone_credentials_sender().subscribe()
}

/// Phone `phone_device_id`'s own acpmux credential, waiting up to `wait` for the app to hand
/// it over. A phone's channel can open before the app has issued its credential (the Mac app
/// just started, acpmux restarted, the phone was just paired): on the shared dashboard token it
/// would be a stranger to acpmux for the channel's whole life (T45, Aziz's bypassPermissions
/// chat refused on his own phone, 2026-12-05). None when none arrives in time.
pub async fn wait_for_phone_credential(phone_device_id: &str, wait: Duration) -> Option<String> {
    // Subscribed before the first read: a hand-over between the two is not missed.
    let mut changed = phone_credentials_changed();
    if let Some(credential) = phone_credential(phone_device_id) {
        return Some(credential);
    }
    let deadline = tokio::time::Instant::now() + wait;
    while let Ok(Ok(())) = tokio::time::timeout_at(deadline, changed.changed()).await {
        if let Some(credential) = phone_credential(phone_device_id) {
            return Some(credential);
        }
    }
    None
}

/// Phone device ids the app removed, as they arrive (lowercased).
pub fn drops() -> broadcast::Receiver<String> {
    DROPS.get_or_init(|| broadcast::channel(16).0).subscribe()
}

/// The app removed `phone_device_id` (Settings > Devices > Remove): its folder grant goes, and
/// every link of it ends ([`drops`], `host.rs` `close_on_removal`).
fn drop_phone(phone_device_id: &str) {
    crate::folders::forget_phone(phone_device_id);
    let _ = DROPS.get_or_init(|| broadcast::channel(16).0).send(phone_device_id.to_lowercase());
}

/// Whether this process runs supervised (`CMUX_MOBILE_CONTROL=stdio`).
pub fn enabled() -> bool {
    *ENABLED.get_or_init(|| std::env::var("CMUX_MOBILE_CONTROL").is_ok_and(|v| v.trim() == "stdio"))
}

/// A value that never prints (the Mac's private key).
#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(transparent)]
pub struct Secret(pub String);

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("<redacted>")
    }
}

/// One line from the app.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Inbound {
    /// The Mac woke: refresh signaling and endpoints without dropping live links.
    NetworkChanged,
    Token {
        token: String,
    },
    /// This Mac's identity key from the app's Keychain (`pairing::MacIdentity`):
    /// the raw private scalar and the X9.63 public point, hex. Never logged.
    MacIdentity {
        private_key: Secret,
        public_key: String,
    },
    Acpmux {
        url: String,
        token: Option<String>,
    },
    /// The browser host the app started for `need_browser` `request`: its
    /// loopback rd stream carrier address and per-launch secret.
    Browser {
        request: u64,
        addr: String,
        secret: String,
    },
    /// The app could not start a browser host for `request`.
    BrowserFailed {
        request: u64,
        reason: String,
    },
    /// The browser host of `tab` exited.
    BrowserGone {
        tab: String,
    },
    /// The simulator surface source the app started for `need_surface`
    /// `request` (`surface.rs`): its loopback address and per-launch secret.
    Surface {
        request: u64,
        addr: String,
        secret: String,
    },
    /// The app could not stream the surface of `request` (no such phone tab,
    /// no booted simulator, no live screen with this Xcode).
    SurfaceFailed {
        request: u64,
        reason: String,
    },
    /// The surface source of `tab` ended (its tab closed, its simulator shut down).
    SurfaceGone {
        tab: String,
    },
    Devices(crate::pairing::DeviceTrust),
    /// The pairing requests the app asks its person about, the whole set.
    PairAsking {
        requests: Vec<crate::pairing::AskingRequest>,
    },
    DropPhone {
        phone_device_id: String,
    },
    /// Each paired phone's own acpmux credential, by phone device id. Never logged.
    PhoneCredentials {
        credentials: std::collections::HashMap<String, Secret>,
    },
    SessionExposure {
        session_id: String,
        allowed: bool,
    },
    /// The open requests of the app's own Feed, the whole set (`needs_you.rs`).
    NeedsYou {
        items: Vec<crate::needs_you::Request>,
    },
    /// The app's theme and wallpaper, the whole state (`appearance.rs`).
    /// Boxed: the theme, wallpaper and look make it several times any other line.
    Appearance(Box<crate::appearance::FromApp>),
    /// The app's Cloud links for `need_cloud_links` `request`. `paid` (absent from an
    /// older app: false) says the account pays for cmux Cloud; `desktops` (absent: false) that
    /// the person lets phones view their Cloud machine's screen (`phone.cloudDesktop`).
    CloudLinks {
        request: u64,
        #[serde(default)]
        paid: bool,
        #[serde(default)]
        desktops: bool,
        links: Vec<CloudLink>,
    },
    /// The app's own cmux-tui daemon: starting, restoring or ready (`daemon_ready.rs`). An app
    /// that never sends it is ready from the start.
    Daemon(crate::daemon_ready::Readiness),
    /// The app is about to let hostd go for `reason` (cmux-next-ios/PROTOCOL.md "Why a Mac is
    /// offline"); answered with `went_offline`.
    GoingOffline {
        reason: OfflineReason,
    },
    /// The person's "hand sign-ins to iPhone" switch (`site_data.rs`); on until this line.
    SiteDataHandoff {
        enabled: bool,
    },
    /// The person's Let iPhones Browse Folders switch (`folders.rs`); on until this line,
    /// and off forgets every phone's record of its folder alert.
    FolderAccess {
        enabled: bool,
    },
    /// The Chief owner's socket once the app is connected to it, `null` before (`chief_place.rs`).
    Chief {
        socket: Option<String>,
    },
    /// What the app read from a tab's store for `need_site_data` `request`. Never logged.
    SiteData {
        request: u64,
        data: Box<crate::site_data::FromApp>,
    },
    /// The app could not read the tab's store for `request`.
    SiteDataFailed {
        request: u64,
        reason: String,
    },
    /// Whether an approved iPhone may answer passkey requests (`passkey.rs`); off until this line.
    PasskeyApproval {
        enabled: bool,
    },
    /// A browser tab's passkey request for the phone. Its options are never logged.
    PasskeyRequest(Box<crate::passkey::FromApp>),
    /// The tab let its passkey `request` go.
    PasskeyCancel {
        request: u64,
    },
    /// The person's "Let Your Phone Start cmux" switch (`mobile.startFromPhone`,
    /// `standby_setup.rs`); off until this line.
    Standby {
        enabled: bool,
    },
}

impl Inbound {
    /// Parses one stdin line; `None` for anything else (ignored, never echoed).
    pub fn parse(line: &str) -> Option<Self> {
        serde_json::from_str(line.trim()).ok()
    }
}

/// One line to the app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Event {
    /// Registering and opening the signaling socket.
    Connecting,
    /// Registered and holding the signaling socket: phones can dial.
    Online {
        device_id: String,
        team_id: String,
    },
    /// The last attempt failed or the socket closed; retrying after the delay.
    Waiting {
        reason: String,
        retry_in_seconds: u64,
    },
    /// The current access token is missing, about to expire, or was refused.
    NeedToken,
    /// The acpmux endpoint is missing or refused a connection (acpmux restarted).
    NeedAcpmux,
    /// The owner removed this Mac from the account's devices (signaling closed with
    /// 4002 `removed`). hostd exits after this line and must not be restarted until
    /// the person allows iPhone connections again (a new device id then).
    Removed,
    /// The service refused this Mac's device id: another account registered it
    /// (`POST /v1/devices` answered `403 not_owner`). hostd exits (status 79); the app
    /// makes a new id for the signed-in account and starts hostd again.
    DeviceNotOwned,
    /// A phone's link is up.
    PhoneUp {
        session_id: String,
        phone_device_id: String,
        transport: String,
        path: String,
    },
    /// A phone's link moved to another path.
    PhonePath {
        session_id: String,
        path: String,
    },
    /// A phone's WebRTC media session beside its WireGuard link `session_id`
    /// came up over `media_path` (`direct`, `turn`), or went away (`none`).
    PhoneMedia {
        session_id: String,
        media_path: String,
    },
    /// A phone's link ended.
    PhoneDown {
        session_id: String,
        reason: String,
    },
    /// A phone proved keys the Mac has not approved: ask the user.
    /// `registered_at_ms` (epoch milliseconds, absent when unknown) is when
    /// that phone device id first registered with the service, for the prompt.
    PairRequest {
        phone_device_id: String,
        name: String,
        identity_key: String,
        approval_key: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        registered_at_ms: Option<i64>,
        /// The phone app's bundle id as the phone states it at `auth` (`bundleId`), e.g.
        /// `dev.cmux.mobile.<tag>` for a tagged dev build; the app's DEBUG-only dev auto-approve
        /// pairs a same-tag phone with it (cmux-next-ios/SECURITY.md "Dev auto-approve"). A claim,
        /// not a proof. Absent from an older phone, a malformed one and every machine.
        #[serde(skip_serializing_if = "Option::is_none")]
        bundle_id: Option<String>,
        /// What asks: `phone` (omitted, as before) or a machine (`mac`, `linux`), which the
        /// app approves with grants (docs/multi-machine-sessions.md).
        #[serde(skip_serializing_if = "is_phone")]
        kind: crate::peer::PeerKind,
    },
    /// A paired phone signed out and asks the Mac to forget it.
    Unpaired {
        phone_device_id: String,
    },
    /// A phone opened browser tab `tab`: start the app's browser host on
    /// `url` and answer with `browser` (or `browser_failed`) for `request`.
    NeedBrowser {
        request: u64,
        tab: String,
        url: String,
    },
    /// hostd no longer needs the browser host of `tab`: stop it.
    BrowserStop {
        tab: String,
    },
    /// A phone opened simulator surface tab `tab` (`s<surface>`, a phone tab
    /// of this Mac): start its frame source and answer with `surface` (or
    /// `surface_failed`) for `request`.
    NeedSurface {
        request: u64,
        tab: String,
    },
    /// hostd no longer needs the surface source of `tab`: stop it.
    SurfaceStop {
        tab: String,
    },
    NeedCloudLinks {
        request: u64,
    },
    /// Read the cookies and local storage of browser tab `surface` for `site` only
    /// (`site_data.rs`); answer `site_data` or `site_data_failed` for `request`.
    NeedSiteData {
        request: u64,
        surface: u64,
        site: String,
        url: String,
    },
    /// The approved phones that would see a passkey request now (`passkey.rs`).
    PasskeyPhones {
        phone_device_ids: Vec<String>,
    },
    /// The phone's checked answer to `passkey_request` `request`.
    PasskeyAnswer {
        request: u64,
        phone_device_id: String,
        response: serde_json::Value,
    },
    /// `passkey_request` `request` ended with no answer.
    PasskeyFailed {
        request: u64,
        reason: crate::passkey::Reason,
    },
    SessionExposureState {
        available: bool,
        configured: bool,
        sessions: Vec<String>,
        blocked_sessions: Vec<String>,
    },
    SessionExposureError {
        session_id: String,
        allowed: bool,
        reason: String,
    },
    /// Where starting cmux from a phone stands (`standby_setup.rs`): `on`, `off` or `failed`
    /// with a short reason, and the last wake the standby helper judged.
    StandbyState {
        state: String,
        reason: Option<String>,
        last_wake: Option<crate::standby::WakeRecord>,
    },
    /// The answer to `going_offline`: `noted` when the service kept the reason (phones see it once
    /// the socket closes, at once for `sleep`); false when hostd had no socket, the service is
    /// older or did not answer within [`crate::host::OFFLINE_WAIT`]. The app may let hostd go now.
    WentOffline {
        reason: OfflineReason,
        noted: bool,
    },
}

/// Writes `event` as one stdout line when supervised; otherwise nothing.
pub fn emit(event: &Event) {
    if !enabled() {
        return;
    }
    let Ok(line) = serde_json::to_string(event) else { return };
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{line}");
    let _ = stdout.flush();
}

fn emit_exposure_state(state: &SessionExposure) {
    let mut sessions = state.allowed.iter().cloned().collect::<Vec<_>>();
    let mut blocked = state.blocked.iter().cloned().collect::<Vec<_>>();
    sessions.sort_unstable();
    blocked.sort_unstable();
    emit(&Event::SessionExposureState {
        available: state.available,
        configured: state.configured,
        sessions,
        blocked_sessions: blocked,
    });
}

/// What the app supplies over stdin, as it changes.
#[derive(Clone)]
pub struct Supplied {
    pub token: watch::Receiver<Option<String>>,
    pub acpmux: watch::Receiver<AcpmuxEndpoint>,
    pub devices: watch::Receiver<Option<crate::pairing::DeviceTrust>>,
    /// The pairing requests the app asks its person about (`pair_asking`).
    pub asking: watch::Receiver<Vec<crate::pairing::AskingRequest>>,
    /// This Mac's identity key (`mac_identity`), once the app sent it.
    pub identity: watch::Receiver<Option<crate::pairing::MacIdentity>>,
    /// Browser hosts the app starts for the `browser` service.
    pub browser: std::sync::Arc<crate::browser::BrowserBroker>,
    /// Simulator surface sources the app starts for the `surface` service.
    pub surface: std::sync::Arc<crate::browser::BrowserBroker>,
    pub session_exposure: watch::Receiver<SessionExposure>,
    /// The person's "Let Your Phone Start cmux" switch, once the app sent it.
    pub standby: watch::Receiver<Option<bool>>,
}

/// Reads stdin until it ends, then exits the process (the app is gone).
pub fn spawn_stdin_reader() -> Supplied {
    let (token_tx, token) = watch::channel(None);
    let (acpmux_tx, acpmux) = watch::channel(None);
    let (devices_tx, devices) = watch::channel(None);
    let (asking_tx, asking) = watch::channel(Vec::new());
    let (identity_tx, identity) = watch::channel(None);
    let (exposure_tx, session_exposure) = watch::channel(load_session_exposure());
    let (standby_tx, standby) = watch::channel(None);
    let initial = exposure_tx.borrow().clone();
    emit_exposure_state(&initial);
    let browser = std::sync::Arc::new(crate::browser::BrowserBroker::new(std::sync::Arc::new(emit)));
    let broker = std::sync::Arc::clone(&browser);
    let surface = std::sync::Arc::new(crate::browser::BrowserBroker::for_surfaces(std::sync::Arc::new(emit)));
    let surfaces = std::sync::Arc::clone(&surface);
    tokio::spawn(report_passkey_phones());
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            match Inbound::parse(&line) {
                Some(Inbound::NetworkChanged) => crate::netwatch::changed(),
                Some(Inbound::Token { token }) => {
                    token_tx.send_replace(Some(token));
                }
                Some(Inbound::Acpmux { url, token }) => {
                    acpmux_tx.send_replace(Some((url, token)));
                }
                Some(Inbound::MacIdentity { private_key, public_key }) => {
                    match crate::pairing::MacIdentity::from_raw(&private_key.0, &public_key) {
                        Some(key) => {
                            identity_tx.send_replace(Some(key));
                        }
                        None => tracing::warn!("ignoring an unusable Mac identity key"),
                    }
                }
                Some(Inbound::Devices(trust)) => {
                    devices_tx.send_replace(Some(trust));
                }
                Some(Inbound::PairAsking { requests }) => {
                    asking_tx.send_replace(requests);
                }
                Some(Inbound::PhoneCredentials { credentials }) => set_phone_credentials(credentials),
                Some(Inbound::SessionExposure { session_id, allowed }) => {
                    let previous = exposure_tx.borrow().clone();
                    let mut candidate = previous.clone();
                    candidate.configured = true;
                    candidate.available = true;
                    if allowed {
                        candidate.blocked.remove(&session_id);
                        candidate.allowed.insert(session_id.clone());
                    } else {
                        candidate.allowed.remove(&session_id);
                        candidate.blocked.insert(session_id.clone());
                    }
                    // Never overwrite an unreadable policy with a partial grant.
                    if !previous.available {
                        let mut effective = previous;
                        effective.configured = true;
                        effective.blocked.insert(session_id.clone());
                        effective.allowed.remove(&session_id);
                        exposure_tx.send_replace(effective);
                        emit(&Event::SessionExposureError {
                            session_id,
                            allowed,
                            reason: "durable policy unavailable".into(),
                        });
                        continue;
                    }
                    if !allowed {
                        // Revocation takes effect immediately, even if persistence fails.
                        let mut effective = candidate.clone();
                        effective.available = previous.available;
                        exposure_tx.send_replace(effective.clone());
                    }
                    match persist_session_exposure(&candidate) {
                        Ok(()) => {
                            exposure_tx.send_replace(candidate.clone());
                            emit_exposure_state(&candidate);
                        }
                        Err(reason) => {
                            let mut effective = candidate;
                            effective.available = false;
                            exposure_tx.send_replace(effective);
                            emit(&Event::SessionExposureError { session_id, allowed, reason });
                        }
                    }
                }
                Some(Inbound::NeedsYou { items }) => crate::needs_you::set(items),
                // Read off this loop: a wallpaper read never holds a token or a device line.
                Some(Inbound::Appearance(appearance)) => {
                    tokio::spawn(crate::appearance::set(*appearance));
                }
                Some(Inbound::CloudLinks { request, paid, desktops, links }) => {
                    resolve_cloud_links(request, paid, desktops, links);
                }
                Some(Inbound::DropPhone { phone_device_id }) => drop_phone(&phone_device_id),
                Some(Inbound::Browser { request, addr, secret }) => {
                    broker.answer(request, Ok((addr, secret)));
                }
                Some(Inbound::BrowserFailed { request, reason }) => broker.answer(request, Err(reason)),
                Some(Inbound::BrowserGone { tab }) => broker.gone(&tab),
                Some(Inbound::Surface { request, addr, secret }) => {
                    surfaces.answer(request, Ok((addr, secret)));
                }
                Some(Inbound::SurfaceFailed { request, reason }) => surfaces.answer(request, Err(reason)),
                Some(Inbound::SurfaceGone { tab }) => surfaces.gone(&tab),
                Some(Inbound::Daemon(readiness)) => crate::daemon_ready::set(readiness),
                Some(Inbound::GoingOffline { reason }) => going_offline(reason),
                Some(Inbound::SiteDataHandoff { enabled }) => crate::site_data::set_enabled(enabled),
                Some(Inbound::FolderAccess { enabled }) => crate::folders::set_enabled(enabled),
                Some(Inbound::Chief { socket }) => {
                    crate::chief_place::set(socket.filter(|s| !s.is_empty()).map(Into::into));
                }
                Some(Inbound::SiteData { request, data }) => crate::site_data::answer(request, Ok(*data)),
                Some(Inbound::SiteDataFailed { request, reason }) => {
                    crate::site_data::answer(request, Err(reason));
                }
                Some(Inbound::PasskeyApproval { enabled }) => crate::passkey::set_enabled(enabled),
                Some(Inbound::PasskeyRequest(request)) => {
                    let id = request.request;
                    tokio::spawn(report_passkey(id, crate::passkey::ask(*request)));
                }
                Some(Inbound::PasskeyCancel { request }) => crate::passkey::cancel(request),
                Some(Inbound::Standby { enabled }) => {
                    standby_tx.send_replace(Some(enabled));
                }
                None => tracing::warn!("ignoring an unknown control line"),
            }
        }
        tracing::info!("control input ended; exiting");
        crate::size_release::stop_and_release(crate::size_release::EXIT_WAIT).await;
        std::process::exit(0);
    });
    Supplied { token, acpmux, devices, asking, identity, browser, surface, session_exposure, standby }
}

/// Tells the app how passkey request `request` ended.
async fn report_passkey(request: u64, ended: impl Future<Output = crate::passkey::Outcome>) {
    emit(&match ended.await {
        crate::passkey::Outcome::Answer { phone_device_id, response } => {
            Event::PasskeyAnswer { request, phone_device_id, response }
        }
        crate::passkey::Outcome::Failed(reason) => Event::PasskeyFailed { request, reason },
    });
}

/// Tells the app which phones listen for passkey requests, at each change.
async fn report_passkey_phones() {
    let mut phones = crate::passkey::phones();
    while phones.changed().await.is_ok() {
        let phone_device_ids = phones.borrow_and_update().clone();
        emit(&Event::PasskeyPhones { phone_device_ids });
    }
}

/// The wire name of a transport.
pub fn transport_name(kind: cmux_mobile_link::TransportKind) -> &'static str {
    match kind {
        cmux_mobile_link::TransportKind::WebRtc => "webrtc",
        cmux_mobile_link::TransportKind::WireGuard => "wireguard",
        cmux_mobile_link::TransportKind::Tailnet => "tailnet",
    }
}

/// The wire name of a path.
pub fn path_name(path: cmux_mobile_link::dial::LinkPath) -> &'static str {
    match path {
        cmux_mobile_link::dial::LinkPath::Direct => "direct",
        cmux_mobile_link::dial::LinkPath::Turn => "turn",
        cmux_mobile_link::dial::LinkPath::TurnTls => "turn-tls",
        cmux_mobile_link::dial::LinkPath::HttpsRelay => "https-relay",
        cmux_mobile_link::dial::LinkPath::NoPath => "none",
    }
}

fn is_phone(kind: &crate::peer::PeerKind) -> bool {
    *kind == crate::peer::PeerKind::Phone
}

/// [`drop_phone`]'s notice to the phone's links, without its folder-grant store (a test's).
#[cfg(test)]
pub(crate) fn drop_phone_for_test(phone_device_id: &str) {
    let _ = DROPS.get_or_init(|| broadcast::channel(16).0).send(phone_device_id.to_lowercase());
}

#[cfg(test)]
mod tests {
    use super::*;

    const CHAT_A: &str = "00000000-0000-7000-8000-000000000001";
    const CHAT_B: &str = "00000000-0000-7000-8000-000000000002";

    fn disabled_chat(id: &str) -> SessionExposure {
        SessionExposure {
            available: true,
            configured: true,
            allowed: HashSet::new(),
            blocked: [id.to_owned()].into_iter().collect(),
        }
    }

    #[test]
    fn missing_policy_defaults_to_available_and_unconfigured() {
        let dir = tempfile::tempdir().unwrap();
        let state = load_session_exposure_at(&dir.path().join("missing.json"));
        assert_eq!(state, SessionExposure::default());
    }

    #[test]
    fn corrupt_or_unreadable_policy_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let corrupt = dir.path().join("corrupt.json");
        std::fs::write(&corrupt, b"not-json").unwrap();
        assert_eq!(
            load_session_exposure_at(&corrupt),
            SessionExposure { available: false, configured: true, ..SessionExposure::default() }
        );

        // A regular file in the parent position makes the policy unreadable,
        // exercising the same fail-closed branch as a permissions/IO error.
        let parent_file = dir.path().join("not-a-directory");
        std::fs::write(&parent_file, b"occupied").unwrap();
        let unreadable = load_session_exposure_at(&parent_file.join("policy.json"));
        assert!(!unreadable.available);
        assert!(unreadable.configured);
    }

    #[test]
    fn persisted_chat_off_survives_restart_while_other_chats_inherit() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("remote-control-sessions.json");
        persist_session_exposure_at(&path, &disabled_chat(CHAT_A)).unwrap();

        // A fresh load is the restart boundary. The explicit block remains,
        // while an unmentioned chat has no block and inherits the Mac policy.
        let restarted = load_session_exposure_at(&path);
        assert!(restarted.available && restarted.configured);
        assert!(restarted.blocked.contains(CHAT_A));
        assert!(!restarted.blocked.contains(CHAT_B));
        assert!(!restarted.allowed.contains(CHAT_B));
    }

    #[test]
    fn failed_grant_persistence_does_not_replace_existing_chat_off_policy() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("remote-control-sessions.json");
        let existing = disabled_chat(CHAT_A);
        persist_session_exposure_at(&path, &existing).unwrap();

        // Simulate a failed grant at the real policy path: the atomic
        // replacement temp path is already a directory, so the write fails
        // before rename. The durable A-off policy must remain intact.
        std::fs::create_dir(path.with_extension("json.tmp")).unwrap();
        let grant = SessionExposure {
            available: true,
            configured: true,
            allowed: [CHAT_A.to_owned()].into_iter().collect(),
            blocked: HashSet::new(),
        };
        assert!(persist_session_exposure_at(&path, &grant).is_err());
        let after_failure = load_session_exposure_at(&path);
        assert_eq!(after_failure, existing);
    }

    #[test]
    fn parses_control_lines() {
        assert_eq!(
            Inbound::parse(r#"{"type":"token","token":"a.b.c"}"#),
            Some(Inbound::Token { token: "a.b.c".into() })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"acpmux","url":"ws://127.0.0.1:1/","token":"t"}"#),
            Some(Inbound::Acpmux { url: "ws://127.0.0.1:1/".into(), token: Some("t".into()) })
        );
        assert_eq!(
            Inbound::parse(
                r#"{"type":"devices","devices":[{"id":"p","identity_key":"04","approval_key":"04"}],"denied":[{"id":"q","identity_key":"04"}]}"#
            ),
            Some(Inbound::Devices(crate::pairing::DeviceTrust {
                devices: vec![crate::pairing::TrustedDevice {
                    id: "p".into(),
                    identity_key: "04".into(),
                    approval_key: "04".into(),
                    ..Default::default()
                }],
                denied: vec![crate::pairing::DeniedDevice { id: "q".into(), identity_key: "04".into() }],
            }))
        );
        assert_eq!(
            Inbound::parse(
                r#"{"type":"pair_asking","requests":[{"id":"p","identity_key":"04a","approval_key":"04b"},{"id":"m","identity_key":"04c","kind":"mac"}]}"#
            ),
            Some(Inbound::PairAsking {
                requests: vec![
                    crate::pairing::AskingRequest {
                        id: "p".into(),
                        identity_key: "04a".into(),
                        approval_key: "04b".into(),
                        kind: crate::peer::PeerKind::Phone,
                    },
                    crate::pairing::AskingRequest {
                        id: "m".into(),
                        identity_key: "04c".into(),
                        approval_key: String::new(),
                        kind: crate::peer::PeerKind::Mac,
                    },
                ]
            })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"drop_phone","phone_device_id":"P"}"#),
            Some(Inbound::DropPhone { phone_device_id: "P".into() })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"browser","request":3,"addr":"127.0.0.1:5","secret":"s"}"#),
            Some(Inbound::Browser { request: 3, addr: "127.0.0.1:5".into(), secret: "s".into() })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"browser_gone","tab":"s4"}"#),
            Some(Inbound::BrowserGone { tab: "s4".into() })
        );
        assert_eq!(Inbound::parse(r#"{"type":"network_changed"}"#), Some(Inbound::NetworkChanged));
        for (word, reason) in [
            ("quit", OfflineReason::Quit),
            ("sleep", OfflineReason::Sleep),
            ("connections_off", OfflineReason::ConnectionsOff),
            ("signed_out", OfflineReason::SignedOut),
        ] {
            assert_eq!(
                Inbound::parse(&format!(r#"{{"type":"going_offline","reason":"{word}"}}"#)),
                Some(Inbound::GoingOffline { reason })
            );
            // The word hostd says on the socket is the word the service keeps.
            assert_eq!(reason.as_str(), word);
            assert!(cmux_mobile_link::signaling::OFFLINE_REASONS.contains(&word));
        }
        assert_eq!(Inbound::parse(r#"{"type":"going_offline","reason":"lunch"}"#), None);
        assert_eq!(Inbound::parse(r#"{"type":"going_offline"}"#), None);
        assert_eq!(
            Inbound::parse(r#"{"type":"folder_access","enabled":true}"#),
            Some(Inbound::FolderAccess { enabled: true })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"chief","socket":"/t/cmux-chief-1.sock"}"#),
            Some(Inbound::Chief { socket: Some("/t/cmux-chief-1.sock".into()) })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"chief","socket":null}"#),
            Some(Inbound::Chief { socket: None })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"daemon","state":"restoring","waited_ms":5000}"#),
            Some(Inbound::Daemon(crate::daemon_ready::Readiness {
                state: crate::daemon_ready::State::Restoring,
                waited_ms: Some(5000),
            }))
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"daemon","state":"ready"}"#),
            Some(Inbound::Daemon(crate::daemon_ready::Readiness::default()))
        );
        assert_eq!(
            Inbound::parse(
                r#"{"type":"cloud_links","request":7,"links":[{"machine_id":"m","team_id":"t","name":"Cloud","socket":"/tmp/s","owner":true}]}"#
            ),
            Some(Inbound::CloudLinks {
                request: 7,
                paid: false,
                desktops: false,
                links: vec![CloudLink {
                    machine_id: "m".into(),
                    team_id: "t".into(),
                    name: "Cloud".into(),
                    socket: Some("/tmp/s".into()),
                    owner: true,
                    status: "unknown".into(),
                    ran: false,
                }]
            })
        );
        assert_eq!(
            Inbound::parse(
                r#"{"type":"needs_you","items":[{"id":"fi_a","title":"Held","url":"https://x"}]}"#
            ),
            Some(Inbound::NeedsYou {
                items: vec![crate::needs_you::Request {
                    id: "fi_a".into(),
                    title: "Held".into(),
                    body: String::new(),
                    kind: String::new(),
                    source: String::new(),
                    url: Some("https://x".into()),
                    created_at_ms: 0,
                }]
            })
        );
        let appearance = Inbound::parse(
            r##"{"type":"appearance","theme":{"background":"#000000","foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"],"accent":"blue"},"wallpaper":{"path":"/tmp/w.jpg","tint_opacity":0.6}}"##,
        );
        let Some(Inbound::Appearance(appearance)) = appearance else { panic!("appearance did not parse") };
        assert_eq!(appearance.theme.accent, "blue");
        assert_eq!(appearance.wallpaper.map(|w| w.path), Some("/tmp/w.jpg".to_owned()));
        assert_eq!(Inbound::parse(r#"{"type":"nope"}"#), None);
        assert_eq!(Inbound::parse("not json"), None);
    }

    #[test]
    fn cloud_links_carry_paid_status_and_ran_and_asleep_machines_have_no_socket() {
        assert_eq!(
            Inbound::parse(
                r#"{"type":"cloud_links","request":8,"paid":true,"desktops":true,"links":[{"machine_id":"m","team_id":"t","name":"Dev box","socket":null,"owner":true,"status":"paused","ran":true}]}"#
            ),
            Some(Inbound::CloudLinks {
                request: 8,
                paid: true,
                desktops: true,
                links: vec![CloudLink {
                    machine_id: "m".into(),
                    team_id: "t".into(),
                    name: "Dev box".into(),
                    socket: None,
                    owner: true,
                    status: "paused".into(),
                    ran: true,
                }]
            })
        );
        // An older app's line: no paid, status, ran, name, socket or owner.
        let Some(Inbound::CloudLinks { paid, desktops, links, .. }) = Inbound::parse(
            r#"{"type":"cloud_links","request":9,"links":[{"machine_id":"m","team_id":"t"}]}"#,
        ) else {
            panic!("a cloud_links line")
        };
        assert!(!paid);
        // An older app never turned Cloud desktops on.
        assert!(!desktops);
        assert_eq!((links[0].status.as_str(), links[0].ran, links[0].owner), ("unknown", false, false));
        assert_eq!(links[0].socket, None);
    }

    /// The credentials are one process-wide set: the tests that set it take turns.
    static CREDENTIALS: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn phone_credentials_replace_the_set_and_never_print() {
        let _turn = CREDENTIALS.lock().unwrap_or_else(|e| e.into_inner());
        let Some(Inbound::PhoneCredentials { credentials }) =
            Inbound::parse(r#"{"type":"phone_credentials","credentials":{"AB-1":"tok"}}"#)
        else {
            panic!("a phone_credentials line")
        };
        assert!(!format!("{credentials:?}").contains("tok"));
        set_phone_credentials(credentials);
        assert_eq!(phone_credential("ab-1").as_deref(), Some("tok"));
        assert_eq!(phone_credential("AB-1").as_deref(), Some("tok"));
        set_phone_credentials(Default::default());
        assert_eq!(phone_credential("ab-1"), None, "a phone the app no longer lists has none");
    }

    /// T45: a phone's channel that opens before the app hands over the phone's credential
    /// waits for it (bounded), so the phone is itself to acpmux from its first request.
    #[test]
    fn a_channel_waits_for_a_credential_handed_over_late_and_gives_up_in_time() {
        let _turn = CREDENTIALS.lock().unwrap_or_else(|e| e.into_inner());
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        runtime.block_on(async {
            set_phone_credentials(Default::default());
            let late = tokio::spawn(async {
                tokio::time::sleep(Duration::from_millis(50)).await;
                set_phone_credentials([("other".to_owned(), Secret("x".into()))].into_iter().collect());
                tokio::time::sleep(Duration::from_millis(50)).await;
                set_phone_credentials(
                    [("Late-Phone".to_owned(), Secret("tok".into()))].into_iter().collect(),
                );
            });
            let got = wait_for_phone_credential("late-phone", Duration::from_secs(10)).await;
            assert_eq!(got.as_deref(), Some("tok"), "another phone's hand-over does not end the wait");
            late.await.unwrap();
            // Already here: no wait at all.
            let started = tokio::time::Instant::now();
            assert_eq!(
                wait_for_phone_credential("late-phone", Duration::from_secs(10)).await.as_deref(),
                Some("tok")
            );
            assert!(started.elapsed() < Duration::from_secs(1));
            // None comes: the wait ends at its bound.
            set_phone_credentials(Default::default());
            let started = tokio::time::Instant::now();
            assert_eq!(wait_for_phone_credential("late-phone", Duration::from_millis(100)).await, None);
            assert!(started.elapsed() >= Duration::from_millis(100));
        });
    }

    #[test]
    fn events_are_tagged_json() {
        let line = serde_json::to_string(&Event::PhoneUp {
            session_id: "s".into(),
            phone_device_id: "p".into(),
            transport: "wireguard".into(),
            path: "turn-tls".into(),
        })
        .unwrap();
        assert_eq!(
            line,
            r#"{"type":"phone_up","session_id":"s","phone_device_id":"p","transport":"wireguard","path":"turn-tls"}"#
        );
        assert_eq!(serde_json::to_string(&Event::NeedToken).unwrap(), r#"{"type":"need_token"}"#);
        assert_eq!(
            serde_json::to_string(&Event::WentOffline { reason: OfflineReason::ConnectionsOff, noted: true })
                .unwrap(),
            r#"{"type":"went_offline","reason":"connections_off","noted":true}"#
        );
        let request = |registered_at_ms| Event::PairRequest {
            phone_device_id: "p".into(),
            name: "n".into(),
            identity_key: "04".into(),
            approval_key: "04".into(),
            registered_at_ms,
            bundle_id: None,
            kind: crate::peer::PeerKind::Phone,
        };
        assert_eq!(
            serde_json::to_string(&request(Some(1_791_961_929_681))).unwrap(),
            r#"{"type":"pair_request","phone_device_id":"p","name":"n","identity_key":"04","approval_key":"04","registered_at_ms":1791961929681}"#
        );
        assert!(!serde_json::to_string(&request(None)).unwrap().contains("registered_at_ms"));
        assert!(!serde_json::to_string(&request(None)).unwrap().contains("pair_token"));
        let tagged = Event::PairRequest {
            phone_device_id: "p".into(),
            name: "n".into(),
            identity_key: "04".into(),
            approval_key: "04".into(),
            registered_at_ms: None,
            bundle_id: Some("dev.cmux.mobile.my-tag".into()),
            kind: crate::peer::PeerKind::Phone,
        };
        assert_eq!(
            serde_json::to_string(&tagged).unwrap(),
            r#"{"type":"pair_request","phone_device_id":"p","name":"n","identity_key":"04","approval_key":"04","bundle_id":"dev.cmux.mobile.my-tag"}"#
        );
        assert!(!serde_json::to_string(&request(None)).unwrap().contains("bundle_id"));
        assert_eq!(serde_json::to_string(&Event::Removed).unwrap(), r#"{"type":"removed"}"#);
        assert_eq!(serde_json::to_string(&Event::DeviceNotOwned).unwrap(), r#"{"type":"device_not_owned"}"#);
        assert_eq!(
            serde_json::to_string(&Event::NeedBrowser {
                request: 1,
                tab: "s4".into(),
                url: "about:blank".into()
            })
            .unwrap(),
            r#"{"type":"need_browser","request":1,"tab":"s4","url":"about:blank"}"#
        );
        assert_eq!(
            serde_json::to_string(&Event::Waiting { reason: "x".into(), retry_in_seconds: 2 }).unwrap(),
            r#"{"type":"waiting","reason":"x","retry_in_seconds":2}"#
        );
    }

    /// The standby switch and its state line (PROTOCOL.md "Starting cmux from a phone").
    #[test]
    fn standby_lines() {
        assert_eq!(
            Inbound::parse(r#"{"type":"standby","enabled":true}"#),
            Some(Inbound::Standby { enabled: true })
        );
        assert_eq!(
            Inbound::parse(r#"{"type":"standby","enabled":false}"#),
            Some(Inbound::Standby { enabled: false })
        );
        assert_eq!(Inbound::parse(r#"{"type":"standby"}"#), None);
        // A devices line from an app that names its phones, and one from an older app that does not.
        let named = Inbound::parse(
            r#"{"type":"devices","devices":[{"id":"p","identity_key":"04","approval_key":"04","name":"Aziz's iPhone"}],"denied":[]}"#,
        );
        let Some(Inbound::Devices(trust)) = named else { panic!("devices line did not parse") };
        assert_eq!(trust.devices[0].name, "Aziz's iPhone");
        let unnamed = Inbound::parse(
            r#"{"type":"devices","devices":[{"id":"p","identity_key":"04","approval_key":"04"}],"denied":[]}"#,
        );
        let Some(Inbound::Devices(trust)) = unnamed else { panic!("devices line did not parse") };
        assert_eq!(trust.devices[0].name, "");
        assert_eq!(
            serde_json::to_string(&Event::StandbyState { state: "on".into(), reason: None, last_wake: None })
                .unwrap(),
            r#"{"type":"standby_state","state":"on","reason":null,"last_wake":null}"#
        );
        let wake = crate::standby::WakeRecord {
            at_ms: 5,
            phone_device_id: "p".into(),
            name: "Phone".into(),
            result: crate::standby::WakeResult::Refused,
            reason: Some(crate::standby::Refusal::Stale),
        };
        assert_eq!(
            serde_json::to_string(&Event::StandbyState {
                state: "on".into(),
                reason: None,
                last_wake: Some(wake)
            })
            .unwrap(),
            r#"{"type":"standby_state","state":"on","reason":null,"last_wake":{"atMs":5,"phoneDeviceId":"p","name":"Phone","result":"refused","reason":"stale"}}"#
        );
    }
}
