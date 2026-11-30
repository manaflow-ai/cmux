//! A remote acpmux daemon we're an ACP client of. Reconnects forever, jittered backoff;
//! slow is `degraded`, lost is `reconnecting` (`peer_link.rs`).

use crate::no_panic::LockExt;
use crate::peer_link::{
    Backoff, Heard, Link, LinkTimings, PeerState, SilenceBudget, SleepWatch, WAKE_PROBE,
    write_within,
};
use crate::rpc::{Message, RpcError, method};
use cmux_json::JsonSet as _;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio::sync::{Mutex, Notify, mpsc, oneshot};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

#[path = "peer_carried.rs"]
mod carried;
#[path = "peer_carriers.rs"]
mod carriers;
#[path = "peer_dual.rs"]
mod dual;
#[cfg(test)]
#[path = "peer_dual_tests.rs"]
mod dual_tests;
pub(crate) use carriers::paired_install;
#[path = "peer_carrier.rs"]
mod carrier;
pub use dual::DualStats;
#[path = "peer_dialer.rs"]
mod dialer;
#[path = "peer_features.rs"]
mod features;
pub use features::{PEER_FEATURES, PeerFeature, gating as features_gating};
#[path = "peer_health.rs"]
pub(crate) mod health;
#[path = "peer_overlay.rs"]
pub(crate) mod overlay;
#[path = "peer_tailnet.rs"]
mod tailnet_path;
#[path = "peer_wg_learn.rs"]
pub(crate) mod wg_learn;

#[path = "peer_demand.rs"]
mod demand;
#[cfg(feature = "hub-carrier")]
#[path = "peer_hub.rs"]
mod hub_path;
#[path = "peer_network.rs"]
pub(crate) mod network;
#[path = "peer_ssh.rs"]
mod ssh_errors;
#[path = "peer_tokens.rs"]
mod tokens;
#[path = "peer_wanted.rs"]
mod wanted;
pub use demand::DIAL_AT_START_ENV;
pub(crate) use demand::{lazily, saved};
use wanted::BackoffWait;
pub use wanted::{WAKE_ENV, WakeHook};
#[path = "peer_controls.rs"]
mod controls;
#[path = "peer_list_read.rs"]
mod list_read;
#[path = "peer_runtime.rs"]
mod runtime;
#[path = "peer_runtime_io.rs"]
mod runtime_io;
#[path = "peer_runtime_requests.rs"]
pub(crate) mod runtime_requests;
pub(crate) use runtime_io::{
    ATTACH_RETRY_AFTER, attach_failure_class, lends_over, page_max_seq, refuses_attach, replayable,
};

#[cfg(test)]
#[path = "peer_features_tests.rs"]
mod features_tests;
#[cfg(test)]
#[path = "peer_state_tests.rs"]
mod state_tests;

#[cfg(test)]
#[path = "peer_prompt_tests.rs"]
mod prompt_tests;

#[cfg(test)]
#[path = "peer_restart_tests.rs"]
mod restart_tests;

#[cfg(test)]
#[path = "peer_handshake_tests.rs"]
mod handshake_tests;
#[cfg(test)]
#[path = "peer_hub_behind_tests.rs"]
mod hub_behind_tests;
#[cfg(test)]
#[path = "peer_link_quality_tests.rs"]
mod link_quality_tests;
#[path = "peer_liveness.rs"]
pub mod liveness;
#[cfg(test)]
#[path = "peer_liveness_tests.rs"]
mod liveness_tests;
#[cfg(test)]
#[path = "peer_abi_range_tests.rs"]
mod peer_abi_range_tests;
#[cfg(test)]
#[path = "peer_pipeline_tests.rs"]
mod pipeline_tests;
#[cfg(test)]
#[path = "peer_quiet_ping_tests.rs"]
mod quiet_ping_tests;

/// Source of `Peer::generation`.
static NEXT_GENERATION: AtomicU64 = AtomicU64::new(1);

/// The remote's state root, a macro for `concat!`; intentionally machine-wide.
macro_rules! remote_root {
    () => {
        "~/.acpmux"
    };
}

/// The remote daemon config path read over SSH.
const REMOTE_ACPMUX_CONFIG_PATH: &str = concat!(remote_root!(), "/config.json");

/// Older peers can't refill signed-out state.
pub(crate) fn generation_boundary() -> u64 {
    NEXT_GENERATION.load(Ordering::SeqCst)
}

/// A peer's mirrored rows: a bidirectional pair importing them grows a hop prefix per update.
fn is_mirrored_session(summary: &Value) -> bool {
    summary.get("peer").and_then(Value::as_str).is_some()
}

/// Peer link `clientInfo.name`: gets no presence (`server/view.rs`).
pub const CLIENT_NAME: &str = "acpmux-peer";

/// Link-only notice: a chat reattached without history lost the gap; the hub sends its
/// clients `_acpmux/lagged {sessionIds}` (`hub/peers.rs`).
pub const REATTACHED_NOTICE: &str = "_acpmux/peer_reattached";

/// History-less `_acpmux/attach` of `id`, byte-bounded like `bound_page`: old peers took
/// `limit: 0` as unlimited; a 32.8 MB frame reset a 29-chat link (2026-10-21).
pub fn hidden_attach(id: &str) -> Value {
    json!({"sessionId": id, "limit": 0, "visible": false, "maxBytes": crate::hub::page_bytes(&json!({}))})
}

/// Resumes after the last delivered event, page-bounded; later reconnects fetch `hasMore` rest.
pub fn hidden_attach_after(id: &str, after: u64) -> Value {
    json!({
        "sessionId": id,
        "afterSeq": after,
        "limit": 2000,
        "visible": false,
        "eventStream": true,
        "maxBytes": crate::hub::page_bytes(&json!({})),
    })
}

/// Tagged with peer name and generation so stale notices drop.
#[derive(Debug)]
pub enum PeerNotice {
    /// Before this link reads any presence snapshots or attach replies.
    PresenceReset {
        link: u64,
    },
    Connected,
    /// Whole list sent: before `Connected`, or after far restart/path switch
    /// (`Peer::lists_after_ready`).
    Listed,
    Disconnected(String),
    /// Closed unused (`LinkEnd::Idle`): rows last-known, no outage.
    Idle,
    /// WebSocket Close 1012: rows stay usable.
    Restarting,
    /// Watch list or one `session_changed`, as per-row compact JSON.
    Sessions(Vec<Arc<str>>),
    /// A whole list waiting in this peer instance’s outbox slot.
    WaitingList(u64),
    /// Changes since the link's cursor (`hub/row_log.rs`): changed rows' text, gone peer ids.
    SessionsPatch {
        rows: Vec<Arc<str>>,
        gone: Vec<String>,
    },
    SessionChanged {
        session: Value,
        kind: String,
        seq: u64,
    },
    Notification {
        method: String,
        params: Value,
        /// The link it came on (`Peer::link_epoch` when it was read).
        link: u64,
    },
}

impl PeerNotice {
    /// `gauges.peerNotices.kinds` label: variant, kind or method.
    pub(crate) fn label(&self) -> String {
        match self {
            Self::SessionChanged { kind, .. } => format!("changed:{kind}"),
            Self::Notification { method, .. } => format!("note:{method}"),
            Self::SessionsPatch { .. } => "patch".into(),
            Self::Sessions(_) => "list".into(),
            other => {
                format!("{other:?}").split(['(', ' ', '{']).next().unwrap_or("other").to_owned()
            }
        }
    }

    /// Row-text bytes of a list or patch.
    pub(crate) fn list_bytes(&self) -> Option<u64> {
        let (Self::Sessions(rows) | Self::SessionsPatch { rows, .. }) = self else { return None };
        Some(rows.iter().map(|row| row.len() as u64).sum())
    }
}

#[cfg(any(test, feature = "test-support"))]
impl PeerNotice {
    /// A list of `rows`, each sent as its text, as a link sends it.
    pub(crate) fn sessions_from_values(rows: Vec<Value>) -> Self {
        Self::Sessions(rows.iter().map(row_text).collect())
    }
}

/// The rows of a list as a test reads them.
#[cfg(test)]
pub(crate) fn parse_rows(rows: &[Arc<str>]) -> Vec<Value> {
    rows.iter().map(|row| serde_json::from_str(row).unwrap_or(Value::Null)).collect()
}

#[cfg(test)]
impl Peer {
    /// Test: acts as a pre-early-request listener, as after `early_refused`.
    #[cfg(test)]
    pub(crate) fn refuse_early(&self) {
        self.early_refused.store(true, Ordering::SeqCst);
    }

    /// Test far daemon: answers queued requests with `result` until `m`, returning its line;
    /// no `serve`.
    pub(crate) async fn answer_until_for_tests(&self, m: &str, result: Value) -> Value {
        let mut out = self.out_rx.lock().await;
        let Some(out) = out.as_mut() else { return Value::Null };
        // Closed queue gives Null, never a match.
        while let Some(frame) = out.recv().await {
            let line: Value = serde_json::from_str(&frame.line).unwrap_or(Value::Null);
            if let Some(key) = frame.key
                && let Some(reply) = self.pending.lock().await.remove(&key)
            {
                let _ = reply.send(Ok(result.clone()));
            }
            if line.get("method").and_then(Value::as_str) == Some(m) {
                return line;
            }
        }
        Value::Null
    }

    /// Opens the link as `run` does at handshake: requests queue for `answer_until_for_tests`.
    pub(crate) fn open_link_for_tests(&self) {
        self.open.store(true, Ordering::SeqCst);
    }

    /// Unread queued requests `m`.
    pub(crate) async fn queued_for_tests(&self, m: &str) -> usize {
        let mut out = self.out_rx.lock().await;
        let Some(out) = out.as_mut() else { return 0 };
        let mut count = 0;
        while let Ok(frame) = out.try_recv() {
            let line: Value = serde_json::from_str(&frame.line).unwrap_or(Value::Null);
            count += usize::from(line.get("method").and_then(Value::as_str) == Some(m));
        }
        count
    }
}

/// A row as a list carries it: its compact JSON.
fn row_text(row: &Value) -> Arc<str> {
    Arc::from(serde_json::to_string(row).unwrap_or_default())
}

/// Which list a request's reply is, for the reader (`Peer::watch_key`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ListKey {
    /// No list: the caller takes the reply.
    None,
    /// The handshake's watch list, or a page of it.
    Watch,
    /// Watch pipelined with `initialize`.
    Pipelined,
}

/// Listed in `initialize` when its connection state applies before the next request: a
/// link may pipeline `_acpmux/watch`, a round trip less per reconnect.
pub const HANDSHAKE_PIPELINE_FEATURE: &str = "handshakePipeline";

/// Deliberate ends don't advance backoff.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LinkEnd {
    Stopped,
    Restarting,
    /// Path move (`peer_carriers.rs`): no outage; reconnect now, chats resume.
    Switching,
    /// Unused past `peer_demand::IDLE_CLOSE_AFTER`: no outage, no failure.
    Idle,
}

pub struct Peer {
    /// Own tasks (GitHub, attach retries): `stop` cancels, `Peer::close_tasks` joins.
    scope: cmux_scope::Scope,
    pub name: String,
    /// Unique per instance, even same-name.
    pub generation: u64,
    /// Fixed pre-publish; leased: rows unsaved.
    pub(crate) leased: bool,
    pub url: String,
    token: Option<String>,
    /// The peer's peer token (`server/peer_auth.rs`), sent with `token`.
    peer_token: Option<String>,
    /// `ssh://` carrier (`peer_ssh_channel.rs`).
    tunnel: Mutex<Option<wanted::Tunnel>>,
    /// Test transport, per instance not name.
    #[cfg(test)]
    ssh_mux_override: std::sync::OnceLock<wanted::SshMux>,
    wireguard: StdMutex<Option<(Arc<crate::wireguard::Transport>, std::net::SocketAddr)>>,
    /// Hub carrier, config's hub `daemonId` (`peer_hub.rs`).
    #[cfg(feature = "hub-carrier")]
    hub_carrier: std::sync::OnceLock<(crate::hub_carrier::HubCarrierSlot, Option<String>)>,
    /// The paired install the cmux link dials for this peer (`peer_carriers.rs`).
    link_host: std::sync::OnceLock<String>,
    /// Config names a route: no overlay path (`peer_overlay.rs`).
    explicit_route: AtomicBool,
    /// WireGuard for runtime route finds (`peer_wg_learn.rs`), and whether one runs.
    wg_learner: std::sync::OnceLock<Arc<crate::wireguard::Transport>>,
    wg_learning: AtomicBool,
    /// The opt-in tailnet path (`peer_tailnet.rs`).
    tailnet: StdMutex<tailnet_path::State>,
    /// Preset link socket (tests); else per dial.
    link_socket: std::sync::OnceLock<std::path::PathBuf>,
    /// Lazy paths and carrier (`peer_paths.rs`).
    paths: StdMutex<Option<crate::peer_paths::Paths>>,
    /// The path the live link runs on, while it is open.
    serving: StdMutex<Option<crate::peer_paths::Via>>,
    /// Path changed; link moves when quiet.
    switch_wanted: AtomicBool,
    /// The probes of this peer's other paths run (`Peer::start_probes`).
    probing: AtomicBool,
    /// Peer's requests still being answered.
    answering: carriers::Answering,
    /// The hub's last-known-good book (`peer_last_good.rs`).
    last_good: std::sync::OnceLock<Arc<crate::peer_last_good::LastGood>>,
    /// Probe copying frames while in doubt (`peer_dual.rs`).
    shadow: StdMutex<Option<dual::Shadow>>,
    /// Seq-deduped dual chats (`Peer::merge_event`).
    dual_sessions: StdMutex<HashSet<String>>,
    /// The one merger both paths' chat events go through (`peer_dual.rs`).
    dual_merge: Mutex<dual::Merger>,
    /// Path presented the peer token at last open; only those dual-send (`Peer::dual_wanted`).
    token_paths: StdMutex<HashMap<crate::peer_paths::Via, bool>>,
    /// Replaying chats and counts (`Peer::replay_start`); under `dual_merge`.
    replaying: StdMutex<HashMap<String, u32>>,
    /// Links per unanswered request and send epoch (`peer_carried.rs`): cancel targets,
    /// resends on switch (`session/load`, attach), shadow copies.
    carried: Arc<StdMutex<carried::Carriers>>,
    /// Path switch: resend bound requests.
    switched: AtomicBool,
    /// This peer's own part of each dual id, and the frames copied so far.
    dual_nonce: String,
    dual_frames: AtomicU64,
    dual_stats: dual::DualStats,
    /// Frames tagged with admit epoch: stale ones `serve` drops, `fail_link_requests` fails.
    out: mpsc::Sender<Outbound>,
    out_rx: Mutex<Option<mpsc::Receiver<Outbound>>>,
    next_id: AtomicI64,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value, RpcError>>>>>,
    /// Keys `serve` wrote: on drop only they may have run; others fail unsent.
    on_wire: OnWire,
    /// Cancelled once sent (`request_cancel.rs`): late answers dropped, logged.
    cancelled: Arc<StdMutex<crate::request_cancel::Cancelled>>,
    /// Outlive links; reconnect reads outcomes.
    prompts: Arc<StdMutex<HashMap<String, PendingPrompt>>>,
    /// Handshake done (`initialize` answered, first list in); false once the link drops.
    pub connected: AtomicBool,
    /// Hub applied this link's list (`Listed`); before, a no-session answer isn't final
    /// (`Hub::no_session_is_final`). False from `Disconnected` till then.
    pub rows_ready: AtomicBool,
    /// Skipped a superseded list: patches can't baseline until the replacement.
    pub(crate) list_baseline_missing: AtomicBool,
    /// Epoch+1 of the last `Listed` link, 0 if none ([`Self::rows_current`]).
    rows_link: AtomicU64,
    /// Links with `Listed` pending, oldest first; the hub pops one per `Listed`.
    listed_links: StdMutex<std::collections::VecDeque<u64>>,
    /// Socket open; until `connected` only handshake requests go out.
    open: AtomicBool,
    pub last_error: StdMutex<Option<String>>,
    /// The carrier, a token refusal and when the state began (`peer_carrier.rs`).
    facts: StdMutex<carrier::LinkFacts>,
    /// Version and build the peer reported at handshake.
    pub remote_version: StdMutex<Option<(String, String)>>,
    /// Build last read in row pages (`Peer::watch_row_pages`): page it at once, skipping two
    /// refused whole lists (10-15 s each).
    row_pages_for: StdMutex<Option<String>>,
    /// Initialize reply's origin: `peer` (token taken) or `remote` (Web).
    served_as: StdMutex<Option<String>>,
    /// Claimed `personInstance`: sole run pending prompts carry (`hub/person.rs` (c)).
    person_instance: StdMutex<Option<String>>,
    /// Whether the peer advertised the folder-trust gate in initialize.
    trust_gate: AtomicBool,
    /// `vmBoundary` opt-out (`hub/vm_boundary.rs`): forwarded `session/new` carry it.
    vm_boundary: AtomicBool,
    /// `PeerConfig` `group`: `own`/`agent`.
    group_override: StdMutex<Option<String>>,
    /// Shared `peerWake`, swapped on reload; `Peer::wake` runs it once per window.
    wake_hook: std::sync::OnceLock<WakeHook>,
    /// Lends GitHub login (`githubBroker`, `github_broker.rs`); slots by name (`owner_slots`)
    /// are shared across reconnects.
    github_broker: AtomicBool,
    github_slots: Arc<crate::github_broker::OwnerSlots>,
    /// Link (`link_epoch`+1, 0 none) served as peer: GitHub actions run only there.
    github_link: AtomicU64,
    /// Link uses legacy `_acpmux/watch`; controls stay state-only until cut E clears it.
    watch_active: AtomicBool,
    controls: StdMutex<Option<controls::Open>>,
    /// Wakes GitHub actions to stop when lending ends (off, link end, stop).
    github_revoked: tokio::sync::Notify,
    /// Lent cmux sign-in for App tokens sans `gh` login (`github_app_token.rs`).
    github_app: std::sync::OnceLock<Arc<crate::github_app_token::AppLease>>,
    /// Whether the peer takes `_acpmux/file_put` (`hub/file_uploads.rs`).
    file_put: AtomicBool,
    /// It lists `filePutChunks` (`hub/file_uploads.rs`).
    file_put_chunks: AtomicBool,
    /// Media reads served (`hub/media_read.rs`).
    media_read: AtomicBool,
    /// Bumped per link end and `stop`: media handles die (`server/media_forward.rs`).
    link_epoch: Arc<AtomicU64>,
    /// Serves `_acpmux/subagent_transcript`.
    subagent_transcript: AtomicBool,
    /// Whether the peer serves `_acpmux/native_history` (`hub/native_history.rs`).
    native_history: AtomicBool,
    /// The peer lists `sessionAuth` (`hub/session_auth.rs`).
    session_auth: AtomicBool,
    /// The features the peer listed at its last handshake (`lists`).
    features: StdMutex<Vec<String>>,
    /// The mirror of the peer's list stream into the index (`peer_dialer.rs`).
    mirror: dialer::MirrorLink,
    /// Epoch+1 of the link listing `sessionResume`; 0 if the last didn't.
    session_resume_link: AtomicU64,
    /// `session-messages-v1`: acks name messages.
    session_messages: AtomicBool,
    /// `agent-channels-v1` byte channels.
    agent_channels: AtomicBool,
    /// The peer lists `personStop` (`server/requests/person_stop.rs`).
    pub(crate) person_stop: AtomicBool,
    /// Token withheld: non-loopback `ws://` (`carries_peer_token`).
    withheld: AtomicBool,
    /// The peer token this connection presented (`stale_token`).
    presented: StdMutex<Option<String>>,
    /// Last ssh-read tokens (`peer_tokens.rs`).
    read_tokens: tokens::TokenCache,
    /// Once linked, reads precede the tunnel.
    linked_once: AtomicBool,
    /// Whole list published, and links since ended only by far restart or path switch.
    whole_list: AtomicBool,
    /// Banner timeout since last ready: slow host, long deadline (`ssh_connect_secs`).
    slow_banner: AtomicBool,
    /// Last ssh login refused (key, password, host key): retries wait minutes
    /// (`Backoff::login_refused`); nothing cuts the wait.
    login_refused: AtomicBool,
    /// Host key refused: short bounded backoff (`Backoff::host_key_refused`), no login tried.
    host_key_refused: AtomicBool,
    /// Remote `listener.json` address, the tunnel target for an `ssh://` peer with no port
    /// (`tunnel_target`); None: [`SSH_PEER_PORT`].
    remote_listen: StdMutex<Option<SocketAddr>>,
    /// Last attempt ran past a `LinkTimings` deadline (`DIAL_TIMED_OUT` or handshake); typed
    /// for `Peer::link_end_class`.
    link_timed_out: AtomicBool,
    /// Socket open until `stale_token` clears: refuse callers' traffic so none rides a doomed link.
    admitting: AtomicBool,
    /// Streamed chats and latest mark ticket; renewal survives a refused attach (`attach_hidden`).
    attached: StdMutex<HashMap<String, u64>>,
    marks: AtomicU64,
    /// Per chat, the highest seq clients got: reconnects resume after it, not `limit: 0` (which
    /// loses the gap). Marked chats without one reattach without history.
    cursors: StdMutex<HashMap<String, u64>>,
    /// Chats a page baselined ([`Self::note_baseline`]): a 0 cursor counts (empty chat, as new
    /// Cloud chats), so they replay.
    baselined: StdMutex<HashSet<String>>,
    /// Chats retrying attach on this link ([`Self::retry_attach`]), one loop each.
    attach_retries: StdMutex<HashSet<String>>,
    /// Highest live sequence seen mid-replay. No payload kept: the next page refetches it, bounding memory.
    replay_highwater: StdMutex<HashMap<String, u64>>,
    /// Per replayed chat, its replay's last sequence; live frames at or below it are repeats.
    /// Cleared by a newer live frame or the chat's next request (`session/load` resends).
    replay_tail: StdMutex<HashMap<String, u64>>,
    notices: crate::peer_notice_outbox::NoticeOutbox,
    stop: AtomicBool,
    /// Retry now, even with a parked cache.
    retry_immediately: AtomicBool,
    /// Wakes `serve` so `stop` closes the live connection.
    stop_signal: Notify,
    /// Broadcasts explicit stop/replacement to callers waiting for a reconnect.
    stop_changed: tokio::sync::watch::Sender<bool>,
    /// Network changes (`peer_network.rs`): `run` reprobes or ends backoff. Peer-lifetime,
    /// so mid-dial changes land.
    network: StdMutex<tokio::sync::watch::Receiver<u64>>,
    /// Client waits: reconnect fast.
    wanted: wanted::Wanted,
    /// Connects settled and applied by the hub; await to see the next.
    settled: tokio::sync::watch::Sender<u64>,
    /// Connected, degraded or reconnecting, and since when (`peer_link.rs`).
    link: StdMutex<Link>,
    /// `state()` sink (`report_states`).
    states: StdMutex<Option<Arc<crate::peer_states::PeerStates>>>,
    timings: LinkTimings,
    /// Silence budget (longer if slow), built from `timings` lazily for tests.
    silence: StdMutex<Option<SilenceBudget>>,
    /// Ping quality for `_acpmux/peers` (`peer_link_quality.rs`); kept across links.
    quality: StdMutex<crate::peer_link_quality::LinkQuality>,
    /// Link dialed during silence (`Peer::serve_heard`); next connect uses it.
    replacement: StdMutex<Option<(crate::peer_paths::Via, carriers::Opened)>>,
    /// When the hub last saved this peer's sessions (`hub/peer_cache.rs`).
    pub(crate) cache_saved_at: AtomicU64,
    /// Saved outage Connected must clear.
    pub(crate) cache_saved_outage: AtomicBool,
    /// At most one non-final cache writer may be queued for this peer.
    pub(crate) cache_write_pending: AtomicBool,
    /// Notice seq; dirty while > flushed.
    pub(crate) cache_dirty_seq: AtomicU64,
    /// The notice sequence included in the most recent successful cache write.
    pub(crate) cache_flushed_seq: AtomicU64,
    /// Version of this peer's remote rows, bumped by every row mutation or purge.
    pub(crate) remote_rows_epoch: AtomicU64,
    /// Purges fenced from in-flight lists; the next swapped list clears them.
    pub(crate) remote_purge_fences: StdMutex<HashSet<String>>,
    /// Outage outlived grace; rows unreachable (`hub/peer_grace.rs`). Per instance.
    pub(crate) outage_ended: AtomicBool,
    /// Sessions purged before the list.
    pub(crate) purge_tombstones: crate::hub::purge_tombstones::PurgeTombstones,
    /// The peer's last `_acpmux/host_health` and when it came (`peer_health.rs`).
    health: StdMutex<Option<(u64, Value)>>,
    /// An ask for it is out.
    health_asking: AtomicBool,
    /// Handshake watch or page key (`watch_request_on`). The reader publishes its list before
    /// reading on, so `session_changed` never precedes it; pages publish once, whole.
    watch_key: StdMutex<Option<String>>,
    /// Key of a watch sent with `initialize` (`Peer::pipelined_watch`): the reader holds its
    /// frames until the handshake keeps or drops it.
    pipelined_key: StdMutex<Option<String>>,
    /// `early_initialize`: reused by the handshake. Once a listener refuses it, never again.
    early_refused: AtomicBool,
    early_init: StdMutex<Option<(i64, oneshot::Receiver<Result<Value, RpcError>>)>>,
    /// Peer has [`HANDSHAKE_PIPELINE_FEATURE`]; survives links.
    pipelines: AtomicBool,
    /// Cursor follow (`hub/row_log.rs` `CAPABILITY`) and the hub's list position (`listEpoch`,
    /// `listSeq`): next link asks only what changed.
    list_follow: AtomicBool,
    list_cursor: StdMutex<Option<(String, u64)>>,
    /// Cursor's list had tools; follow likewise.
    cursor_tools: AtomicBool,
    /// Link's received frame and JSON bytes (`frame_compress.rs`).
    received: ReceivedBytes,
    /// Read progress (`Heard::read`): forwarded reads wait while bytes flow.
    link_read: StdMutex<cmux_deadline::Progress>,
}

/// What a link received: frame bytes and JSON text bytes, from its open.
#[derive(Debug, Default)]
pub struct ReceivedBytes {
    frames: AtomicU64,
    text: AtomicU64,
    /// Of `text`: replay pages' records (`replay_chat`), and their count.
    replay: AtomicU64,
    replay_events: AtomicU64,
    /// Live records dropped mid-replay (resent), and their count.
    gated: AtomicU64,
    gated_events: AtomicU64,
    /// (bytes, messages) per method, `reply` or `list` (v2): what a slow resume carried.
    kinds: StdMutex<std::collections::BTreeMap<String, (u64, u64)>>,
}

impl ReceivedBytes {
    fn reset(&self) {
        for n in [
            &self.frames,
            &self.text,
            &self.replay,
            &self.replay_events,
            &self.gated,
            &self.gated_events,
        ] {
            n.store(0, Ordering::SeqCst);
        }
        self.kinds.lock_or_recover().clear();
    }

    pub(crate) fn add_kind(&self, kind: &str, text: usize) {
        let mut kinds = self.kinds.lock_or_recover();
        let row = match kinds.get_mut(kind) {
            Some(row) => row,
            None => kinds.entry(kind.to_owned()).or_default(),
        };
        row.0 = row.0.saturating_add(u64::try_from(text).unwrap_or(u64::MAX));
        row.1 += 1;
    }

    /// `patch`'s bytes by field path, three levels deep, as kinds `patch:a.b.c`.
    pub(crate) fn add_patch_fields(&self, patch: &serde_json::Value) {
        fn walk(r: &ReceivedBytes, v: &serde_json::Value, path: &str, depth: usize) {
            let serde_json::Value::Object(o) = v else { return };
            for (k, child) in o {
                let at = if path.is_empty() { format!("patch:{k}") } else { format!("{path}.{k}") };
                r.add_kind(&at, serde_json::to_string(child).map_or(0, |s| s.len()));
                if depth < 3 {
                    walk(r, child, &at, depth + 1);
                }
            }
        }
        walk(self, patch, "", 1);
    }

    pub(crate) fn add_replay(&self, text: usize) {
        self.replay.fetch_add(u64::try_from(text).unwrap_or(u64::MAX), Ordering::SeqCst);
        self.replay_events.fetch_add(1, Ordering::SeqCst);
    }

    pub(crate) fn add_gated(&self, text: usize) {
        self.gated.fetch_add(u64::try_from(text).unwrap_or(u64::MAX), Ordering::SeqCst);
        self.gated_events.fetch_add(1, Ordering::SeqCst);
    }

    /// Where this link's received bytes went, for the peer's summary.
    pub fn split(&self) -> serde_json::Value {
        let r = |n: &AtomicU64| n.load(Ordering::SeqCst);
        serde_json::json!({
            "frames": r(&self.frames), "text": r(&self.text),
            "replay": r(&self.replay), "replayEvents": r(&self.replay_events),
            "gatedLive": r(&self.gated), "gatedLiveEvents": r(&self.gated_events),
            "kinds": self.kinds.lock_or_recover().iter()
                .map(|(k, (b, n))| (k.clone(), serde_json::json!({"bytes": b, "count": n})))
                .collect::<serde_json::Map<_, _>>(),
        })
    }

    fn add(&self, frame: usize, text: usize) {
        let n = |b: usize| u64::try_from(b).unwrap_or(u64::MAX);
        self.frames.fetch_add(n(frame), Ordering::SeqCst);
        self.text.fetch_add(n(text), Ordering::SeqCst);
    }

    /// (frame bytes, text bytes) since the link opened.
    pub fn read(&self) -> (u64, u64) {
        (self.frames.load(Ordering::SeqCst), self.text.load(Ordering::SeqCst))
    }
}

impl Peer {
    /// Forces a whole-list read: a follow can't restore omitted closed rows (`hub/peer_closed_bound.rs`).
    pub(crate) fn forget_list_cursor(&self) {
        *self.list_cursor.lock_or_recover() = None;
    }

    #[cfg(test)]
    pub(crate) fn set_list_cursor_for_test(&self, cursor: Option<(String, u64)>) {
        *self.list_cursor.lock_or_recover() = cursor;
    }

    #[cfg(test)]
    pub(crate) fn list_cursor_for_test(&self) -> Option<(String, u64)> {
        self.list_cursor.lock_or_recover().clone()
    }

    /// Row-count pages without tools: `_acpmux/watch {limit}`, then `_acpmux/sessions {limit,
    /// cursor}` (pre-#28182 peers too); rows gather via `watch_key`. Pages after the first aim
    /// at [`WATCH_PAGE_BYTES`]: the peer rebuilds per page (four fast, then one per pace window
    /// up to 15 s). Too large: retry at half. A repeated or non-string cursor ends the handshake.
    async fn watch_row_pages(&self, link: u64) -> Result<(), RpcError> {
        let (mut rows, mut cursor, mut seen) = (WATCH_FIRST_ROWS, None::<String>, HashSet::new());
        loop {
            let (m, params) = match &cursor {
                None => {
                    (method::MUX_WATCH, json!({"enabled": true, "withTools": false, "limit": rows}))
                }
                Some(after) => (
                    method::MUX_SESSIONS,
                    json!({"withTools": false, "limit": rows, "cursor": after}),
                ),
            };
            let page = match self.watch_paced(m, params, link).await {
                Err(e) if too_large(&e) && rows > 1 => {
                    rows /= 2;
                    continue;
                }
                page => page?,
            };
            let Some(next) = page_cursor(&page)? else { return Ok(()) };
            if !seen.insert(next.clone()) {
                let why = format!("the peer gave the watch page cursor {next:?} twice");
                return Err(RpcError::internal(why));
            }
            cursor = Some(next);
            rows = next_page_rows(&page).unwrap_or(rows);
        }
    }

    /// First watch and its tools flag: changes past the cursor when the peer follows
    /// (`hub/row_log.rs`) and serves us as a peer, else the whole list without; None if paged.
    fn first_watch(&self, build: Option<&String>) -> Option<(Value, bool)> {
        let watch = |tools: bool| json!({"enabled": true, "withTools": tools});
        let follows =
            self.list_follow.load(Ordering::SeqCst) && self.served_as().as_deref() == Some("peer");
        let cursor = follows.then(|| self.list_cursor.lock_or_recover().clone()).flatten();
        if let Some((epoch, after)) = cursor {
            let tools = self.cursor_tools.load(Ordering::SeqCst);
            let mut asked = watch(tools);
            asked.set("afterSeq", json!(after));
            asked.set("listEpoch", Value::String(epoch));
            return Some((asked, tools));
        }
        let row_pages = build.is_some() && self.row_pages_for.lock_or_recover().as_ref() == build;
        (!row_pages).then(|| (watch(false), false))
    }

    /// Watch to pipeline with `initialize`, if the last link served us as a peer with
    /// [`HANDSHAKE_PIPELINE_FEATURE`]; else None.
    fn pipelined_watch(&self) -> Option<Value> {
        if !self.pipelines.load(Ordering::SeqCst) || self.served_as().as_deref() != Some("peer") {
            return None;
        }
        let build = self.remote_build().filter(|b| b != "unknown");
        self.first_watch(build.as_ref()).map(|(params, _)| params)
    }

    /// Whether the pipelined watch (`sent`) still fits; settles the reader. Unkept: never published.
    fn keep_pipelined(&self, sent: Option<&Value>, build: Option<&String>) -> bool {
        let kept = sent.is_some_and(|sent| {
            self.pipelined_watch().is_some()
                && self.first_watch(build).is_some_and(|(asked, _)| asked == *sent)
        });
        let key = self.pipelined_key.lock_or_recover().take();
        if !kept && let Some(key) = key {
            self.watch_key.lock_or_recover().take_if(|k| *k == key);
        }
        kept
    }

    /// Kept `sent` answer (re-asked if paced), else a fresh ask.
    async fn watch_first(
        &self,
        params: Value,
        link: u64,
        sent: Option<Result<Value, RpcError>>,
    ) -> Result<Value, RpcError> {
        match sent {
            Some(Err(e)) if paced(&e).is_some() => {
                tokio::time::sleep(paced(&e).unwrap_or_default()).await;
                self.watch_paced(method::MUX_WATCH, params, link).await
            }
            Some(answer) => answer,
            None => self.watch_paced(method::MUX_WATCH, params, link).await,
        }
    }

    /// [`Self::watch_request_on`] retrying `list.paced` (pre-W4 2026-11-12 daemons refuse
    /// >30 s); the handshake deadline bounds it.
    async fn watch_paced(&self, m: &str, params: Value, link: u64) -> Result<Value, RpcError> {
        loop {
            match self.watch_request_on(m, params.clone(), link).await {
                Err(e) if paced(&e).is_some() => {
                    tokio::time::sleep(paced(&e).unwrap_or_default()).await;
                }
                answer => return answer,
            }
        }
    }
}

/// First count page: ~5 MB without tools at 2.3 KB rows.
const WATCH_FIRST_ROWS: u64 = 2048;

/// Later page size: half the message limit, room for growing rows.
const WATCH_PAGE_BYTES: u64 = 8 << 20;

/// The most rows a watch page read by count asks for.
const WATCH_MAX_ROWS: u64 = 1 << 16;

/// Why a handshake that ran out of time failed.
fn timed_out(started: tokio::time::Instant) -> String {
    format!("handshake timed out after {}s", started.elapsed().as_secs())
}

/// Rows filling [`WATCH_PAGE_BYTES`] at `page`'s mean; None if empty
fn next_page_rows(page: &Value) -> Option<u64> {
    let rows = u64::try_from(page.get("sessions")?.as_array()?.len()).ok().filter(|n| *n > 0)?;
    let bytes = u64::try_from(serde_json::to_vec(page).ok()?.len()).ok()?;
    let fit = rows.saturating_mul(WATCH_PAGE_BYTES).checked_div(bytes)?;
    Some(fit.clamp(1, WATCH_MAX_ROWS))
}

/// Max `list.paced` wait before re-asking.
const WATCH_PACED_MAX: Duration = Duration::from_secs(30);

/// The `list.paced` retry wait.
fn paced(e: &RpcError) -> Option<Duration> {
    let data = e.data.as_ref()?;
    (data.get("reason").and_then(Value::as_str) == Some("list.paced")).then(|| {
        let ms = data.get("retryAfterMs").and_then(Value::as_u64).unwrap_or(1_000);
        Duration::from_millis(ms).min(WATCH_PACED_MAX)
    })
}

/// `nextCursor`; non-string is an error.
fn page_cursor(reply: &Value) -> Result<Option<String>, RpcError> {
    match reply.get("nextCursor") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(cursor)) => Ok(Some(cursor.clone())),
        Some(other) => Err(RpcError::internal(format!("the peer gave the page cursor {other}"))),
    }
}

/// Whether `e` is a reply too large to send (`RpcError::too_large`).
fn too_large(e: &RpcError) -> bool {
    e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str)
        == Some("message.too_large")
}

/// ssh's ConnectTimeout (`Peer::ssh_connect_secs`).
const SSH_CONNECT_SECS: u64 = 3;
const SSH_CONNECT_SLOW_SECS: u64 = 20;

/// ssh keepalive (`tunnel_argv`); backstop under the 2 s link ping (`peer::liveness`).
const SSH_ALIVE_INTERVAL_SECS: u64 = 15;
const SSH_ALIVE_COUNT_MAX: u64 = 3;

/// A client restarts a connect older than this (`Peer::connect_once`): beats TCP backoff.
const RESTART_AFTER: Duration = Duration::from_secs(1);

/// Early tunnel's wait for the token.
const EARLY_TUNNEL_FOR: Duration = Duration::from_secs(3);

/// Rereads of a tokenless remote (`Peer::stale_token`).
const TOKEN_REREADS: [Duration; 3] =
    [Duration::from_secs(1), Duration::from_secs(2), Duration::from_secs(4)];

/// Queued frame: admit epoch and request key (None: notification).
struct Outbound {
    epoch: u64,
    key: Option<String>,
    line: String,
}

/// Queue full past deadline: link stalled. Unsent, so retries are safe.
fn queue_timed_out(name: &str, waited: Duration) -> RpcError {
    RpcError::internal(format!(
        "peer_unreachable: the link to {name} took no new request for {}s, so the request was not sent; `acpmux machine ls` shows the link's state",
        waited.as_secs()
    ))
    .with_data(json!({
        "reason": "peer_unreachable",
        "retryable": true,
        "try": "acpmux machine ls",
        "detail": "the request was not sent",
        "peer": name,
        "queuedMs": u64::try_from(waited.as_millis()).unwrap_or(u64::MAX),
    }))
}

/// Answered by the turn, not the link.
pub(crate) fn waits_on_turn(m: &str) -> bool {
    matches!(m, method::SESSION_PROMPT | method::MUX_WAIT)
}

tokio::task_local! {
    /// Connect dial (`Peer::open_first`) timed out; probe dials don't count.
    static DIAL_TIMED_OUT: Arc<AtomicBool>;
}

fn connect_timed_out(after: Duration) -> String {
    let _ = DIAL_TIMED_OUT.try_with(|timed_out| timed_out.store(true, Ordering::SeqCst));
    format!("connect timed out after {}s", after.as_secs())
}

fn stopped_reading(budget: Duration) -> String {
    format!("peer stopped reading (a send moved no byte for {}s)", budget.as_secs())
}

/// Timeout cause: a passed wake probe, else the send budget.
fn write_late(budget: Duration, wake_probe: Option<tokio::time::Instant>) -> String {
    match wake_probe {
        Some(probe) if probe <= tokio::time::Instant::now() => {
            "no answer to the wake probe after this computer woke".to_owned()
        }
        _ => stopped_reading(budget),
    }
}

/// The default WebSocket port of an `ssh://` peer.
pub const SSH_PEER_PORT: u16 = 47811;

/// An `ssh://` peer's ssh destination (`[user@]host`) and remote port.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SshTarget {
    pub destination: String,
    pub port: u16,
}

/// Checks `ssh://[user@]host[:port]`; parts reach ssh/scp argv from any token holder
/// (`_acpmux/peer_add`). Refuses empty parts, leading `-` (`-oProxyCommand=...`),
/// whitespace, control chars, `@` in host, ports outside 1..=65535. Never quotes input.
pub fn ssh_target(url: &str) -> Result<SshTarget, &'static str> {
    let rest = url.strip_prefix("ssh://").ok_or("not an ssh:// url")?;
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    let (user, hostport) = match rest.split_once('@') {
        Some((user, hostport)) => (Some(user), hostport),
        None => (None, rest),
    };
    let bracketed = hostport.starts_with('[') && hostport.ends_with(']');
    let (host, port) = match hostport.rsplit_once(':') {
        Some((host, port)) if !bracketed => {
            let plain = !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit());
            let port = port.parse::<u16>().ok().filter(|p| plain && *p > 0);
            (host, port.ok_or("the port is not a plain number")?)
        }
        _ => (hostport, SSH_PEER_PORT),
    };
    check_ssh_part(host, "host")?;
    if host.contains('@') {
        return Err("the host has an @");
    }
    let destination = match user {
        Some(user) => {
            check_ssh_part(user, "user")?;
            format!("{user}@{host}")
        }
        None => host.to_owned(),
    };
    Ok(SshTarget { destination, port })
}

/// Canonical endpoint (hq plans/cmux-next/acpmux-one-daemon.md): `ssh://HOST`, default
/// user, [`SSH_PEER_PORT`]. Some when `url` names a user or port; never re-points.
pub fn canonical_endpoint(url: &str) -> Option<String> {
    let t = ssh_target(url).ok()?;
    let host = t.destination.rsplit_once('@').map_or(t.destination.as_str(), |(_, h)| h);
    (t.destination != host || t.port != SSH_PEER_PORT).then(|| format!("ssh://{host}"))
}

fn check_ssh_part(part: &str, what: &'static str) -> Result<(), &'static str> {
    let host = what == "host";
    if part.is_empty() {
        return Err(if host { "the host is empty" } else { "the user is empty" });
    }
    if part.starts_with('-') {
        return Err(if host {
            "the host starts with - (an ssh option)"
        } else {
            "the user starts with - (an ssh option)"
        });
    }
    // Names only: ssh_config may shell out %h/%r; scp parses `/` and `:`.
    let name = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    let plain = if let Some(inner) = part.strip_prefix('[').and_then(|p| p.strip_suffix(']')) {
        // A bracketed IPv6 address (scp strips the brackets).
        host && !inner.is_empty()
            && inner.bytes().all(|b| b.is_ascii_hexdigit() || matches!(b, b':' | b'.' | b'%'))
    } else {
        part.bytes().all(name)
    };
    if !plain {
        return Err(if host {
            "the host is not a plain name or [IPv6] address"
        } else {
            "the user is not a plain name"
        });
    }
    Ok(())
}

/// `--` ends ssh options, so the destination isn't one; `connect_secs`: ConnectTimeout.
pub fn tunnel_argv(destination: &str, port: u16, connect_secs: u64) -> Vec<String> {
    tunnel_argv_to(destination, SocketAddr::from(([127, 0, 0, 1], port)), connect_secs)
}

/// `tunnel_argv` to a loopback address on the machine (`[::1]:P` for IPv6).
pub fn tunnel_argv_to(destination: &str, to: SocketAddr, connect_secs: u64) -> Vec<String> {
    let mut argv: Vec<String> = vec![
        "-o".into(),
        "BatchMode=yes".into(),
        "-o".into(),
        format!("ServerAliveInterval={SSH_ALIVE_INTERVAL_SECS}"),
        "-o".into(),
        format!("ServerAliveCountMax={SSH_ALIVE_COUNT_MAX}"),
        "-o".into(),
    ];
    argv.push(format!("ConnectTimeout={connect_secs}"));
    argv.push("-W".into());
    argv.push(to.to_string());
    argv.push("--".into());
    argv.push(destination.to_owned());
    argv
}

/// Remote prints config, NUL, then this launch's peer token if any.
pub fn read_config_argv(destination: &str, connect_secs: u64) -> Vec<String> {
    let connect = format!("ConnectTimeout={connect_secs}");
    ["-o", "BatchMode=yes", "-o", connect.as_str(), "--", destination, READ_CONFIG_COMMAND]
        .iter()
        .map(|s| s.to_string())
        .collect()
}

pub use crate::ws_auth::carries_peer_token;

/// A macro for `concat!`.
macro_rules! listener_command {
    () => {
        concat!(
            r#"sed -n 's/.*"listen":"\([^"]*\)".*/\1/p' "#,
            remote_root!(),
            "/listener.json 2>/dev/null"
        )
    };
}

/// Remote `read_config_argv`: config, NUL, token, NUL, live listen address
/// (`listener_record.rs`; may differ from [`SSH_PEER_PORT`]). The record's key stays.
const READ_CONFIG_COMMAND: &str = concat!(
    "cat ",
    remote_root!(),
    "/config.json; printf '\\0'; cat ",
    remote_root!(),
    "/run/peer.token 2>/dev/null; ",
    "printf '\\0'; ",
    listener_command!(),
);

/// `listen` of `~/.acpmux/listener.json` (compact JSON), or nothing.
const LISTENER_COMMAND: &str = listener_command!();

/// Reads only the live listen address (`LISTENER_COMMAND`), after a refused forward.
pub fn read_listener_argv(destination: &str, connect_secs: u64) -> Vec<String> {
    let connect = format!("ConnectTimeout={connect_secs}");
    ["-o", "BatchMode=yes", "-o", connect.as_str(), "--", destination, LISTENER_COMMAND]
        .iter()
        .map(|s| s.to_string())
        .collect()
}

/// Config bytes and token (None unless 64-hex).
pub fn split_remote_read(out: &[u8]) -> (&[u8], Option<String>) {
    let Some(at) = out.iter().position(|b| *b == 0) else { return (out, None) };
    let (config, rest) = out.split_at_checked(at).unwrap_or((out, &[]));
    let rest = rest.get(1..).unwrap_or_default();
    let token = rest.split(|b| *b == 0).next().unwrap_or(rest);
    (config, peer_token_text(token))
}

/// The recorded listener address, if printed (older peers omit it).
pub fn remote_read_listener(out: &[u8]) -> Option<SocketAddr> {
    let mut parts = out.splitn(3, |b| *b == 0);
    remote_listener_text(parts.nth(2)?)
}

/// Forwardable only if loopback with a port (wildcards record as loopback; LAN goes
/// elsewhere); else None, dial [`SSH_PEER_PORT`].
pub fn remote_listener_text(bytes: &[u8]) -> Option<SocketAddr> {
    let text = std::str::from_utf8(bytes).ok()?.trim();
    let addr: SocketAddr = text.parse().ok()?;
    (addr.ip().is_loopback() && addr.port() != 0).then_some(addr)
}

/// Tunnel target: URL port if named, else recorded address, else [`SSH_PEER_PORT`].
pub fn tunnel_target(url_port: u16, recorded: Option<SocketAddr>) -> SocketAddr {
    match recorded {
        Some(recorded) if url_port == SSH_PEER_PORT => recorded,
        _ => SocketAddr::from(([127, 0, 0, 1], url_port)),
    }
}

/// `run/peer.token`: 64 hex digits or None.
pub fn peer_token_text(bytes: &[u8]) -> Option<String> {
    let token = std::str::from_utf8(bytes).ok().map(str::trim);
    token.filter(|t| t.len() == 64 && t.bytes().all(|b| b.is_ascii_hexdigit())).map(str::to_owned)
}

/// What a peer reads from another daemon's `~/.acpmux/config.json`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteDaemonConfig {
    /// The dashboard token (`websocket.token`).
    pub token: String,
    /// The WebSocket listen address (`websocket.listen`), when set.
    pub listen: Option<String>,
}

/// Why no token; never quotes the secret file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteConfigError {
    /// Not JSON.
    Unreadable,
    /// JSON without a `websocket.token` string.
    NoToken,
}

/// Parses a remote daemon's `config.json` (ssh peers, Cloud peer bridge).
pub fn remote_daemon_config(config: &[u8]) -> Result<RemoteDaemonConfig, RemoteConfigError> {
    let cfg: Value = serde_json::from_slice(config).map_err(|_| RemoteConfigError::Unreadable)?;
    let token = cfg
        .pointer("/websocket/token")
        .and_then(Value::as_str)
        .filter(|t| !t.is_empty())
        .ok_or(RemoteConfigError::NoToken)?
        .to_owned();
    let listen = cfg.pointer("/websocket/listen").and_then(Value::as_str).map(str::to_owned);
    Ok(RemoteDaemonConfig { token, listen })
}

type PendingReplies = Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value, RpcError>>>>>;

/// `Peer::on_wire`.
type OnWire = Arc<StdMutex<HashSet<String>>>;

#[derive(Clone)]
struct PendingPrompt {
    session: String,
    prompt: String,
    accepted: bool,
}

/// Drops a request's pending entry on return or drop, if unanswered.
struct ForgetPending {
    pending: PendingReplies,
    on_wire: OnWire,
    prompts: Arc<StdMutex<HashMap<String, PendingPrompt>>>,
    key: Option<String>,
    /// Set once its frame is queued to the peer: what a cancel of it needs.
    cancel: Option<carried::PeerCancel>,
    /// Its carriers (`peer_carried.rs`): its entry goes with it.
    carried: Arc<StdMutex<carried::Carriers>>,
}

impl Drop for ForgetPending {
    fn drop(&mut self) {
        let Some(key) = self.key.take() else { return };
        self.on_wire.lock_or_recover().remove(&key);
        self.prompts.lock_or_recover().remove(&key);
        // Cancelled: drop the entry; carriers hear the cancel only if still owed (review F1 of
        // #41285); late answers drop. `PeerCancel::cancel` takes the carriers.
        let cancel = self.cancel.take().filter(|_| crate::request_cancel::requested());
        let carried = self.carried.clone();
        let forget = move |map: &mut HashMap<String, _>| {
            let owed = map.remove(&key).is_some();
            match cancel {
                Some(cancel) => cancel.cancel(&key, owed),
                None => carried.lock_or_recover().forget(&key),
            }
        };
        if let Ok(mut map) = self.pending.try_lock() {
            forget(&mut map);
        } else if let Ok(rt) = tokio::runtime::Handle::try_current() {
            let pending = self.pending.clone();
            rt.spawn(async move {
                forget(&mut *pending.lock().await);
            });
        }
    }
}

/// `url` without its `token=` query items, and the first one's value.
pub fn lift_query_token(url: &str) -> (String, Option<String>) {
    let (rest, fragment) = url.split_once('#').map_or((url, None), |(r, f)| (r, Some(f)));
    let Some((base, query)) = rest.split_once('?') else { return (url.to_owned(), None) };
    let mut token = None;
    let kept: Vec<&str> = query
        .split('&')
        .filter(|item| match item.strip_prefix("token=") {
            Some(t) => {
                if token.is_none() && !t.is_empty() {
                    token = Some(t.to_owned());
                }
                false
            }
            None => true,
        })
        .collect();
    let mut out = base.to_owned();
    if !kept.is_empty() {
        out.push('?');
        out.push_str(&kept.join("&"));
    }
    if let Some(f) = fragment {
        out.push('#');
        out.push_str(f);
    }
    (out, token)
}

#[cfg(test)]
#[path = "peer_attach_tests.rs"]
mod attach_tests;

#[cfg(test)]
#[path = "peer_remote_config_tests.rs"]
mod remote_config_tests;

#[cfg(test)]
#[path = "peer_briefs_tests.rs"]
mod briefs_tests;

#[cfg(test)]
#[path = "peer_link_epoch_tests.rs"]
mod link_epoch_tests;

#[cfg(test)]
#[path = "peer_frame_epoch_tests.rs"]
mod frame_epoch_tests;

#[cfg(test)]
#[path = "peer_watch_order_tests.rs"]
mod watch_order_tests;

/// Dials fail instantly and are recorded, so tests drive `Peer::run` under paused time.
#[cfg(test)]
#[path = "peer_test_dial_tests.rs"]
pub(crate) mod test_dial;
