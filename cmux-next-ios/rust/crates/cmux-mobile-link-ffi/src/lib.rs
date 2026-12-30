//! UniFFI bindings of cmux-mobile-link for iOS (Swift) and Android (Kotlin).
//!
//! Every async function runs on one shared Tokio runtime owned by this
//! library, so callers may await them from any executor.

use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use cmux_mobile_link::api::ApiClient;
use cmux_mobile_link::api::{HttpClient, IceCache, IceServer};
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use cmux_mobile_link::{
    BuildSpace, ChannelEvent, DialError, DialOptions, LinkConfig, SignalingClient, Timeline,
};
use tokio::runtime::Runtime;

mod acpmux_stream;
#[cfg(target_os = "android")]
mod android;
mod approval;
mod browser;
mod chat_split;
mod chief_order;
mod classic_leftovers;
mod close_landing;
mod link_side;
mod peer_window;
mod personal_rows;
mod repair_notes;
mod send_outbox;
mod sidebar_doc;
mod terminal_chat;
mod terminal_prediction;
mod terminal_size_claim;
mod vnc;
mod workspaces_list;

pub use acpmux_stream::{ZstdStreamEncoder, ZstdStreamReader};
pub use approval::{approval_bytes, approval_digest};
pub use browser::{BrowserFrame, BrowserObserver, BrowserStats, BrowserStream};
pub use classic_leftovers::{ClassicCleanupPlan, KeychainDelete, KeychainLeftover};
pub use close_landing::{ClosedTabPlace, close_landing_tab};
pub use link_side::{LinkOpenSide, link_open_side};
pub use peer_window::{
    PHONE_LINK_MAX, PHONE_LINK_MIN, PeerUpdateSide, PeerWindowInput, PeerWindowState, peer_window_line,
    peer_window_resolve,
};
pub use personal_rows::{PersonalRowsFollower, PersonalRowsStep, personal_rows_follower};
pub use send_outbox::{
    OutboxChange, OutboxPlan, OutboxRow, SendFailure, SendFailureKind, SendOutbox, WAIT_LIMIT_MS,
};
pub use sidebar_doc::{SidebarDocFollower, SidebarDocStep, sidebar_doc_follower};
pub use terminal_chat::{
    TabFace, TerminalChatCandidate, TerminalChatFaces, TerminalChatFacts, TerminalChatSwap,
};
pub use terminal_prediction::{PredictedGlyph, PredictionLayout, TerminalPrediction};
pub use terminal_size_claim::{
    TerminalSizeClaimState, TerminalSizeClaimUpdate, terminal_size_claim_default_delay_ms,
    terminal_size_claim_update,
};
pub use vnc::{VncJsonError, vnc_json};
pub use workspaces_list::{
    ListDocReply, ListFrame, ListIndexPath, ListItemMove, ListMac, ListMacState, ListRow, ListRowInput,
    ListRowKind, ListRowValue, ListSection, ListSectionKind, ListSectionMove, ListStructure, ListValueChange,
    ListView, WorkspacesListError, WorkspacesListStore,
};

uniffi::setup_scaffolding!();

fn runtime() -> &'static Runtime {
    static RUNTIME: OnceLock<Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        init_logging();
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("cmux-mobile-link-ffi")
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

/// The library's own log, for rigs and measurement: off unless the app runs
/// with `CMUX_MOBILE_LOG` (a `tracing` filter such as
/// `info,cmux_mobile_link::dial=debug`; a simulator gets it as
/// `SIMCTL_CHILD_CMUX_MOBILE_LOG`), to stderr (`simctl launch --stderr`).
/// Without it nothing the link logs (its route, roams, TURN allocations)
/// reaches anyone on the phone side.
fn init_logging() {
    let Ok(filter) = tracing_subscriber::EnvFilter::try_from_env("CMUX_MOBILE_LOG") else { return };
    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_ansi(false)
        .with_writer(std::io::stderr)
        .try_init();
}

/// Run `future` on the library runtime and await it from any executor.
async fn on_runtime<F, T>(future: F) -> T
where
    F: std::future::Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    match runtime().spawn(future).await {
        Ok(value) => value,
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

/// Settings → Connection → Transport.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Transport {
    WebRtc,
    WireGuard,
    /// Tailscale only: plain TCP over the person's tailnet, through the
    /// Tailscale app's VPN; the built-in WireGuard never runs.
    Tailnet,
}

impl From<Transport> for cmux_mobile_link::TransportKind {
    fn from(value: Transport) -> Self {
        match value {
            Transport::WebRtc => Self::WebRtc,
            Transport::WireGuard => Self::WireGuard,
            Transport::Tailnet => Self::Tailnet,
        }
    }
}

/// How the link's bytes travel.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LinkPath {
    Direct,
    /// Through a TURN server over UDP.
    Turn,
    /// Through a TURN server reached over TLS (UDP blocked).
    TurnTls,
    /// Through cmux's own WebSocket relay over HTTPS (neither UDP nor TURN
    /// gets through: a network that allows only cmux's hosts, or only HTTPS).
    HttpsRelay,
    /// No working route at the moment.
    NoPath,
}

impl From<cmux_mobile_link::LinkPath> for LinkPath {
    fn from(value: cmux_mobile_link::LinkPath) -> Self {
        match value {
            cmux_mobile_link::LinkPath::Direct => Self::Direct,
            cmux_mobile_link::LinkPath::Turn => Self::Turn,
            cmux_mobile_link::LinkPath::TurnTls => Self::TurnTls,
            cmux_mobile_link::LinkPath::HttpsRelay => Self::HttpsRelay,
            cmux_mobile_link::LinkPath::NoPath => Self::NoPath,
        }
    }
}

/// The path as a person names it (`cmux_mobile_link::link_report::PathLabel`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LinkPathLabel {
    /// Peer to peer on this network.
    DirectLan,
    /// Peer to peer across the internet.
    DirectInternet,
    /// Peer to peer over a tailnet address.
    DirectTailnet,
    Turn,
    TurnTls,
    HttpsRelay,
    NoPath,
}

impl From<cmux_mobile_link::link_report::PathLabel> for LinkPathLabel {
    fn from(value: cmux_mobile_link::link_report::PathLabel) -> Self {
        use cmux_mobile_link::link_report::PathLabel;
        match value {
            PathLabel::DirectLan => Self::DirectLan,
            PathLabel::DirectInternet => Self::DirectInternet,
            PathLabel::DirectTailnet => Self::DirectTailnet,
            PathLabel::Turn => Self::Turn,
            PathLabel::TurnTls => Self::TurnTls,
            PathLabel::HttpsRelay => Self::HttpsRelay,
            PathLabel::None => Self::NoPath,
        }
    }
}

/// The kind of address at one end of the route, in ICE's terms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LinkCandidateKind {
    Host,
    ServerReflexive,
    PeerReflexive,
    Relay,
    Tailnet,
}

impl From<cmux_mobile_link::link_report::CandidateKind> for LinkCandidateKind {
    fn from(value: cmux_mobile_link::link_report::CandidateKind) -> Self {
        use cmux_mobile_link::link_report::CandidateKind;
        match value {
            CandidateKind::Host => Self::Host,
            CandidateKind::ServerReflexive => Self::ServerReflexive,
            CandidateKind::PeerReflexive => Self::PeerReflexive,
            CandidateKind::Relay => Self::Relay,
            CandidateKind::Tailnet => Self::Tailnet,
        }
    }
}

/// One lane of a bandwidth window (`cmux_mobile_link::bandwidth::LaneWindow`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BandwidthLane {
    /// `bulk`, `input`, and the lanes a newer link adds: one of the library's fixed names.
    pub lane: String,
    pub own_stream: bool,
    pub bytes_out: u64,
    pub bytes_in: u64,
    pub queued_bytes_max: u64,
    pub queue_age_max_ms: u64,
    pub blocked_ms: u64,
}

/// One closed bandwidth window of a link (`cmux_mobile_link::bandwidth::Window`): numbers and
/// fixed words only. Rates are kilobits a second.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BandwidthWindow {
    pub ms: u64,
    pub bytes_out: u64,
    pub bytes_in: u64,
    pub tx_kbps: Option<u64>,
    pub tx_kbps_p50: Option<u64>,
    pub tx_kbps_peak: Option<u64>,
    pub tx_samples: u32,
    pub tx_busy_ms: u64,
    pub tx_kbps_seen: u64,
    pub rx_kbps_peak: u64,
    pub rx_kbps_p50: Option<u64>,
    pub rtt_ms: Option<u32>,
    pub rtt_var_ms: Option<u32>,
    pub rtt_min_ms: Option<u32>,
    pub rtt_max_ms: Option<u32>,
    pub rtt_samples: u32,
    pub pings: u64,
    pub lost: u64,
    pub peer_wait_ms: Option<u32>,
    pub gaps: u32,
    /// `idle`, `app_limited`, `link_limited`, `queue_limited` or `peer_limited`.
    pub verdict: String,
    /// `queue_limited` only: the lane that waited and the lane that was sending.
    pub waited: Option<String>,
    pub behind: Option<String>,
    pub lanes: Vec<BandwidthLane>,
}

impl From<cmux_mobile_link::bandwidth::Window> for BandwidthWindow {
    fn from(window: cmux_mobile_link::bandwidth::Window) -> Self {
        Self {
            ms: window.ms,
            bytes_out: window.bytes_out,
            bytes_in: window.bytes_in,
            tx_kbps: window.tx_kbps,
            tx_kbps_p50: window.tx_kbps_p50,
            tx_kbps_peak: window.tx_kbps_peak,
            tx_samples: window.tx_samples,
            tx_busy_ms: window.tx_busy_ms,
            tx_kbps_seen: window.tx_kbps_seen,
            rx_kbps_peak: window.rx_kbps_peak,
            rx_kbps_p50: window.rx_kbps_p50,
            rtt_ms: window.rtt_ms,
            rtt_var_ms: window.rtt_var_ms,
            rtt_min_ms: window.rtt_min_ms,
            rtt_max_ms: window.rtt_max_ms,
            rtt_samples: window.rtt_samples,
            pings: window.pings,
            lost: window.lost,
            peer_wait_ms: window.peer_wait_ms,
            gaps: window.gaps,
            verdict: window.verdict.name().to_owned(),
            waited: window.waited.map(str::to_owned),
            behind: window.behind.map(str::to_owned),
            lanes: window
                .lanes
                .into_iter()
                .map(|lane| BandwidthLane {
                    lane: lane.lane.to_owned(),
                    own_stream: lane.own_stream,
                    bytes_out: lane.bytes_out,
                    bytes_in: lane.bytes_in,
                    queued_bytes_max: lane.queued_bytes_max,
                    queue_age_max_ms: lane.queue_age_max_ms,
                    blocked_ms: lane.blocked_ms,
                })
                .collect(),
        }
    }
}

/// One snapshot of a link (`LinkHandle::report`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkReport {
    pub transport: Transport,
    pub path: LinkPathLabel,
    pub local_candidate: Option<LinkCandidateKind>,
    pub remote_candidate: Option<LinkCandidateKind>,
    pub rtt_millis: Option<u32>,
    pub rtt_p50_millis: Option<u32>,
    pub bytes_sent: u64,
    pub bytes_received: u64,
    /// Bytes per second over the last five whole seconds.
    pub send_bytes_per_second: u64,
    pub receive_bytes_per_second: u64,
    /// Keystroke to its echo: the latest, the median of the last 32, and how many were timed.
    pub echo_millis: Option<u32>,
    pub echo_p50_millis: Option<u32>,
    pub echo_samples: u64,
    /// What a transport change should move (`cmux_mobile_link::link_proof`).
    pub proof: LinkProof,
}

/// What a transport change should move, since the link opened (`cmux_mobile_link::link_proof`),
/// for Settings → Connection. Each time: the latest, the median of the last 32, and how many
/// were taken. [`LinkProofWindow`] is the same link's figures for the app's latency records.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct LinkProof {
    /// The input lane's round trip: a keystroke's frame out to the Mac's reply on the lane.
    pub ack_millis: Option<u32>,
    pub ack_p50_millis: Option<u32>,
    pub ack_samples: u64,
    /// The main stream's round trip while it carried a transfer.
    pub busy_rtt_millis: Option<u32>,
    pub busy_rtt_p50_millis: Option<u32>,
    pub busy_rtt_samples: u64,
    /// After a path change, until the main stream answered.
    pub moved_millis: Option<u32>,
    pub moved_p50_millis: Option<u32>,
    pub moved_samples: u64,
    /// The app's probes: begun, late enough to ask on the input lane too, answered there while
    /// the main stream was silent, and those that heard nothing.
    pub probes: u64,
    pub probes_late: u64,
    pub probes_lane: u64,
    pub probes_failed: u64,
    /// Bytes per second of the uploads the link held back; nil before a whole second of one.
    pub upload_busy_bytes_per_second: Option<u64>,
    /// The best whole second each way (bytes).
    pub peak_send_bytes_per_second: u64,
    pub peak_receive_bytes_per_second: u64,
    /// The tunnel's loss repair: times Auto turned it on and datagrams it rebuilt; nil on a link
    /// with no tunnel of ours (WebRTC, Tailscale-only).
    pub repair_turn_ons: Option<u64>,
    pub repair_rebuilt: Option<u64>,
}

impl From<cmux_mobile_link::link_proof::ProofReading> for LinkProof {
    fn from(proof: cmux_mobile_link::link_proof::ProofReading) -> Self {
        Self {
            ack_millis: proof.ack.last_ms,
            ack_p50_millis: proof.ack.p50_ms,
            ack_samples: proof.ack.samples,
            busy_rtt_millis: proof.busy_rtt.last_ms,
            busy_rtt_p50_millis: proof.busy_rtt.p50_ms,
            busy_rtt_samples: proof.busy_rtt.samples,
            moved_millis: proof.moved.last_ms,
            moved_p50_millis: proof.moved.p50_ms,
            moved_samples: proof.moved.samples,
            probes: proof.probes.begun,
            probes_late: proof.probes.late,
            probes_lane: proof.probes.lane,
            probes_failed: proof.probes.failed,
            upload_busy_bytes_per_second: proof.upload_busy_bps,
            peak_send_bytes_per_second: proof.peak_up_bps,
            peak_receive_bytes_per_second: proof.peak_down_bps,
            repair_turn_ons: proof.repair.map(|repair| repair.turned_on),
            repair_rebuilt: proof.repair.map(|repair| repair.rebuilt),
        }
    }
}

/// What the link measured since the app last took it (`LinkHandle::take_proof`), for the app's
/// latency records (docs/OBSERVABILITY.md, "What the link lane feeds it"): counts and durations
/// only.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct LinkProofWindow {
    /// The main stream's round trips while it carried a transfer (ms), and the pings given up
    /// after 30 s.
    pub busy_rtt_millis: Vec<u32>,
    pub busy_given_up: u64,
    /// After each path change, until the main stream answered (ms), and those given up after 60 s.
    pub moved_millis: Vec<u32>,
    pub moved_given_up: u64,
    /// The app's probes: begun, late enough to ask on the input lane too, answered there while
    /// the main stream was silent.
    pub probes: u64,
    pub probes_late: u64,
    pub probes_lane: u64,
    /// How long the main stream wrote with its outbox backed up, and the bytes it took then.
    pub held_millis: u64,
    pub held_bytes: u64,
    /// The best whole second each way (bytes).
    pub peak_send_bytes: u64,
    pub peak_receive_bytes: u64,
    /// The tunnel's loss repair: times Auto turned it on, datagrams it rebuilt.
    pub repair_turn_ons: u64,
    pub repair_rebuilt: u64,
    /// The link closed since the last take; then whether a transfer was in flight, and whether
    /// a probe had failed in the 5 s before.
    pub closed: bool,
    pub closed_busy: bool,
    pub closed_after_probe: bool,
}

impl From<cmux_mobile_link::link_proof::ProofWindow> for LinkProofWindow {
    fn from(window: cmux_mobile_link::link_proof::ProofWindow) -> Self {
        let close = window.close.unwrap_or_default();
        Self {
            busy_rtt_millis: window.busy_rtt,
            busy_given_up: window.busy_given_up,
            moved_millis: window.moved,
            moved_given_up: window.moved_given_up,
            probes: window.probes.begun,
            probes_late: window.probes.late,
            probes_lane: window.probes.lane,
            held_millis: u64::try_from(window.upload_busy.as_millis()).unwrap_or(u64::MAX),
            held_bytes: window.upload_bytes,
            peak_send_bytes: window.peak_up,
            peak_receive_bytes: window.peak_down,
            repair_turn_ons: window.repair.turned_on,
            repair_rebuilt: window.repair.rebuilt,
            closed: window.close.is_some(),
            closed_busy: close.busy,
            closed_after_probe: close.after_probe,
        }
    }
}

impl From<cmux_mobile_link::link_report::LinkReport> for LinkReport {
    fn from(report: cmux_mobile_link::link_report::LinkReport) -> Self {
        let transport = match report.transport {
            "webrtc" => Transport::WebRtc,
            "tailnet" => Transport::Tailnet,
            _ => Transport::WireGuard,
        };
        Self {
            transport,
            path: report.path.into(),
            local_candidate: report.candidates.local.map(Into::into),
            remote_candidate: report.candidates.remote.map(Into::into),
            rtt_millis: report.rtt_ms,
            rtt_p50_millis: report.rtt_p50_ms,
            bytes_sent: report.bytes_sent,
            bytes_received: report.bytes_received,
            send_bytes_per_second: report.send_bps,
            receive_bytes_per_second: report.receive_bps,
            echo_millis: report.echo_ms,
            echo_p50_millis: report.echo_p50_ms,
            echo_samples: report.echo_samples,
            proof: report.proof.into(),
        }
    }
}

/// The WebRTC media session beside a WireGuard link (browser video).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MediaState {
    /// No session: nothing shows a browser tab, or this link has none
    /// (WebRTC transport, or a Mac without media sessions).
    Off,
    Connecting,
    /// Connected over `path`; `rtt_millis` is its ICE pair's round trip.
    Up {
        path: LinkPath,
        rtt_millis: Option<u32>,
    },
    /// The last attempt failed or the session dropped: browser video rides
    /// the WireGuard tunnel until a retry in `retry_in_millis` works.
    Failed {
        reason: String,
        retry_in_millis: u32,
    },
}

impl From<cmux_mobile_link::hybrid::MediaStatus> for MediaState {
    fn from(value: cmux_mobile_link::hybrid::MediaStatus) -> Self {
        let millis = |d: Duration| u32::try_from(d.as_millis()).unwrap_or(u32::MAX);
        match value {
            cmux_mobile_link::hybrid::MediaStatus::Off => Self::Off,
            cmux_mobile_link::hybrid::MediaStatus::Connecting => Self::Connecting,
            cmux_mobile_link::hybrid::MediaStatus::Up { path, rtt } => {
                Self::Up { path: path.into(), rtt_millis: rtt.map(millis) }
            }
            cmux_mobile_link::hybrid::MediaStatus::Failed { reason, retry_in } => {
                Self::Failed { reason, retry_in_millis: millis(retry_in) }
            }
        }
    }
}

/// Link state events, in order: `Connecting`, then `Connected` (or
/// `Disconnected` when the dial fails), then any number of `PathChanged`,
/// `Rtt` and `Media`, then one `Disconnected`.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum LinkEvent {
    Connecting {
        transport: Transport,
    },
    Connected {
        transport: Transport,
        path: LinkPath,
    },
    PathChanged {
        path: LinkPath,
    },
    Rtt {
        millis: u32,
    },
    /// The WebRTC media session beside a WireGuard link changed.
    Media {
        state: MediaState,
    },
    Disconnected {
        reason: String,
    },
}

/// Receives link state events on a library thread.
#[uniffi::export(with_foreign)]
pub trait LinkObserver: Send + Sync {
    fn on_event(&self, event: LinkEvent);
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum CmuxMobileError {
    #[error("invalid argument: {message}")]
    InvalidArgument { message: String },
    #[error("signaling: {message}")]
    Signaling { message: String },
    #[error("refused: {code}: {message}")]
    Refused { code: String, message: String },
    #[error("timed out")]
    Timeout,
    #[error("transport: {message}")]
    Transport { message: String },
    #[error("closed: {message}")]
    Closed { message: String },
}

/// The code of [`CmuxMobileError::Refused`] when no way to the Mac worked
/// and each one's failure is known (PROTOCOL.md "When no path works"): the
/// network blocks the link. Its message is the failures as one JSON object
/// (`cmux_mobile_link::dial::diagnosis::PathFailures`), which the app turns
/// into the person's sentence and the IT details.
pub const NETWORK_BLOCKED: &str = "network_blocked";

/// The code of [`CmuxMobileError::Refused`] when the cmux service refused the
/// access token (HTTP 401). The app refreshes the token once; a refused fresh
/// token is a revoked session (it stops redialing and asks to sign in).
pub const UNAUTHORIZED: &str = "unauthorized";

/// The code of [`CmuxMobileError::Refused`] when the app gave the dial up ([`DialCancel`]).
pub const CANCELLED: &str = "cancelled";

impl From<cmux_mobile_link::signaling::SignalingError> for CmuxMobileError {
    fn from(error: cmux_mobile_link::signaling::SignalingError) -> Self {
        match error {
            cmux_mobile_link::signaling::SignalingError::Unauthorized => {
                Self::Refused { code: UNAUTHORIZED.into(), message: error.to_string() }
            }
            other => Self::Signaling { message: other.to_string() },
        }
    }
}

impl From<DialError> for CmuxMobileError {
    fn from(error: DialError) -> Self {
        match error {
            DialError::Signaling(message) => Self::Signaling { message },
            DialError::Refused { code, message } => Self::Refused { code, message },
            DialError::Bye(reason) => Self::Refused { code: "bye".into(), message: reason },
            DialError::Timeout => Self::Timeout,
            DialError::Transport(message) | DialError::Unexpected(message) => Self::Transport { message },
            DialError::Blocked(failures) => {
                Self::Refused { code: NETWORK_BLOCKED.into(), message: failures.to_json() }
            }
            DialError::Cancelled => Self::Refused { code: CANCELLED.into(), message: "cancelled".into() },
        }
    }
}

impl From<cmux_mobile_link::LinkError> for CmuxMobileError {
    fn from(error: cmux_mobile_link::LinkError) -> Self {
        Self::Closed { message: error.to_string() }
    }
}

/// One message from a channel.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChannelMessage {
    Data {
        bytes: Vec<u8>,
    },
    /// The channel is closed; every later `recv` returns this again.
    Closed {
        code: String,
        reason: String,
    },
}

/// One step of a dial, `millis` after `connect` was called.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimingMark {
    pub name: String,
    pub millis: f64,
}

fn timing_marks(timeline: &Timeline) -> Vec<TimingMark> {
    timeline
        .marks()
        .into_iter()
        .map(|(name, at)| TimingMark { name, millis: (at.as_secs_f64() * 10_000.0).round() / 10.0 })
        .collect()
}

/// A connected link to one Mac.
#[derive(uniffi::Object)]
pub struct LinkHandle {
    link: cmux_mobile_link::Link,
    /// The (shared, warm) signaling socket this link was dialed on; it
    /// stays open for the next dial while the warm pool holds it.
    _signaling: Arc<WarmSocket>,
    transport: Transport,
    path: tokio::sync::watch::Receiver<cmux_mobile_link::LinkPath>,
    /// A direct path's peer address (`peer_scope`).
    peer: cmux_mobile_link::dial::PeerAddr,
    /// The route's candidate types (`report`).
    route: cmux_mobile_link::link_report::RouteWatch,
    watcher: Mutex<Option<tokio::task::JoinHandle<()>>>,
    timeline: Timeline,
    session_id: String,
    /// The WebRTC media session beside a WireGuard link, when both sides
    /// support one (cmux_mobile_link::hybrid).
    media: Option<cmux_mobile_link::hybrid::MediaManager>,
    /// The bandwidth windows in progress (`bandwidth_tick`): from link up until the app resets them.
    bandwidth: Mutex<Option<cmux_mobile_link::bandwidth::Windows>>,
}

impl Drop for LinkHandle {
    fn drop(&mut self) {
        self.link.close("handle dropped");
        if let Some(task) = self.watcher.lock().unwrap_or_else(PoisonError::into_inner).take() {
            task.abort();
        }
    }
}

impl LinkHandle {
    /// A remote surface's video stream: `browser` or `surface`.
    async fn open_remote_surface(
        &self,
        service: &'static str,
        args_json: String,
        observer: Arc<dyn BrowserObserver>,
    ) -> Result<Arc<BrowserStream>, CmuxMobileError> {
        let args: serde_json::Value = serde_json::from_str(&args_json)
            .map_err(|e| CmuxMobileError::InvalidArgument { message: format!("args_json: {e}") })?;
        if !args.is_object() {
            return Err(CmuxMobileError::InvalidArgument {
                message: "args_json must be a JSON object".into(),
            });
        }
        let mut args = args;
        let link = self.link.clone();
        let media = self.media.clone();
        on_runtime(async move {
            // With a media lane the page's video rides it (`video: "track"`:
            // a WebRTC track or RTP in the WireGuard tunnel); an older hostd
            // ignores the field and streams on the channel, which the viewer
            // reads either way.
            let lane = match link.media() {
                Some(cmux_mobile_link::media::MediaLane::In(lane)) if args.get("video").is_none() => {
                    Some(lane)
                }
                _ => None,
            };
            // This tab's frames carry `video_tag` (media/tag.rs): the lane
            // switches tabs without telling the phone when, and a refused
            // `open` never switches it, so each viewer keeps its own frames
            // beside the others instead of taking them from the tab before.
            let tag = u32::from_le_bytes(uuid::Uuid::new_v4().as_bytes()[..4].try_into().unwrap_or_default());
            if lane.is_some() {
                args["video"] = serde_json::Value::from("track");
                args["video_tag"] = serde_json::Value::from(tag);
            }
            let channel = link.open(service, args).await?;
            let track = match lane {
                Some(lane) => {
                    let frames = lane.subscribe_shared().await;
                    Some(browser::Track { lane, frames, tag })
                }
                None => None,
            };
            let (sender, receiver) = channel.split();
            // A shown browser tab wants the WebRTC media session (if this
            // link has one); it lets go when hidden or closed.
            Ok(browser::start(Arc::new(sender), receiver, observer, track, media))
        })
        .await
    }

    async fn open(
        &self,
        service: String,
        args_json: String,
        lane: cmux_mobile_link::Lane,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        let args: serde_json::Value = if args_json.trim().is_empty() {
            serde_json::json!({})
        } else {
            serde_json::from_str(&args_json)
                .map_err(|e| CmuxMobileError::InvalidArgument { message: format!("args_json: {e}") })?
        };
        if !args.is_object() {
            return Err(CmuxMobileError::InvalidArgument {
                message: "args_json must be a JSON object".into(),
            });
        }
        // A channel opened with `compression: "deflate-stream"` (a terminal's) or with
        // `compressions` listing `zstd-stream-v2` (acpmux) is read through its decoder here:
        // Swift gets the Mac's lines and messages whichever way the Mac sent them.
        let inflate = acpmux_stream::StreamRead::asked(&args);
        let link = self.link.clone();
        let channel = on_runtime(async move { link.open_on(&service, args, lane).await }).await?;
        let id = channel.id();
        let (sender, receiver) = channel.split();
        Ok(Arc::new(ChannelHandle {
            id,
            sender: Arc::new(sender),
            receiver: Arc::new(tokio::sync::Mutex::new(Receiving { receiver, inflate })),
            closed: Arc::new(Mutex::new(None)),
        }))
    }
}

#[uniffi::export]
impl LinkHandle {
    /// Open a channel to `service` (`echo`, `daemon`, `acpmux`, `file`) with
    /// `args_json`, a JSON object (empty string means `{}`). A refusal
    /// arrives as the first `recv`: `Closed { code: "unknown_service" … }`.
    pub async fn open_channel(
        &self,
        service: String,
        args_json: String,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        self.open(service, args_json, cmux_mobile_link::Lane::Bulk).await
    }

    /// `open_channel` on the input lane (PROTOCOL.md "Lanes"): for terminal
    /// keystrokes, resizes and their replies, which then never wait behind
    /// bulk output. With a Mac that has no input lane the channel rides the
    /// main stream at input priority.
    pub async fn open_input_channel(
        &self,
        service: String,
        args_json: String,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        self.open(service, args_json, cmux_mobile_link::Lane::Input).await
    }

    /// Whether the link has its own input-lane stream now.
    pub fn has_input_lane(&self) -> bool {
        self.link.input_lane() == cmux_mobile_link::LaneState::Ready
    }

    /// `open_channel` on the open chat's lane (PROTOCOL.md "Lanes", `chat`):
    /// for the chat on screen, whose words then never wait behind other
    /// chats, the list or a file. With a Mac or a carrier that has no such
    /// stream it is an ordinary channel on the main stream.
    pub async fn open_chat_channel(
        &self,
        service: String,
        args_json: String,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        self.open(service, args_json, cmux_mobile_link::Lane::Chat).await
    }

    /// `open_channel` on the lane for large bodies (PROTOCOL.md "Lanes",
    /// `body`): images, video, attachments and file previews. With a Mac or
    /// a carrier that has no such stream it is an ordinary channel on the
    /// main stream.
    pub async fn open_body_channel(
        &self,
        service: String,
        args_json: String,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        self.open(service, args_json, cmux_mobile_link::Lane::Body).await
    }

    /// `open_channel` on the Workspaces list's lane (PROTOCOL.md "Lanes",
    /// `list`). With a Mac or a carrier that has no such stream it is what
    /// `open_input_channel` opens, as the list's channel was before the lane.
    pub async fn open_list_channel(
        &self,
        service: String,
        args_json: String,
    ) -> Result<Arc<ChannelHandle>, CmuxMobileError> {
        self.open(service, args_json, cmux_mobile_link::Lane::List).await
    }

    /// Whether the link has the Workspaces list's own stream now.
    pub fn has_list_lane(&self) -> bool {
        self.link.lane_state(cmux_mobile_link::Lane::List) == cmux_mobile_link::LaneState::Ready
    }

    /// Whether the link has the open chat's own stream now.
    pub fn has_chat_lane(&self) -> bool {
        self.link.lane_state(cmux_mobile_link::Lane::Chat) == cmux_mobile_link::LaneState::Ready
    }

    /// Whether the link has the stream for large bodies now.
    pub fn has_body_lane(&self) -> bool {
        self.link.lane_state(cmux_mobile_link::Lane::Body) == cmux_mobile_link::LaneState::Ready
    }

    /// Open a streamed Mac browser tab (`browser` service, args JSON
    /// `{"tab", "url"}`): frames and host messages go to `observer`.
    pub async fn open_browser(
        &self,
        args_json: String,
        observer: Arc<dyn BrowserObserver>,
    ) -> Result<Arc<BrowserStream>, CmuxMobileError> {
        self.open_remote_surface("browser", args_json, observer).await
    }

    /// Open a streamed Mac simulator surface (a phone tab: `surface` service,
    /// args JSON `{"tab"}`). The stream is a browser tab's (the same viewer,
    /// media lane and lane ownership); only the Mac's source differs.
    pub async fn open_surface(
        &self,
        args_json: String,
        observer: Arc<dyn BrowserObserver>,
    ) -> Result<Arc<BrowserStream>, CmuxMobileError> {
        self.open_remote_surface("surface", args_json, observer).await
    }

    /// The shown workspace has browser tabs: open the WebRTC media session
    /// beside this WireGuard link ahead of the first tab (no-op without one).
    pub fn warm_media(&self) {
        if let Some(media) = &self.media {
            let media = media.clone();
            runtime().spawn(async move { media.warm() });
        }
    }

    /// The WebRTC media session's state (`Off` on links without one).
    pub fn media_state(&self) -> MediaState {
        self.media.as_ref().map_or(MediaState::Off, |m| m.status().borrow().clone().into())
    }

    /// Debug: close the media session's peer connection at once, as a dead
    /// path would; video falls back to the tunnel and the session is dialed
    /// again.
    pub fn kill_media(&self) {
        if let Some(media) = &self.media {
            media.kill();
        }
    }

    /// Round-trip one ping; milliseconds.
    pub async fn ping(&self) -> Result<u32, CmuxMobileError> {
        let link = self.link.clone();
        let rtt = on_runtime(async move { link.ping().await }).await?;
        Ok(u32::try_from(rtt.as_millis()).unwrap_or(u32::MAX))
    }

    /// Whether the link is alive within `timeout_ms`: the round trip in
    /// milliseconds on the pong, `None` when other frames from the Mac came
    /// first (a slow relay's queue; the link is alive), an error only when
    /// nothing came back at all or the link closed. The app's heartbeat,
    /// foreground and presence checks use it, so a busy link is never
    /// closed for a late pong (link-reliability-20261023.md).
    pub async fn probe(&self, timeout_ms: u32) -> Result<Option<u32>, CmuxMobileError> {
        let link = self.link.clone();
        let timeout = Duration::from_millis(u64::from(timeout_ms));
        let rtt = on_runtime(async move { link.probe(timeout).await }).await?;
        Ok(rtt.map(|rtt| u32::try_from(rtt.as_millis()).unwrap_or(u32::MAX)))
    }

    pub fn transport(&self) -> Transport {
        self.transport
    }

    pub fn path(&self) -> LinkPath {
        (*self.path.borrow()).into()
    }

    /// Where the direct path's peer address is: `lan`, `tailnet` (100.64.0.0/10 or Tailscale's
    /// IPv6 range), `wan`, or empty on a relayed path or before a route
    /// (`cmux_mobile_link::dial::peer_scope`). The app's DEBUG hand-off receipt names it, so a dev
    /// link over Tailscale says so.
    pub fn peer_scope(&self) -> String {
        cmux_mobile_link::dial::peer_scope(*self.peer.borrow()).to_owned()
    }

    pub fn is_closed(&self) -> bool {
        self.link.is_closed()
    }

    /// One reading of the link for its bandwidth windows (`cmux_mobile_link::bandwidth`): the app
    /// calls it once a second while the session timeline is on, and gets the window this reading
    /// closed, if any (every ten seconds with traffic, every five minutes without). Reads atomics
    /// and three short locks; a link the app never ticks pays nothing.
    pub fn bandwidth_tick(&self) -> Option<BandwidthWindow> {
        let reading = self.link.bandwidth_reading();
        let mut windows = self.bandwidth.lock().unwrap_or_else(PoisonError::into_inner);
        windows.get_or_insert_with(cmux_mobile_link::bandwidth::Windows::new).tick(reading).map(Into::into)
    }

    /// Closes the window in progress now (the path changed, the link ended, the timeline went
    /// off): `None` when the app never ticked or nothing was read since the last window.
    pub fn bandwidth_flush(&self) -> Option<BandwidthWindow> {
        let mut windows = self.bandwidth.lock().unwrap_or_else(PoisonError::into_inner);
        windows.as_mut()?.flush(tokio::time::Instant::now()).map(Into::into)
    }

    /// Forgets the window in progress: the timeline went off, and nothing of it is kept.
    pub fn bandwidth_reset(&self) {
        *self.bandwidth.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// What the link travels on right now, for Settings → Connection and the terminal's debug
    /// overlay: the path as a person names it, the candidate types at each end, the round trip,
    /// recent throughput and keystroke-to-echo latency (`cmux_mobile_link::link_report`). Cheap:
    /// poll it once a second while it is on screen.
    pub fn report(&self) -> LinkReport {
        let report = self.link.report(
            self.transport.into(),
            *self.path.borrow(),
            *self.peer.borrow(),
            *self.route.borrow(),
        );
        report.into()
    }

    /// What the link measured since the last call, which takes it
    /// (`cmux_mobile_link::link_proof`): one caller, the app's link controller, which sends it
    /// with its latency records. Cheap: a lock and two short lists.
    pub fn take_proof(&self) -> LinkProofWindow {
        self.link.take_proof().into()
    }

    /// Milliseconds since the link last received any frame from the Mac.
    /// Any frame proves the link alive as a probe's pong would, so the app's
    /// heartbeat probes only a link quiet for a whole beat.
    pub fn received_ago_ms(&self) -> u64 {
        u64::try_from(self.link.received_ago().as_millis()).unwrap_or(u64::MAX)
    }

    /// Milliseconds since the link last received a frame other than a ping
    /// or a pong. With Align Keepalives on, the heartbeat probes a link with
    /// no traffic for a whole beat on the keepalive beat.
    pub fn traffic_ago_ms(&self) -> u64 {
        u64::try_from(self.link.traffic_ago().as_millis()).unwrap_or(u64::MAX)
    }

    /// Close the link and its transport. The signaling socket stays warm
    /// for the next dial (`reset_warm_state` closes it).
    pub fn close(&self) {
        self.link.close("closed by the app");
    }

    /// The dial's steps (`signaling_open`, `ice_connected`, `channel_open`,
    /// `link_ready`, ...), each in milliseconds since `connect` was called.
    /// Marks recorded later (the first ping, `first_pong`) appear as they come.
    pub fn timings(&self) -> Vec<TimingMark> {
        timing_marks(&self.timeline)
    }

    /// The latest WireGuard roam of this link (`network_changed`,
    /// `roam_reasserted`, `roam_first_packet`, `roam_direct` or `roam_turn`,
    /// ...), in milliseconds since the network changed; empty before any.
    pub fn roam_timings(&self) -> Vec<TimingMark> {
        cmux_mobile_link::dial::wireguard::roam_timeline(&self.session_id)
            .map(|timeline| timing_marks(&timeline))
            .unwrap_or_default()
    }

    /// Debug: measure a network change. Pings back to back for 1 s, then
    /// takes this device's network away (every WireGuard session's socket
    /// and TURN allocation go dead) and, when `roam`, roams at once; keeps
    /// pinging for `window_ms`. Returns JSON: `stall_ms` (the longest wait
    /// for a pong from the change on), `pongs`, `path` at the end, and the
    /// roam marks.
    pub async fn debug_network_change_probe(&self, roam: bool, window_ms: u32) -> String {
        let link = self.link.clone();
        let path = self.path.clone();
        let session_id = self.session_id.clone();
        on_runtime(async move {
            let pinging = async |until: std::time::Instant, gaps: &mut Vec<Duration>| {
                let mut last = std::time::Instant::now();
                while std::time::Instant::now() < until {
                    if link.ping().await.is_err() {
                        break;
                    }
                    let now = std::time::Instant::now();
                    gaps.push(now - last);
                    last = now;
                }
            };
            let mut warmup = Vec::new();
            pinging(std::time::Instant::now() + Duration::from_secs(1), &mut warmup).await;
            let changed = std::time::Instant::now();
            let hit = cmux_mobile_link::dial::wireguard::simulate_network_loss(None, true);
            let roam_task = roam.then(|| tokio::spawn(cmux_mobile_link::dial::wireguard::network_changed()));
            let mut gaps = Vec::new();
            pinging(changed + Duration::from_millis(u64::from(window_ms)), &mut gaps).await;
            if let Some(task) = roam_task {
                let _ = task.await;
            }
            let stall = gaps.iter().max().copied().unwrap_or_default();
            let marks: Vec<serde_json::Value> = cmux_mobile_link::dial::wireguard::roam_timeline(&session_id)
                .map(|timeline| timing_marks(&timeline))
                .unwrap_or_default()
                .into_iter()
                .map(|mark| serde_json::json!({ "name": mark.name, "ms": mark.millis }))
                .collect();
            let path = path.borrow().as_str();
            serde_json::json!({
                "roam": roam,
                "sessions": hit,
                "stall_ms": (stall.as_secs_f64() * 10_000.0).round() / 10.0,
                "pongs": gaps.len(),
                "warmup_max_ms": warmup.iter().max().map_or(0.0, |gap| gap.as_secs_f64() * 1000.0),
                "path": path,
                "marks": marks,
                "link_closed": link.is_closed(),
            })
            .to_string()
        })
        .await
    }
}

/// One multiplexed channel.
#[derive(uniffi::Object)]
pub struct ChannelHandle {
    id: u32,
    sender: Arc<ChannelSender>,
    receiver: Arc<tokio::sync::Mutex<Receiving>>,
    closed: Arc<Mutex<Option<(String, String)>>>,
}

/// A channel's receiving end, and how its frames are read (`acpmux_stream.rs`): as they came,
/// or through the deflate or zstd stream the channel was opened with.
struct Receiving {
    receiver: ChannelReceiver,
    inflate: acpmux_stream::StreamRead,
}

impl Receiving {
    /// The next event, a stream's frames read back to the sender's bytes. A stream that cannot
    /// be read (`Err`) ends the channel: nothing after a bad frame can be trusted.
    async fn next(&mut self) -> Result<Option<ChannelEvent>, String> {
        if let Some(ready) = self.inflate.ready()? {
            return Ok(Some(ChannelEvent::Data(ready.into())));
        }
        loop {
            let event = self.receiver.recv().await;
            if let acpmux_stream::StreamRead::Plain = self.inflate {
                return Ok(event);
            }
            let bytes = match event {
                Some(ChannelEvent::Data(bytes)) => bytes,
                other => return Ok(other),
            };
            // Part of a frame or an envelope: nothing to hand over until the rest arrives.
            if let Some(out) = self.inflate.feed(&bytes)? {
                return Ok(Some(ChannelEvent::Data(out.into())));
            }
        }
    }
}

#[uniffi::export]
impl ChannelHandle {
    pub fn id(&self) -> u32 {
        self.id
    }

    pub async fn send(&self, data: Vec<u8>) -> Result<(), CmuxMobileError> {
        let sender = Arc::clone(&self.sender);
        on_runtime(async move { sender.send(data.into()).await }).await?;
        Ok(())
    }

    /// The next message. Calls are serialized; after `Closed` every call
    /// returns the same `Closed`.
    pub async fn recv(&self) -> ChannelMessage {
        if let Some((code, reason)) = self.closed.lock().unwrap_or_else(PoisonError::into_inner).clone() {
            return ChannelMessage::Closed { code, reason };
        }
        let receiver = Arc::clone(&self.receiver);
        let closed = Arc::clone(&self.closed);
        let sender = Arc::clone(&self.sender);
        on_runtime(async move {
            let event = match receiver.lock().await.next().await {
                Ok(event) => event,
                Err(reason) => {
                    tracing::warn!(%reason, "a channel's compressed stream could not be read; closing it");
                    *closed.lock().unwrap_or_else(PoisonError::into_inner) =
                        Some(("protocol".into(), reason.clone()));
                    sender.close("protocol", &reason).await;
                    return ChannelMessage::Closed { code: "protocol".into(), reason };
                }
            };
            match event {
                Some(ChannelEvent::Data(bytes)) => ChannelMessage::Data { bytes: bytes.to_vec() },
                Some(ChannelEvent::Closed(info)) => {
                    *closed.lock().unwrap_or_else(PoisonError::into_inner) =
                        Some((info.code.clone(), info.reason.clone()));
                    ChannelMessage::Closed { code: info.code, reason: info.reason }
                }
                None => {
                    let stored = closed.lock().unwrap_or_else(PoisonError::into_inner).clone();
                    let (code, reason) = stored.unwrap_or_else(|| ("closed".into(), String::new()));
                    ChannelMessage::Closed { code, reason }
                }
            }
        })
        .await
    }

    pub async fn close(&self, code: String, reason: String) {
        let sender = Arc::clone(&self.sender);
        on_runtime(async move { sender.close(&code, &reason).await }).await;
    }
}

/// Dial options beyond the transport. Every field has a default, so
/// `ConnectOptions()` in Swift is the plain dial.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ConnectOptions {
    /// Debug "simulate distant network": skip every direct path. WebRTC
    /// uses ICE transport policy `relay` with the service's TURN servers,
    /// WireGuard only its TURN allocation (path `Turn`, or `TurnTls` when
    /// the allocation had to use TLS). No TURN server fails the dial.
    #[uniffi(default = false)]
    pub relay_only: bool,
    /// Debug "simulate a network that blocks UDP": WireGuard sends and
    /// accepts no plain UDP and skips TURN over UDP, so it rides TURN over
    /// TLS on 443 (path `TurnTls`). WebRTC ignores it.
    #[uniffi(default = false)]
    pub block_udp: bool,
    /// Debug "simulate a network whose only way out is its proxy": like
    /// `block_udp`, and TURN over TLS must leave through the system's proxy
    /// (Settings > Wi-Fi > HTTP Proxy, PAC, an MDM profile); with none for the
    /// TURN server the dial fails at once and says so. WebRTC ignores it.
    #[uniffi(default = false)]
    pub proxy_only: bool,
    /// Debug "simulate a firewall that drops WireGuard": STUN and TURN's own
    /// requests pass, every UDP datagram carrying WireGuard (plain, or inside
    /// TURN over UDP) is dropped both ways, so WireGuard falls through to TURN
    /// over TLS (path `TurnTls`). WebRTC ignores it.
    #[uniffi(default = false)]
    pub drop_wireguard: bool,
    /// Debug "Relay via cmux (HTTPS) only": WireGuard sends no plain UDP and
    /// takes no TURN allocation; it joins cmux's WebSocket relay at once and
    /// rides it (path `HttpsRelay`). WebRTC ignores it.
    #[uniffi(default = false)]
    pub force_relay: bool,
    /// Debug: do not offer the media lane, so browser video rides its
    /// reliable channel on either transport (the comparison baseline).
    #[uniffi(default = false)]
    pub no_video_lane: bool,
    /// WireGuard: no WebRTC media session beside the link, so browser video
    /// rides RTP inside the tunnel (the "WireGuard only" comparison).
    #[uniffi(default = false)]
    pub no_webrtc_media: bool,
    /// WireGuard: the person's Settings > Transport > Ultra Mode, as the app
    /// stores it: `"off"`, `"auto"` (the default: no extra data on a clean
    /// link, repair data once packets are lost, capped while
    /// `set_cellular_path` says cellular) or `"always"` (repair data on
    /// every datagram, about 2-3x the bytes).
    #[uniffi(default = "auto")]
    pub ultra: String,
}

/// Dial `mac_device_id` from this phone (`device_id`) over `transport`.
/// `base_url` is the backend (`https://cmux-mobile-api-…workers.dev`), `token`
/// a Stack access token, `team_id` the team whose signaling hub to use.
/// Same as `connect_with_options` with default options.
#[uniffi::export]
pub async fn connect(
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
    mac_device_id: String,
    transport: Transport,
    observer: Option<Arc<dyn LinkObserver>>,
) -> Result<Arc<LinkHandle>, CmuxMobileError> {
    connect_with_options(
        base_url,
        token,
        team_id,
        device_id,
        mac_device_id,
        transport,
        ConnectOptions::default(),
        observer,
    )
    .await
}

/// `connect` with `options` (relay only).
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub async fn connect_with_options(
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
    mac_device_id: String,
    transport: Transport,
    options: ConnectOptions,
    observer: Option<Arc<dyn LinkObserver>>,
) -> Result<Arc<LinkHandle>, CmuxMobileError> {
    let request = connect_request(base_url, token, team_id, device_id, mac_device_id, transport, &options);
    on_runtime(connect_inner(request, observer)).await
}

/// The app's dial as a [`ConnectRequest`].
fn connect_request(
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
    mac_device_id: String,
    transport: Transport,
    options: &ConnectOptions,
) -> ConnectRequest {
    ConnectRequest {
        base_url,
        token,
        team_id,
        device_id,
        mac_device_id,
        transport,
        include_loopback: false,
        relay_only: options.relay_only,
        block_udp: options.block_udp,
        proxy_only: options.proxy_only,
        drop_wireguard: options.drop_wireguard,
        force_relay: options.force_relay,
        video_lane: !options.no_video_lane,
        webrtc_media: !options.no_webrtc_media
            && std::env::var_os("CMUX_MOBILE_DEV_NO_WEBRTC_MEDIA").is_none(),
        ultra: cmux_mobile_link::UltraSetting::parse(&options.ultra),
    }
}

/// Gives one dial up ([`connect_cancellable`]). The app makes one per dial and calls `cancel`
/// when it no longer wants that dial's link: another dial landed first, the link kept beside
/// it answered, the Mac or the transport changed. A Swift task's cancellation does not reach a
/// Rust future, so without this the dial ran on, the Mac brought its link up, and the phone
/// closed it when it landed (`cmux_mobile_link::DialCancel`).
#[derive(uniffi::Object, Default)]
pub struct DialCancel(cmux_mobile_link::DialCancel);

#[uniffi::export]
impl DialCancel {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Ends the dial now: its `connect_cancellable` fails with `Refused { code: "cancelled" }`
    /// and the Mac is told, so its answer ends too. Safe to call more than once, before the dial
    /// starts, or after it ended (then it does nothing: a link already returned stays open).
    pub fn cancel(&self) {
        self.0.cancel();
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.is_cancelled()
    }
}

/// `connect_with_options` for a dial the app may give up: `cancel.cancel()` ends it.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub async fn connect_cancellable(
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
    mac_device_id: String,
    transport: Transport,
    options: ConnectOptions,
    observer: Option<Arc<dyn LinkObserver>>,
    cancel: Arc<DialCancel>,
) -> Result<Arc<LinkHandle>, CmuxMobileError> {
    let request = connect_request(base_url, token, team_id, device_id, mac_device_id, transport, &options);
    let cancel = cancel.0.clone();
    on_runtime(async move { WarmPool::shared().connect_cancellable(request, observer, cancel).await }).await
}

/// Whether this device has a tailnet address now (the Tailscale app's VPN is
/// connected): Settings > Connection shows it, and a Tailscale-only dial
/// fails at once without it.
#[uniffi::export]
pub fn tailscale_connected() -> bool {
    cmux_mobile_link::dial::tailnet::tailscale_up()
}

/// Why a Tailscale-only dial failed, from its error text (the app's message
/// and its fallback to the built-in transport).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TailnetFailure {
    /// Tailscale is off or not connected on this iPhone.
    PhoneOff,
    /// Tailscale is off on the Mac.
    MacOff,
    /// The Mac's tailnet address did not answer.
    Unreachable,
    /// The Mac never answered (its cmux predates Tailscale-only links, or it slept).
    NoAnswer,
    /// The cmux service does not relay Tailscale-only dials yet.
    ServiceTooOld,
}

/// The Tailscale-only failure `message` (a dial error's text) names, if any.
#[uniffi::export]
pub fn tailnet_failure(message: String) -> Option<TailnetFailure> {
    use cmux_mobile_link::dial::tailnet::TailnetFailure as Link;
    Link::classify(&message).map(|failure| match failure {
        Link::PhoneOff => TailnetFailure::PhoneOff,
        Link::MacOff => TailnetFailure::MacOff,
        Link::Unreachable => TailnetFailure::Unreachable,
        Link::NoAnswer => TailnetFailure::NoAnswer,
        Link::ServiceTooOld => TailnetFailure::ServiceTooOld,
    })
}

/// The library version.
#[uniffi::export]
pub fn cmux_mobile_version() -> String {
    env!("CARGO_PKG_VERSION").to_owned()
}

#[doc(hidden)]
pub struct ConnectRequest {
    pub base_url: String,
    pub token: String,
    pub team_id: String,
    pub device_id: String,
    pub mac_device_id: String,
    pub transport: Transport,
    pub include_loopback: bool,
    pub relay_only: bool,
    pub block_udp: bool,
    /// `ConnectOptions::proxy_only`.
    pub proxy_only: bool,
    /// `ConnectOptions::drop_wireguard`.
    pub drop_wireguard: bool,
    /// Debug: ride cmux's WebSocket relay only (`ConnectOptions::force_relay`).
    pub force_relay: bool,
    /// Offer the media lane (browser video as RTP: a WebRTC track, or UDP inside the WireGuard tunnel).
    pub video_lane: bool,
    /// WireGuard: offer a WebRTC media session beside the link for browser
    /// video (cmux_mobile_link::hybrid).
    pub webrtc_media: bool,
    /// WireGuard: Settings > Transport > Ultra Mode (`ConnectOptions::ultra`).
    pub ultra: cmux_mobile_link::UltraSetting,
}

fn emit(observer: &Option<Arc<dyn LinkObserver>>, event: LinkEvent) {
    if let Some(observer) = observer {
        observer.on_event(event);
    }
}

/// `connect` on the process's warm pool, on the caller's runtime.
#[doc(hidden)]
pub async fn connect_inner(
    request: ConnectRequest,
    observer: Option<Arc<dyn LinkObserver>>,
) -> Result<Arc<LinkHandle>, CmuxMobileError> {
    WarmPool::shared().connect(request, observer).await
}

async fn connect_on(
    pool: &Arc<Warm>,
    request: ConnectRequest,
    observer: Option<Arc<dyn LinkObserver>>,
    cancel: cmux_mobile_link::DialCancel,
) -> Result<Arc<LinkHandle>, CmuxMobileError> {
    let timeline = Timeline::new();
    let transport = request.transport;
    emit(&observer, LinkEvent::Connecting { transport });
    let result = dial(pool, &request, &timeline, &cancel).await;
    let (connected, signaling) = match result {
        Ok(ok) => ok,
        Err(error) => {
            emit(&observer, LinkEvent::Disconnected { reason: error.to_string() });
            return Err(error);
        }
    };
    let mut path = connected.path.clone();
    emit(&observer, LinkEvent::Connected { transport, path: (*path.borrow()).into() });
    let media = connected.webrtc_media.then(|| media_manager(pool, &request, &connected, &signaling));
    let mut media_status = media.as_ref().map(cmux_mobile_link::hybrid::MediaManager::status);
    let link = connected.link.clone();
    let watcher = tokio::spawn(async move {
        let mut rtt = link.rtt();
        let mut closed = link.closed_state();
        loop {
            let media_changed = async {
                match media_status.as_mut() {
                    Some(status) => status.changed().await.is_ok(),
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                changed = media_changed => {
                    if !changed {
                        media_status = None;
                        continue;
                    }
                    if let Some(status) = media_status.as_mut() {
                        let state = status.borrow_and_update().clone().into();
                        emit(&observer, LinkEvent::Media { state });
                    }
                }
                changed = path.changed() => {
                    if changed.is_err() { break; }
                    emit(&observer, LinkEvent::PathChanged { path: (*path.borrow_and_update()).into() });
                }
                changed = rtt.changed() => {
                    if changed.is_err() { break; }
                    let value = *rtt.borrow_and_update();
                    if let Some(value) = value {
                        emit(&observer, LinkEvent::Rtt { millis: u32::try_from(value.as_millis()).unwrap_or(u32::MAX) });
                    }
                }
                reason = closed.wait_for(Option::is_some) => {
                    let reason = reason.map(|r| r.clone().unwrap_or_default()).unwrap_or_default();
                    emit(&observer, LinkEvent::Disconnected { reason });
                    return;
                }
            }
        }
        let reason = link.closed().await;
        emit(&observer, LinkEvent::Disconnected { reason });
    });
    // Measure once right away so the app shows an RTT immediately.
    let first_ping = connected.link.clone();
    let ping_timeline = timeline.clone();
    tokio::spawn(async move {
        if first_ping.ping().await.is_ok() {
            ping_timeline.mark("first_pong");
        }
    });
    // The path report (PROTOCOL.md "Link stats"): on the pool's current socket for this team and
    // device, so a replaced socket still carries it; it ends with the link.
    cmux_mobile_link::link_stat::spawn(
        connected.link.clone(),
        connected.transport,
        connected.path.clone(),
        timeline.clone(),
        current_signaling(pool, &signaling),
    );
    // What a transport change should move (`cmux_mobile_link::link_proof`): the pings that time
    // a path change and a stream that carries a transfer. It ends with the link.
    cmux_mobile_link::link_proof::spawn(connected.link.clone(), connected.path.clone());
    Ok(Arc::new(LinkHandle {
        link: connected.link,
        _signaling: signaling,
        transport,
        path: connected.path,
        peer: connected.peer,
        route: connected.route,
        watcher: Mutex::new(Some(watcher)),
        timeline,
        session_id: connected.session_id,
        media,
        bandwidth: Mutex::new(Some(cmux_mobile_link::bandwidth::Windows::since(tokio::time::Instant::now()))),
    }))
}

/// The pool's current signaling socket for `socket`'s team and device, else `socket` itself while
/// it is open (the media session and the path report send on it).
fn current_signaling(
    pool: &Arc<Warm>,
    socket: &Arc<WarmSocket>,
) -> cmux_mobile_link::hybrid::SignalingSource {
    let key = socket.key.clone();
    let fallback = socket.client.clone();
    let pool = Arc::clone(pool);
    Arc::new(move || {
        let key = key.clone();
        let fallback = fallback.clone();
        let pool = Arc::clone(&pool);
        Box::pin(async move {
            match pool.pooled(&key).await {
                Some(socket) => Some(socket.client.clone()),
                None => (fallback.closed_reason().is_none()).then_some(fallback),
            }
        })
    })
}

/// The phone's media session manager for a WireGuard link both sides
/// agreed to pair with a WebRTC media session. It dials on the warm pool's
/// current socket for this team and device (the link's may have been
/// replaced since) with fresh ICE servers.
fn media_manager(
    pool: &Arc<Warm>,
    request: &ConnectRequest,
    connected: &cmux_mobile_link::Connected,
    socket: &Arc<WarmSocket>,
) -> cmux_mobile_link::hybrid::MediaManager {
    let signaling = current_signaling(pool, socket);
    let base_url = request.base_url.clone();
    let token = request.token.clone();
    // Cached servers while fresh; else fetched with the dial's token (best
    // effort: an expired token leaves host candidates only).
    let ice_pool = Arc::clone(pool);
    let ice: cmux_mobile_link::hybrid::IceSource = Arc::new(move || {
        let (base_url, token) = (base_url.clone(), token.clone());
        let pool = Arc::clone(&ice_pool);
        Box::pin(
            async move { without_turn_if_asked(pool.ice_servers(&base_url, &token, &Timeline::new()).await) },
        )
    });
    cmux_mobile_link::hybrid::MediaManager::start(cmux_mobile_link::hybrid::MediaConfig {
        link: connected.link.clone(),
        mac: request.mac_device_id.clone(),
        link_session: connected.session_id.clone(),
        signaling,
        ice,
        options: DialOptions {
            include_loopback: request.include_loopback,
            relay_only: request.relay_only || std::env::var_os("CMUX_MOBILE_DEV_RELAY_ONLY").is_some(),
            block_udp: request.block_udp || std::env::var_os("CMUX_MOBILE_DEV_BLOCK_UDP").is_some(),
            ..DialOptions::default()
        },
        linger: cmux_mobile_link::hybrid::LINGER,
    })
}

// MARK: Warm state

/// What identifies a signaling socket: one per (service, team, device).
#[derive(Debug, Clone, PartialEq, Eq)]
struct SocketKey {
    base_url: String,
    team_id: String,
    device_id: String,
    /// The build space the socket's upgrade carried (`set_build_space`): a
    /// change opens a new socket instead of reusing one in the old space.
    build_space: Option<BuildSpace>,
}

/// A signaling socket shared by the warm pool and the links dialed on it;
/// it closes when the last of them lets go.
#[doc(hidden)]
pub struct WarmSocket {
    key: SocketKey,
    client: SignalingClient,
}

impl Drop for WarmSocket {
    fn drop(&mut self) {
        self.client.close();
    }
}

/// State kept between dials so a dial does not pay for work an earlier
/// dial or `prewarm` already did: one HTTP connection pool (a
/// warm TLS connection to the service), `GET /v1/ice` results per service
/// (TTL-aware), and the link device's signaling socket.
struct Warm {
    http: HttpClient,
    ice: Mutex<Vec<(String, Arc<IceCache>)>>,
    /// Warm sockets, newest last (a few: one per team and device in use).
    sockets: tokio::sync::Mutex<Vec<Arc<WarmSocket>>>,
    /// Held while a socket opens, so a dial that starts while `prewarm` is
    /// opening one waits for it instead of opening a second (the service
    /// keeps one socket per device and would close the first).
    opening: tokio::sync::Mutex<()>,
}

/// How many warm sockets are kept (the oldest goes first).
const MAX_WARM_SOCKETS: usize = 8;

/// A warm pool. The exported functions (`connect`, `prewarm`,
/// `network_changed`, `reset_warm_state`) all use the process's shared one;
/// a test makes its own, so another test's `reset` or its sockets filling
/// the `MAX_WARM_SOCKETS` cap cannot empty it mid-test.
#[doc(hidden)]
#[derive(Clone)]
pub struct WarmPool(Arc<Warm>);

impl Default for WarmPool {
    fn default() -> Self {
        Self::new()
    }
}

impl WarmPool {
    /// An empty pool of its own.
    pub fn new() -> Self {
        Self(Arc::new(Warm {
            http: ApiClient::http_client(),
            ice: Mutex::new(Vec::new()),
            sockets: tokio::sync::Mutex::new(Vec::new()),
            opening: tokio::sync::Mutex::new(()),
        }))
    }

    /// The process's pool, the one the exported functions use.
    pub fn shared() -> &'static WarmPool {
        static WARM: OnceLock<WarmPool> = OnceLock::new();
        WARM.get_or_init(WarmPool::new)
    }

    /// `connect_inner` on this pool.
    pub async fn connect(
        &self,
        request: ConnectRequest,
        observer: Option<Arc<dyn LinkObserver>>,
    ) -> Result<Arc<LinkHandle>, CmuxMobileError> {
        connect_on(&self.0, request, observer, cmux_mobile_link::DialCancel::new()).await
    }

    /// `connect` for a dial the caller may give up (`connect_cancellable`).
    pub async fn connect_cancellable(
        &self,
        request: ConnectRequest,
        observer: Option<Arc<dyn LinkObserver>>,
        cancel: cmux_mobile_link::DialCancel,
    ) -> Result<Arc<LinkHandle>, CmuxMobileError> {
        connect_on(&self.0, request, observer, cancel).await
    }

    /// `prewarm` on this pool. Like every exported call it runs on the
    /// library's runtime, never the caller's: the sockets it opens and the
    /// tasks they spawn must outlive a caller's runtime (a test's ends with
    /// the test).
    pub async fn prewarm(
        &self,
        base_url: String,
        token: String,
        team_id: String,
        device_id: String,
    ) -> Vec<TimingMark> {
        let pool = Arc::clone(&self.0);
        on_runtime(async move { prewarm_on(&pool, base_url, token, team_id, device_id).await }).await
    }

    /// `network_changed` on this pool, on the library's runtime. It roams
    /// every live WireGuard session of the process, so the roam (its new
    /// UDP socket, its TURN allocation) must not run on a caller's runtime:
    /// a test's ends with the test, and a session another test still uses
    /// would be left on a socket whose reactor is gone (cmux#41791: a relay-only
    /// link stalled forever).
    pub async fn network_changed(
        &self,
        base_url: String,
        token: String,
        team_id: String,
        device_id: String,
    ) -> Vec<TimingMark> {
        let pool = Arc::clone(&self.0);
        on_runtime(async move { network_changed_on(&pool, base_url, token, team_id, device_id).await }).await
    }

    /// `reset_warm_state` on this pool.
    pub async fn reset(&self) {
        let pool = Arc::clone(&self.0);
        on_runtime(async move {
            pool.sockets.lock().await.clear();
            for (_, cache) in pool.ice.lock().unwrap_or_else(PoisonError::into_inner).iter() {
                cache.clear();
            }
        })
        .await;
    }
}

async fn prewarm_on(
    pool: &Warm,
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
) -> Vec<TimingMark> {
    let timeline = Timeline::new();
    let key = SocketKey { base_url: base_url.clone(), team_id, device_id, build_space: build_space() };
    let socket = async {
        if let Some(socket) = pool.reusable(&key, &timeline).await {
            if socket.client.probe(STALE_PROBE).await {
                timeline.mark("signaling_alive");
                return;
            }
            timeline.mark("signaling_stale");
            pool.evict(&socket).await;
        }
        if pool.pooled_or_open(&key, &token, &timeline).await.is_err() {
            timeline.mark("signaling_failed");
        }
    };
    tokio::join!(pool.ice_servers(&base_url, &token, &timeline), socket);
    timing_marks(&timeline)
}

async fn network_changed_on(
    pool: &Warm,
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
) -> Vec<TimingMark> {
    let roam = tokio::spawn(cmux_mobile_link::dial::wireguard::network_changed());
    let timeline = Timeline::new();
    let key = SocketKey { base_url, team_id, device_id, build_space: build_space() };
    // A changed path is proof that the old socket's is gone (its TCP connection is bound to the
    // old interface or route), as Chromium treats an IP address change for its TCP sockets
    // (`ERR_NETWORK_CHANGED`, no probe): a new socket opens at once, and every session moves onto
    // it (`open` rehomes them). Waiting first on the old socket was four of its round trips, half
    // of a roam's reconnect (ask-48f698fc26). The old one is kept only when no new one opens.
    let old = pool.pooled(&key).await;
    if pool.open(&key, &token, &timeline).await.is_err() {
        match old {
            Some(socket) if socket.client.probe(network_probe(socket.client.rtt())).await => {
                timeline.mark("alive");
                if cmux_mobile_link::dial::wireguard::rehome(&socket.client) > 0 {
                    timeline.mark("rehomed");
                }
            }
            Some(socket) => {
                timeline.mark("failed");
                pool.evict(&socket).await;
            }
            None => timeline.mark("failed"),
        }
    }
    let roamed = roam.await.unwrap_or_default();
    let mut marks = roamed.first().map(|(_, timeline)| timing_marks(timeline)).unwrap_or_default();
    marks.extend(
        timing_marks(&timeline)
            .into_iter()
            .map(|mark| TimingMark { name: format!("signaling:{}", mark.name), millis: mark.millis }),
    );
    marks
}

/// How long `GET /v1/ice` may take before a dial goes on with host candidates only.
const ICE_BUDGET: Duration = Duration::from_secs(8);
/// How long a reused socket may stay silent after a ping before the dial
/// gives up on it and opens a fresh one.
const STALE_PROBE: Duration = Duration::from_millis(2500);

impl Warm {
    fn ice_cache(&self, base_url: &str) -> Arc<IceCache> {
        let mut caches = self.ice.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, cache)) = caches.iter().find(|(url, _)| url == base_url) {
            return Arc::clone(cache);
        }
        let cache = Arc::new(IceCache::new());
        caches.push((base_url.to_owned(), Arc::clone(&cache)));
        cache
    }

    async fn ice_servers(&self, base_url: &str, token: &str, timeline: &Timeline) -> Vec<IceServer> {
        let api = ApiClient::with_http(base_url, token, self.http.clone()).with_build_space(build_space());
        let (servers, cached) = self.ice_cache(base_url).get(&api, ICE_BUDGET).await;
        timeline.mark(if cached { "ice_servers_cached" } else { "ice_servers_fetched" });
        servers
    }

    /// The pooled socket for `key` while open (no probe).
    async fn pooled(&self, key: &SocketKey) -> Option<Arc<WarmSocket>> {
        let pool = self.sockets.lock().await;
        pool.iter().rev().find(|s| s.key == *key && s.client.closed_reason().is_none()).cloned()
    }

    /// The pooled socket for `key` while it has heard from the service within one keepalive
    /// ([`SignalingClient::is_fresh`]). One that missed a pong (the phone slept, or the app was
    /// suspended past a keepalive) is dropped here instead of reused: a dial on it waited
    /// [`STALE_PROBE`] (2.5 s) for an answer a half-open socket never sends, and only then
    /// opened the socket it could have opened at once (ask-48f698fc26).
    async fn reusable(&self, key: &SocketKey, timeline: &Timeline) -> Option<Arc<WarmSocket>> {
        let socket = self.pooled(key).await?;
        if socket.client.is_fresh() {
            return Some(socket);
        }
        timeline.mark("signaling_quiet");
        self.evict(&socket).await;
        None
    }

    /// The pooled socket for `key` (true), else a new one (false), waiting
    /// for one already opening.
    async fn pooled_or_open(
        &self,
        key: &SocketKey,
        token: &str,
        timeline: &Timeline,
    ) -> Result<(Arc<WarmSocket>, bool), CmuxMobileError> {
        if let Some(socket) = self.reusable(key, timeline).await {
            return Ok((socket, true));
        }
        let _opening = self.opening.lock().await;
        if let Some(socket) = self.reusable(key, timeline).await {
            timeline.mark("signaling_joined");
            return Ok((socket, true));
        }
        Ok((self.open_locked(key, token, timeline).await?, false))
    }

    /// A new socket for `key`, now the pooled one.
    async fn open(
        &self,
        key: &SocketKey,
        token: &str,
        timeline: &Timeline,
    ) -> Result<Arc<WarmSocket>, CmuxMobileError> {
        let _opening = self.opening.lock().await;
        self.open_locked(key, token, timeline).await
    }

    async fn open_locked(
        &self,
        key: &SocketKey,
        token: &str,
        timeline: &Timeline,
    ) -> Result<Arc<WarmSocket>, CmuxMobileError> {
        let client = SignalingClient::connect_in(
            &key.base_url,
            token,
            &key.team_id,
            &key.device_id,
            key.build_space.as_ref(),
        )
        .await
        .map_err(CmuxMobileError::from)?;
        timeline.mark("signaling_open");
        let socket = Arc::new(WarmSocket { key: key.clone(), client });
        let mut pool = self.sockets.lock().await;
        pool.retain(|s| s.key != *key && s.client.closed_reason().is_none());
        pool.push(Arc::clone(&socket));
        if pool.len() > MAX_WARM_SOCKETS {
            pool.remove(0);
        }
        drop(pool);
        // The service keeps one socket per device: this one replaced any other, so
        // every live WireGuard session of this device (one per Mac) moves onto it
        // now. A dial to a second Mac that found the shared socket dead left the
        // first Mac's session on the dead one until the next network change.
        if cmux_mobile_link::dial::wireguard::rehome(&socket.client) > 0 {
            timeline.mark("rehomed");
        }
        Ok(socket)
    }

    /// Forget `socket` if it is the pooled one.
    async fn evict(&self, socket: &Arc<WarmSocket>) {
        self.sockets.lock().await.retain(|s| !Arc::ptr_eq(s, socket));
    }
}

/// Warm what the next `connect` to this service, team and device needs:
/// fetch the ICE servers (unless cached) and open the signaling socket
/// (or, when one is open, check that it still answers). Call at launch,
/// on foreground and after sign-in, before the user asks for a Mac. Never
/// fails: the dial redoes whatever could not be warmed. Returns the steps.
#[uniffi::export]
pub async fn prewarm(base_url: String, token: String, team_id: String, device_id: String) -> Vec<TimingMark> {
    WarmPool::shared().prewarm(base_url, token, team_id, device_id).await
}

/// The device's network is cellular now, or not (iOS `NWPathMonitor`,
/// `NWPath.usesInterfaceType(.cellular)`; every path update, the first one
/// too). Every WireGuard link in Auto (`ConnectOptions::ultra`) reads it
/// live: on cellular its repair data stays within its data bytes.
#[uniffi::export]
pub fn set_cellular_path(cellular: bool) {
    cmux_mobile_link::dial::wireguard::set_cellular_path(cellular);
}

/// This process's build space (`set_build_space`); nil: none (no header).
static BUILD_SPACE: Mutex<Option<BuildSpace>> = Mutex::new(None);

fn build_space() -> Option<BuildSpace> {
    BUILD_SPACE.lock().unwrap_or_else(PoisonError::into_inner).clone()
}

/// A dev build's cloud data space, `dev:<slug>` (Swift `CMUXBuildSpace`),
/// set once at launch by the app's composition root before any `connect`
/// or `prewarm`: every `GET /v1/ice` and signaling upgrade then carries
/// `x-cmux-build-space`. `None`, or a value that is not `dev:<slug>`, sends
/// no header (nightly, TestFlight and App Store builds never call it with a
/// value). A change takes effect for the next socket opened; a socket opened
/// in another space is not reused.
#[uniffi::export]
pub fn set_build_space(value: Option<String>) {
    let space = BuildSpace::parse_optional(value.as_deref());
    *BUILD_SPACE.lock().unwrap_or_else(PoisonError::into_inner) = space;
}

/// Settings → Transport → Align Keepalives (off by default): every
/// keepalive of the phone goes out on the same beats
/// (`cmux_mobile_link::keepalive`). Read by each dial and by the signaling
/// socket's next keepalive tick.
#[uniffi::export]
pub fn set_keepalive_alignment(on: bool) {
    cmux_mobile_link::keepalive::set_aligned(on);
}

/// Milliseconds from now until the next keepalive beat of `period_ms`, for
/// the app's own timers (presence, Cloud Chief, the link heartbeat), so
/// they share the Rust keepalives' instants.
#[uniffi::export]
pub fn keepalive_beat_delay_ms(period_ms: u64) -> u64 {
    let delay = cmux_mobile_link::keepalive::delay_to_beat(Duration::from_millis(period_ms.max(1)));
    u64::try_from(delay.as_millis()).unwrap_or(u64::MAX)
}

/// How long the old signaling socket may take to answer after a network
/// change when no new one could open (the old network's socket is usually
/// dead, and `bye` and new dials need a live one).
const NETWORK_PROBE: Duration = Duration::from_millis(1000);
/// The shortest wait for that answer: a few round trips of a fast network, plus scheduling.
const NETWORK_PROBE_FLOOR: Duration = Duration::from_millis(300);

/// How long to wait for the old socket after a network change: four of its measured round
/// trips (a live socket answers in one), between [`NETWORK_PROBE_FLOOR`] and [`NETWORK_PROBE`].
/// A flat 1 s was 90% of a roam's reconnect at an 80 ms round trip (ask-48f698fc26); a socket
/// that never timed a pong keeps the full second.
fn network_probe(rtt: Option<Duration>) -> Duration {
    rtt.map_or(NETWORK_PROBE, |rtt| (rtt * 4).clamp(NETWORK_PROBE_FLOOR, NETWORK_PROBE))
}

#[cfg(test)]
mod network_probe_tests {
    use super::*;

    #[test]
    fn the_wait_after_a_network_change_follows_the_sockets_round_trip() {
        assert_eq!(network_probe(None), NETWORK_PROBE);
        assert_eq!(network_probe(Some(Duration::from_millis(10))), NETWORK_PROBE_FLOOR);
        assert_eq!(network_probe(Some(Duration::from_millis(100))), Duration::from_millis(400));
        assert_eq!(network_probe(Some(Duration::from_secs(2))), NETWORK_PROBE);
    }
}

/// The device's network changed or came back (iOS `NWPathMonitor`): every
/// WireGuard link moves onto the new network at once without a redial, and
/// the signaling socket is checked (and replaced when dead) so signaling
/// works again. Returns the steps: the first link's roam marks, then the
/// signaling ones prefixed `signaling:`.
#[uniffi::export]
pub async fn network_changed(
    base_url: String,
    token: String,
    team_id: String,
    device_id: String,
) -> Vec<TimingMark> {
    WarmPool::shared().network_changed(base_url, token, team_id, device_id).await
}

/// Forget every warm socket and cached ICE server (sign-out, account switch).
#[uniffi::export]
pub async fn reset_warm_state() {
    WarmPool::shared().reset().await;
}

async fn dial(
    pool: &Arc<Warm>,
    request: &ConnectRequest,
    timeline: &Timeline,
    cancel: &cmux_mobile_link::DialCancel,
) -> Result<(cmux_mobile_link::Connected, Arc<WarmSocket>), CmuxMobileError> {
    for (name, value) in [
        ("base_url", &request.base_url),
        ("team_id", &request.team_id),
        ("device_id", &request.device_id),
        ("mac_device_id", &request.mac_device_id),
    ] {
        if value.trim().is_empty() {
            return Err(CmuxMobileError::InvalidArgument { message: format!("{name} is empty") });
        }
    }
    let key = SocketKey {
        base_url: request.base_url.clone(),
        team_id: request.team_id.clone(),
        device_id: request.device_id.clone(),
        build_space: build_space(),
    };
    // ICE servers and the signaling socket are independent: get both at once.
    let socket = async {
        let (socket, reused) = pool.pooled_or_open(&key, &request.token, timeline).await?;
        if reused {
            timeline.mark("signaling_reused");
        }
        Ok::<_, CmuxMobileError>((socket, reused))
    };
    let (ice_servers, socket) =
        tokio::join!(pool.ice_servers(&request.base_url, &request.token, timeline), socket);
    let (socket, reused) = socket?;
    let ice_servers = without_turn_if_asked(ice_servers);
    let options = DialOptions {
        ice_servers,
        // cmux's WebSocket relay, on the service the phone signs in and signals
        // through: the last way to the Mac (PROTOCOL.md "WebSocket relay").
        // CMUX_MOBILE_DEV_NO_RELAY=1 (simulator) dials without it.
        relay: std::env::var_os("CMUX_MOBILE_DEV_NO_RELAY").is_none().then(|| {
            cmux_mobile_link::dial::relay::RelayEndpoint::with_token(
                request.base_url.clone(),
                build_space(),
                request.device_id.clone(),
                request.token.clone(),
            )
        }),
        // Debug "Relay via cmux (HTTPS) only" (simulator:
        // SIMCTL_CHILD_CMUX_MOBILE_DEV_FORCE_RELAY=1).
        force_relay: request.force_relay || std::env::var_os("CMUX_MOBILE_DEV_FORCE_RELAY").is_some(),
        include_loopback: request.include_loopback,
        // The rig's relay-only and UDP-blocked runs (simulator:
        // SIMCTL_CHILD_CMUX_MOBILE_DEV_RELAY_ONLY=1, a phone on another network).
        relay_only: request.relay_only || std::env::var_os("CMUX_MOBILE_DEV_RELAY_ONLY").is_some(),
        // The rig's UDP-blocked runs (simulator:
        // SIMCTL_CHILD_CMUX_MOBILE_DEV_BLOCK_UDP=1) without touching app settings.
        // A proxy-only network blocks UDP too.
        block_udp: request.block_udp
            || std::env::var_os("CMUX_MOBILE_DEV_BLOCK_UDP").is_some()
            || proxy_only(request),
        // The corporate network simulations (PROTOCOL.md "Corporate networks";
        // simulator: SIMCTL_CHILD_CMUX_MOBILE_DEV_DROP_WIREGUARD=1,
        // SIMCTL_CHILD_CMUX_MOBILE_DEV_PROXY_ONLY=1, and
        // SIMCTL_CHILD_CMUX_MOBILE_DEV_PROXY=http://host:port for the proxy).
        drop_wireguard_udp: request.drop_wireguard
            || std::env::var_os("CMUX_MOBILE_DEV_DROP_WIREGUARD").is_some(),
        egress: cmux_mobile_link::egress::Egress { require_proxy: proxy_only(request), ..Default::default() },
        video_lane: request.video_lane,
        webrtc_media: request.webrtc_media,
        ultra: request.ultra,
        // Read once, so the tunnel and its link agree (`dial_on`).
        aligned_keepalives: cmux_mobile_link::keepalive::aligned(),
        timeline: timeline.clone(),
        cancel: cancel.clone(),
        ..DialOptions::default()
    };
    let attempt = dial_on(&socket, request, &options, reused).await;
    match attempt {
        Ok(connected) => Ok((connected, socket)),
        Err(Attempt::Stale) => {
            // The reused socket stopped answering (a phone that slept, a NAT
            // that forgot it): redial on a fresh one, once.
            timeline.mark("signaling_stale");
            pool.evict(&socket).await;
            let socket = pool.open(&key, &request.token, timeline).await?;
            match dial_on(&socket, request, &options, false).await {
                Ok(connected) => Ok((connected, socket)),
                Err(Attempt::Stale) => unreachable!("only a reused socket is probed"),
                Err(Attempt::Failed(error)) => Err(fail(pool, &socket, error).await),
            }
        }
        Err(Attempt::Failed(error)) => Err(fail(pool, &socket, error).await),
    }
}

/// The debug "Proxy only" network, from the app or the rig's environment.
fn proxy_only(request: &ConnectRequest) -> bool {
    request.proxy_only || std::env::var_os("CMUX_MOBILE_DEV_PROXY_ONLY").is_some()
}

/// Measurement support (simulator: SIMCTL_CHILD_CMUX_MOBILE_DEV_NO_TURN=1): no
/// TURN server, so WireGuard has only direct paths (and a relay-only or
/// UDP-blocked dial fails at once: there is no backend relay).
fn without_turn_if_asked(mut ice_servers: Vec<IceServer>) -> Vec<IceServer> {
    if std::env::var_os("CMUX_MOBILE_DEV_NO_TURN").is_some() {
        for server in &mut ice_servers {
            server.urls.retain(|url| !url.starts_with("turn:") && !url.starts_with("turns:"));
        }
        ice_servers.retain(|server| !server.urls.is_empty());
    }
    ice_servers
}

enum Attempt {
    Stale,
    Failed(DialError),
}

/// A failed dial on a socket the backend dropped evicts it, so the retry
/// opens a new one.
async fn fail(pool: &Warm, socket: &Arc<WarmSocket>, error: DialError) -> CmuxMobileError {
    if socket.client.closed_reason().is_some() || matches!(error, DialError::Signaling(_)) {
        pool.evict(socket).await;
    }
    error.into()
}

/// Dial on `socket`. A reused socket is probed while the dial runs: when it
/// does not answer within `STALE_PROBE`, the dial is abandoned as stale
/// instead of waiting out its whole timeout.
async fn dial_on(
    socket: &Arc<WarmSocket>,
    request: &ConnectRequest,
    options: &DialOptions,
    probe: bool,
) -> Result<cmux_mobile_link::Connected, Attempt> {
    let dial = cmux_mobile_link::dial::connect(
        &socket.client,
        &request.mac_device_id,
        request.transport.into(),
        options,
        if options.aligned_keepalives { LinkConfig::aligned() } else { LinkConfig::default() },
    );
    if !probe {
        return dial.await.map_err(Attempt::Failed);
    }
    tokio::pin!(dial);
    tokio::select! {
        result = &mut dial => result.map_err(Attempt::Failed),
        false = socket.client.probe(STALE_PROBE) => {
            // The probe failing may race a dial that just succeeded.
            match tokio::time::timeout(Duration::from_millis(1), &mut dial).await {
                Ok(result) => result.map_err(Attempt::Failed),
                Err(_) => Err(Attempt::Stale),
            }
        }
    }
}
