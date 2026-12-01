//! ACP agent plus `_acpmux/*`; Unix lines and WebSocket text
//! feed `serve_connection`.

use crate::config::PermissionPolicy;
use crate::hub::{EventFilter, Hub, HubEvent, VERSION};
use crate::no_panic::JsonExt;
use crate::no_panic::LockExt;
use crate::rpc::{Message, RpcError, method};
use crate::sender_harness::SocketPeer;
use crate::session_identity::SessionReceipt;
use anyhow::{Context, Result};
use cmux_local_auth::{ListenerPolicy, Refusal};
use futures_util::StreamExt;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
#[cfg(unix)]
use tokio::net::UnixListener;
use tokio::sync::{Semaphore, broadcast, mpsc};
/// Windows: `cmux::local_socket` (same-user AF_UNIX).
#[cfg(windows)]
pub use windows_socket::{UnixListener, bind_unix, serve_unix};

// One module per line, alphabetical, so module-adding PRs don't conflict.
mod abi_down;
mod account_sign_in;
mod accounts;
#[cfg(test)]
#[path = "ack_latency_bench.rs"]
mod ack_latency_bench;
#[cfg(test)]
#[path = "acp_list_tests.rs"]
mod acp_list_tests;
mod agent_home;
mod agent_login;
mod agent_messages;
mod app_assets;
mod app_reply;
#[cfg(test)]
mod attach_latency_bench;
mod auto_gate;
mod autocloud_enroll;
pub(crate) mod bg_rearm;
mod bg_tasks;
pub(crate) mod browser_workspaces;
#[cfg(test)]
#[path = "cancel_classes_tests.rs"]
mod cancel_classes_tests;
#[cfg(test)]
#[path = "cancel_prompt_tests.rs"]
mod cancel_prompt_tests;
pub mod carrier;
mod change_kind;
/// Agent byte channels (design A1, RFD 0164 B9).
pub(crate) mod channels;
mod chat_place;
#[cfg(test)]
#[path = "chat_window_activity_tests.rs"]
mod chat_window_activity_tests;
mod chat_windows;
#[cfg(test)]
#[path = "chatgpt_import_tests.rs"]
mod chatgpt_import_tests;
mod chats;
mod chunk_deltas;
pub(crate) mod client_features;
mod client_request;
#[cfg(test)]
#[path = "compressed_link_tests.rs"]
mod compressed_link_tests;
pub(crate) mod computer_use_relay;
pub mod conn_auth;
pub(crate) mod conn_handover;
mod connection_loop;
#[cfg(test)]
#[path = "connection_token_tests.rs"]
mod connection_token_tests;
pub(crate) mod connections;
mod consent_grant;
pub(crate) mod controls;
mod delivery;
pub(crate) mod dual_requests;
mod durable_gate;
mod ephemeral;
mod fanout;
#[cfg(test)]
#[path = "fanout_encode_tests.rs"]
mod fanout_encode_tests;
#[cfg(test)]
#[path = "fanout_row_tests.rs"]
mod fanout_row_tests;
// Fan-out wakeups and cost at 4/16/64 conns.
#[cfg(test)]
#[path = "ephemeral_restart_tests.rs"]
mod ephemeral_restart_tests;
#[cfg(test)]
#[path = "fanout_interest_tests.rs"]
mod fanout_interest_tests;
mod felt;
mod fill;
mod fix_from_link;
mod follow;
mod fork_merge;
mod fork_through;
mod forum;
mod github_lane;
mod github_prs;
mod github_write;
mod github_write_leaks;
mod github_write_pr_target;
mod goal;
mod harness_admin;
mod harness_enable;
mod held_rows;
mod history;
pub(crate) mod host_power;
mod http_refusal;
mod in_flight;
#[cfg(test)]
#[path = "inbox_gate_tests.rs"]
mod inbox_gate_tests;
pub(crate) mod interest;
mod inventory_watch;
pub(crate) mod joined_capacity;
#[cfg(test)]
mod key_route_tests;
mod keys_relay;
mod lane_parent;
#[cfg(test)]
#[path = "latency_gauges_tests.rs"]
mod latency_gauges_tests;
mod link_v2_serve;
#[cfg(test)]
#[path = "list_fit_tests.rs"]
mod list_fit_tests;
#[cfg(test)]
#[path = "list_follow_link_tests.rs"]
mod list_follow_link_tests;
#[cfg(test)]
#[path = "list_pending_tests.rs"]
mod list_pending_tests;
mod list_reply;
#[cfg(test)]
#[path = "list_web_page_tests.rs"]
mod list_web_page_tests;
pub mod local_app;
pub(crate) mod machine_enroll;
mod machine_files_relay;
pub(crate) mod machine_health;
mod machine_join_ssh;
mod machine_ports_relay;
mod machine_relays;
#[cfg(feature = "hub-carrier")]
mod machine_routes;
mod machine_tunnel;
mod mcp_connect;
mod media_forward;
mod memory_inbox;
mod mesh_control_send;
/// Direct send when team hub is down (RFD 0086).
pub(crate) mod mesh_direct;
pub mod mesh_relay;
pub(super) mod mesh_send;
#[cfg(test)]
mod message_notice_tests;
pub(crate) mod methods;
#[cfg(test)]
#[path = "mirror_relay_tests.rs"]
mod mirror_relay_tests;
mod models_fanout;
mod move_targets;
mod new_worktree;
#[cfg(test)]
mod nodelay_tests;
#[cfg(test)]
#[path = "omit_time_breakdown_rows_tests.rs"]
mod omit_time_breakdown_rows_tests;
mod outbound;
#[cfg(test)]
mod outbound_queue_tests;
pub(crate) mod outbox;
/// A delivery the hub does not list, handed to the send relay that does (`outbox_broker.rs`).
mod outbox_broker;
mod pairing;
mod parked_waits;
mod paused_files;
pub mod peer_auth;
mod peer_demand_wait;
mod peer_forward;
mod peer_presence;
pub(crate) mod peer_status;
mod peer_targeted;
pub mod peer_text;
mod pending;
#[cfg(test)]
#[path = "person_prove_tests.rs"]
mod person_prove_tests;
mod place;
mod place_pending;
pub(crate) mod place_set;
mod plan_build;
mod processes;
mod project_new;
mod prompt_cancel;
mod prompt_coach;
mod pull_request_actions;
pub(crate) mod queue_gauge;
mod races;
#[cfg(all(test, target_os = "linux"))]
#[path = "reader_bound_bench.rs"]
mod reader_bound_bench;
mod redact;
pub(crate) mod remote_guard;
#[cfg(test)]
#[path = "reply_size_tests.rs"]
mod reply_size_tests;
#[cfg(test)]
mod request_admission_tests;
mod requests;
mod review_queue;
mod routes;
mod run_elsewhere;
pub(crate) mod script_fanout;
mod secrets;
mod send_check;
mod send_hop;
#[cfg(test)]
mod send_hop_tests;
mod session_auth;
mod session_files;
#[cfg(test)]
#[path = "session_list_pages_tests.rs"]
mod session_list_pages_tests;
pub(crate) mod session_patch;
#[cfg(test)]
#[path = "session_patch_peer_tests.rs"]
mod session_patch_peer_tests;
mod share_host;
pub(crate) mod shutdown_drain;
#[cfg(test)]
#[path = "shutdown_drain_tests.rs"]
mod shutdown_drain_tests;
mod shutdown_reason;
mod sign_in_follow;
#[cfg(test)]
#[cfg(unix)]
#[path = "socket_access_tests.rs"]
mod socket_access_tests;
pub(crate) mod ssh_carry;
mod stream;
mod stream_cursor;
#[cfg(test)]
#[path = "stream_cursor_tests.rs"]
mod stream_cursor_tests;
#[cfg(test)]
#[path = "stream_prev_tests.rs"]
mod stream_prev_tests;
mod subsessions;
mod surgery;
/// `tailnet.stableNode.enabled` front.
#[cfg(all(unix, feature = "tailnet"))]
pub(crate) mod tailnet_front;
/// Owner-only TLS ingress from the embedded tailnet node.
#[cfg(all(unix, feature = "tailnet"))]
pub mod tailnet_ingress;
/// Embedded tailnet listener lifecycle (was `tailnet::embedded_service`). The file stays put:
/// `check-spawn-owner.py` keys its row by path.
#[cfg(all(unix, feature = "tailnet"))]
#[path = "../tailnet/embedded_service.rs"]
pub(crate) mod tailnet_service;
mod team;
mod team_directory;
mod team_settings;
mod trigger_authority;
mod trigger_chat;
pub(crate) mod trust_gate;
mod wake_move;
// What one change costs the watchers at 100, 1,000 and 3,000 sessions (manual).
#[cfg(unix)]
mod unix_bind;
#[cfg(test)]
#[path = "update_cost_bench.rs"]
mod update_cost_bench;
// What a streamed reply costs at 32 attached event streams (manual).
#[cfg(test)]
#[path = "chunk_fanout_bench.rs"]
mod chunk_fanout_bench;
pub mod upload_frames;
mod vault;
mod view;
pub(crate) mod wait;
#[cfg(test)]
#[cfg(unix)]
#[path = "wake_held_tests.rs"]
mod wake_held_tests;
mod web_device;
#[cfg(windows)]
mod windows_socket;
mod workflow_activity;
mod workflow_runs;
mod worktrees;
mod ws_peek;
pub use ws_peek::Replayed as WsReplayed;
mod ws_read_ahead;
mod ws_shutdown;
pub(crate) use ws_shutdown::DRAIN_BUDGET as WS_DRAIN_BUDGET;
pub use ws_shutdown::WsShutdown;

/// How one connection receives one attached session's live records.
#[derive(Debug, Clone, Default)]
pub struct SubOpts {
    /// All as `_acpmux/event` (notifications in `msg`).
    pub event_stream: bool,
    /// With `event_stream`, only records this filter passes are sent.
    pub filter: EventFilter,
    /// Attached without showing the chat (`view.rs`).
    pub hidden: bool,
    /// `attending: false`: counts in `Session::idle` unless `hidden`.
    pub idle: bool,
    /// Peer chat (`peer_forward.rs`); local presence ignored.
    pub remote: bool,
    /// Presence source peer; ids may clash.
    pub remote_peer: Option<String>,
    /// Subscription-owned recovery state for the bounded presence broadcast.
    pub remote_presence: Option<Arc<crate::hub::presence::RemoteSnapshot>>,
    /// `_acpmux/rows` `follow`: row changes as `_acpmux/rows_patch`.
    pub rows: Option<Arc<crate::rows::Following>>,
    /// `omitTimeBreakdown` (phone): `_acpmux/session_changed` rows drop `timeBreakdown`
    /// (`requests/time_breakdown_gate.rs`): 32 KiB of 36 KiB at 3,000 records.
    pub omit_time_breakdown: bool,
    /// `quietHidden`: no `session/update` while `hidden`; the next show sends one `_acpmux/lagged`.
    pub quiet_hidden: bool,
    /// Stream records left out since the chat was last shown here (`quiet_hidden`).
    pub left_out: u64,
    /// Seq before the first left out: `_acpmux/lagged` `afterSeq`, since later records moved
    /// the client cursor past it.
    pub left_from: u64,
    /// Seq last sent for this chat (0: none), the next record's `prev`: a client whose newest is
    /// older reads the lost records from its cursor (`stream_prev`).
    pub stream_sent: u64,
}

fn omits_time_breakdown(conn: &Conn, session_id: &str) -> bool {
    conn.subs.lock_or_recover().get(session_id).is_some_and(|o| o.omit_time_breakdown)
}

/// Which of a chat's `_acpmux/message` records a connection heard, so each comes once: live
/// (seq order) or its own `session/load` replay, which starts fresh (history again, not what
/// live sent meanwhile). A peer's chat replays to all viewers as live; the asker starts fresh
/// (`peer_forward.rs`). Replay seqs can predate live ones. Bounded at `MESSAGE_NOTICES_KEPT`:
/// dropped seqs raise `floor`; live at or below it counts heard. Replay checks kept seqs only:
/// may repeat, never skip.
#[derive(Default)]
pub(super) struct MessageNotices {
    heard: std::collections::BTreeSet<u64>,
    floor: u64,
}

/// Seqs kept above the low-water mark.
pub(super) const MESSAGE_NOTICES_KEPT: usize = 4096;

impl MessageNotices {
    /// Replay: sent unless live sent it and it's kept. Ignores the mark: older replay records follow.
    pub(super) fn replay(&mut self, seq: u64) -> bool {
        if seq == 0 {
            return true;
        }
        let fresh = self.heard.insert(seq);
        self.bound();
        fresh
    }

    /// Live: sent unless heard; seq 0 always sent.
    pub(super) fn live(&mut self, seq: u64) -> bool {
        if seq == 0 {
            return true;
        }
        if seq <= self.floor || !self.heard.insert(seq) {
            return false;
        }
        self.bound();
        true
    }

    /// Cap; dropped seqs raise the mark.
    fn bound(&mut self) {
        while self.heard.len() > MESSAGE_NOTICES_KEPT {
            if let Some(lowest) = self.heard.pop_first() {
                self.floor = self.floor.max(lowest);
            }
        }
    }

    #[cfg(test)]
    fn kept(&self) -> usize {
        self.heard.len()
    }
}

/// `MessageNotices` per (owner: None or Some(peer), raw id); imports keep ids across owners.
#[derive(Default)]
pub(super) struct MessageNoticeBook {
    chats: HashMap<(Option<String>, String), MessageNotices>,
}

impl MessageNoticeBook {
    /// Fresh count on reopen; a raw id has one owner here (`view::subscribe_remote`).
    pub(super) fn reopen(&mut self, owner: Option<&str>, id: &str) {
        self.chats.retain(|(_, i), _| i != id);
        self.chats.insert((owner.map(str::to_owned), id.to_owned()), MessageNotices::default());
    }

    /// `MessageNotices::live` for the chat.
    pub(super) fn live(&mut self, owner: Option<&str>, id: &str, seq: u64) -> bool {
        self.chats.entry((owner.map(str::to_owned), id.to_owned())).or_default().live(seq)
    }

    /// `MessageNotices::replay`; no count: send.
    pub(super) fn replay(&mut self, owner: Option<&str>, id: &str, seq: u64) -> bool {
        self.chats.get_mut(&(owner.map(str::to_owned), id.to_owned())).is_none_or(|n| n.replay(seq))
    }

    /// The connection no longer hears the chat.
    pub(super) fn forget(&mut self, owner: Option<&str>, id: &str) {
        self.chats.remove(&(owner.map(str::to_owned), id.to_owned()));
    }

    /// The connection no longer hears raw id `id` from any owner but `keep`.
    pub(super) fn forget_others(&mut self, keep: Option<&str>, id: &str) {
        self.chats.retain(|(o, i), _| i != id || o.as_deref() == keep);
    }
}

/// Only local streams can become pipes.
enum Transport {
    Messages,
    LocalStream {
        /// Verified root (daemon/provision.rs).
        provisioner: bool,
    },
}

pub struct Conn {
    /// This connection's tasks, under the hub's scope: a hangup leaves them running (`--no-wait`
    /// sends); hub shutdown cancels and joins them.
    scope: cmux_scope::Scope,
    pub id: String,
    /// The listener this connection came in on.
    pub origin: Origin,
    /// The proof it presented (`conn_auth.rs`); what the mode rule reads.
    pub auth: ConnAuth,
    /// `ConnAuth::Device`/`ReadOnlyDevice` machine; handshake only.
    device: Option<String>,
    /// Carrier-attested person (`carrier.rs`, upgrade header only); iff a carrier `auth`.
    carrier: Option<carrier::Attested>,
    /// It reads session text raw (`peer_text.rs`): every origin but a peer.
    raw_text: bool,
    name: StdMutex<String>,
    /// `daemon/unused_exit.rs`: an observe-only `initialize` keeps nothing after the app.
    presence: crate::daemon::unused_exit::Presence,
    /// Byte-bounded queue (`outbound.rs`).
    out: Arc<outbound::Outbound>,
    /// Durable gate (`durable_gate.rs`); None: no journal.
    gate: Option<Arc<durable_gate::Gate>>,
    /// Client's read side ended.
    ended: tokio::sync::watch::Sender<bool>,
    /// Holds no capability or owner token.
    preparation_cancels: StdMutex<HashMap<String, tokio::sync::watch::Sender<bool>>>,
    subs: StdMutex<HashMap<String, SubOpts>>,
    /// Ring laps reread from store (`stream_cursor.rs`).
    stream_cursors: stream_cursor::StreamCursors,
    /// Held turn-opening rows, so first output isn't behind them.
    held_rows: held_rows::HeldRows,
    /// Chats moved or moving to a peer.
    follows: follow::Follows,
    /// The chats a `session/load` replayed here: their message notices go once.
    message_notices: StdMutex<MessageNoticeBook>,
    /// Server-derived mailbox identities for this connection's local attachments.
    mailbox_bindings: StdMutex<HashMap<String, SessionReceipt>>,
    controls: controls::Controls,
    /// Own `session/new` chats, newest last, max [`Conn::MAX_CREATED`]; `_acpmux/side` may tag.
    created: StdMutex<std::collections::VecDeque<String>>,
    /// What wakes its fan-out (`interest.rs`); kept beside `subs`/`watch_all`.
    interest: interest::Interest,
    watch_all: AtomicBool,
    watch_tools: AtomicBool,
    /// `_meta.acpmux.peerRowBatches`: a peer's row burst is one
    /// `_acpmux/peer_rows_changed` (`Events::send_remote_batch`).
    peer_row_batches: AtomicBool,
    /// Listed features (`client_features.rs`): gated notices need theirs.
    client_features: client_features::ClientFeatures,
    /// Older hello ABI covered by `abi_compat.rs`, else 0: output is written down to it.
    abi_down: AtomicU32,
    /// Opt-in compact chunks (`chunk_deltas.rs`).
    chunk_deltas: chunk_deltas::ChunkDeltas,
    /// `_meta.acpmux.sessionChangedDelta`: later row changes go as `_acpmux/session_patch`.
    session_delta: AtomicBool,
    sent_rows: StdMutex<session_patch::SentRows>,
    /// `_meta.acpmux.omitTimeBreakdown`: rows omit time breakdown
    /// (`requests/time_breakdown_gate.rs`).
    omit_time_breakdown: AtomicBool,
    /// Rows left out while all its chats are quiet-hidden (`SubOpts::quiet_hidden`,
    /// `leaves_out_row`); under `subs`' lock, so a show (`view.rs`) sends one `_acpmux/lagged`.
    rows_left_out: AtomicU64,
    watch_inventory: StdMutex<bool>,
    /// macOS peer audit token for `_acpmux/person_enroll`; None on WS.
    peer: Option<cmux_link::app_caller::PeerToken>,
    /// Peer pid (`SO_PEERCRED`/`LOCAL_PEERPID`) or own outbox, walked by
    /// `sender_harness::check_trust`: provenance, not proof.
    pub(super) socket_peer: crate::sender_harness::SocketPeer,
    transport: Transport,
    /// Requests seen so far (`hub/person.rs`: initialize first, the proof second).
    requests: std::sync::atomic::AtomicU64,
    /// Its first request was an `initialize` that got the person challenge.
    challenged: AtomicBool,
    /// This connection's challenge nonce (`hub/person.rs`).
    pub(super) nonce: String,
    /// It proved the person key for its challenge.
    person: AtomicBool,
    /// Explicit Cloud trigger scope: never inferred locally, never a person, not persisted.
    trigger: StdMutex<Option<TriggerScope>>,
    /// `_acpmux/person_holds` calls on this connection (`hub/person.rs`).
    pub(super) holds_calls: std::sync::atomic::AtomicU32,
    /// Proves so far, ≤ `PROVES_PER_CONNECTION`.
    pub(super) prove_calls: std::sync::atomic::AtomicU32,
    /// Proven session (`hub/person.rs` (a)).
    caller: std::sync::OnceLock<String>,
    /// Named but unproven session.
    pub(super) unproven_caller: std::sync::OnceLock<String>,
    /// Declared machine (`caller_stats::peer_machine`); no proof.
    pub(super) peer_machine: std::sync::OnceLock<String>,
    /// Declared caller (`cli_caller.rs`); unset for non-CLI clients.
    declared: std::sync::OnceLock<crate::cli_caller::Declared>,
    /// Leases (`hub/peer_lease.rs`); None after close: late ones end.
    peer_leases: StdMutex<Option<Vec<crate::hub::PeerLease>>>,
    /// Purged at close (`ephemeral.rs`); None after.
    ephemeral: StdMutex<Option<Vec<String>>>,
    /// The media files it opened (`hub/media_read.rs`), closed when it closes.
    media: crate::hub::media_handles::Handles,
    /// Peer media, closed with it (`media_forward.rs`).
    pub(super) remote_media: media_forward::RemoteMedia,
    outgoing_presence: peer_presence::Outgoing,
    incoming_presence: peer_presence::Incoming,
    /// Awaiting answers (`client_request.rs`).
    client_requests: client_request::ClientRequests,
    /// Served requests by id, for `$/cancel_request`.
    in_flight: in_flight::InFlight,
    /// Its windows over the chat index (`chat_windows.rs`).
    chat_windows: chat_windows::ConnWindows,
    /// WebSocket compression, on via `initialize`; None if uncompressed.
    wire: Option<Arc<crate::frame_compress::Wire>>,
    /// Set only for a peer daemon's WS link, proven at upgrade (`dual_requests.rs`);
    /// otherwise `dualId` is ignored.
    pub(crate) dual_principal: Option<&'static str>,
    /// `initialize` reply names `listStream` (`link_v2.rs`).
    pub(crate) list_stream: bool,
    /// Browser's mesh device (`web_device.rs`), set once by `_acpmux/device_hello` on a
    /// proved web conn; dropped on revoke. Hub calls use its in-memory credential, never
    /// ours (`mesh_read.rs` `read_hub`).
    pub(super) device_mesh: StdMutex<web_device::Slot>,
    /// `/app/ws` page Origin as admitted; None elsewhere. Binds browser sign-in.
    pub(super) page_origin: Option<String>,
    /// Pending browser sign-in (`web_device.rs`): `_start` replaces, `_complete` takes it first.
    pub(super) browser_sign_in: StdMutex<Option<cmux_stack_auth::BrowserSignIn>>,
    /// Its fan-out's drain, which a turn's answer waits on (`fanout::Flush`).
    fan_flush: fanout::Flush,
}

/// A trigger's only authority: pinned to one machine/chat/delivery; no credential kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct TriggerScope {
    pub trigger: String,
    pub owner: String,
    pub team: String,
    pub machine: String,
    pub workspace: String,
    pub session: String,
    pub delivery: String,
    pub prompt_hash: String,
    pub cwd: String,
    pub harness: String,
    pub guest_key: String,
}

// Bounds only finite handlers: a prompt/wait may span a turn and would starve others.
const REQUEST_WORK_LIMIT: usize = 64;
const NOTIFICATION_QUEUE_LIMIT: usize = 16;
const NOTIFICATION_WORK_LIMIT: usize = 16;
const NOTIFICATION_WAIT_LIMIT: usize = 64;
const WORK_BACKPRESSURE_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

fn request_uses_work_budget(method: &str) -> bool {
    !matches!(
        method,
        method::SESSION_NEW
            | method::SESSION_LOAD
            | method::SESSION_RESUME
            | method::SESSION_FORK
            | method::SESSION_PROMPT
            | method::MUX_ATTACH
            | method::MUX_WAIT
    )
}

fn try_request_slot(
    slots: &Arc<Semaphore>,
    method: &str,
) -> Result<Option<tokio::sync::OwnedSemaphorePermit>, ()> {
    if !request_uses_work_budget(method) {
        return Ok(None);
    }
    slots.clone().try_acquire_owned().map(Some).map_err(|_| ())
}

fn notification_deadline(method: &str) -> Option<std::time::Duration> {
    (method != crate::rpc::method::SESSION_CANCEL).then_some(WORK_BACKPRESSURE_WAIT)
}

enum NotificationAdmission {
    Accepted,
    Closed,
    Dropped,
}

fn admit_notification(
    tx: &mpsc::Sender<(String, Value)>,
    waiter_slots: &Arc<Semaphore>,
    waits: &mut Vec<tokio::task::JoinHandle<()>>,
    item: (String, Value),
) -> NotificationAdmission {
    waits.retain(|waiter| !waiter.is_finished());
    match tx.try_send(item) {
        Ok(()) => NotificationAdmission::Accepted,
        Err(mpsc::error::TrySendError::Closed(_)) => NotificationAdmission::Closed,
        Err(mpsc::error::TrySendError::Full(item)) => {
            let Ok(waiter_slot) = waiter_slots.clone().try_acquire_owned() else {
                return NotificationAdmission::Dropped;
            };
            let tx = tx.clone();
            waits.push(tokio::spawn(async move {
                let _waiter_slot = waiter_slot;
                // Races direct sends; only session/cancel has effects.
                let _ = tx.send(item).await;
            }));
            NotificationAdmission::Accepted
        }
    }
}

fn spawn_notification_worker<F, Fut>(
    mut notifications: mpsc::Receiver<(String, Value)>,
    handler: F,
) -> tokio::task::JoinHandle<()>
where
    F: Fn(String, Value) -> Fut + Clone + Send + 'static,
    Fut: Future<Output = ()> + Send + 'static,
{
    tokio::spawn(async move {
        let mut handlers = tokio::task::JoinSet::new();
        while let Some((notification_method, params)) = notifications.recv().await {
            let handler = handler.clone();
            handlers.spawn(async move {
                if let Some(deadline) = notification_deadline(&notification_method) {
                    let _ =
                        tokio::time::timeout(deadline, handler(notification_method, params)).await;
                } else {
                    // Run to end: Hub::cancel cleans up first.
                    handler(notification_method, params).await;
                }
            });
            if handlers.len() >= NOTIFICATION_WORK_LIMIT {
                let _ = handlers.join_next().await;
            }
        }
        while handlers.join_next().await.is_some() {}
    })
}

impl Conn {
    const MAX_CREATED: usize = 256;

    /// Records a session this connection's `session/new` just created here.
    pub(crate) fn note_created(&self, session: &str) {
        let mut created = self.created.lock().unwrap_or_else(|e| e.into_inner());
        if created.len() >= Self::MAX_CREATED {
            created.pop_front();
        }
        created.push_back(session.to_owned());
    }

    /// True when this connection's own `session/new` created `session` here.
    pub(crate) fn created_here(&self, session: &str) -> bool {
        self.created.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|id| id == session)
    }

    fn preparation_cancel(&self, session: &str) -> tokio::sync::watch::Receiver<bool> {
        self.preparation_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(session.to_owned())
            .or_insert_with(|| tokio::sync::watch::Sender::new(false))
            .subscribe()
    }

    fn cancel_preparation(&self, session: &str) {
        if let Some(cancel) =
            self.preparation_cancels.lock().unwrap_or_else(|e| e.into_inner()).remove(session)
        {
            cancel.send_replace(true);
        }
    }

    /// `auth`, or [`ConnAuth::WebDevice`] once presented; rules read `auth`.
    pub(super) fn proof(&self) -> ConnAuth {
        if matches!(self.auth, ConnAuth::ListenerToken | ConnAuth::BrowserApp)
            && matches!(
                *self.device_mesh.lock().unwrap_or_else(|e| e.into_inner()),
                web_device::Slot::Device(_)
            )
        {
            return ConnAuth::WebDevice;
        }
        self.auth
    }

    /// Presented a device, revoked or not: `mesh_read.rs` `prompt` answers
    /// `device.revoked` if so.
    pub(super) fn presented_web_device(&self) -> bool {
        matches!(self.auth, ConnAuth::ListenerToken | ConnAuth::BrowserApp)
            && !matches!(
                *self.device_mesh.lock().unwrap_or_else(|e| e.into_inner()),
                web_device::Slot::Empty
            )
    }

    /// Whether this connection is the person (`hub/person.rs`).
    pub(super) fn is_person(&self) -> bool {
        self.person.load(Ordering::SeqCst) && !self.is_trigger()
    }

    pub(super) fn is_trigger(&self) -> bool {
        self.trigger.lock_or_recover().is_some()
    }

    /// First verified scope wins; retries must match, so deliveries can't retarget it.
    pub(super) fn admit_trigger(&self, scope: TriggerScope) -> Result<(), RpcError> {
        let mut current = self.trigger.lock_or_recover();
        if self.person.load(Ordering::SeqCst) {
            return Err(RpcError::new(-32001, "a person connection cannot become a trigger"));
        }
        match current.as_ref() {
            Some(existing) if existing == &scope => Ok(()),
            Some(_) => Err(RpcError::new(-32001, "trigger scope changed on this connection")),
            None => {
                *current = Some(scope);
                Ok(())
            }
        }
    }

    /// The acpmux session this connection proved it runs in (`hub/person.rs` (a)).
    pub(super) fn caller(&self) -> Option<&str> {
        self.caller.get().map(String::as_str)
    }

    /// Closer (`close_why.rs`): peer/remote by machine, app pane, self-closing agent, or
    /// local CLI (+session, pid).
    pub(super) fn close_actor(&self, target: &str) -> crate::close_why::CloseActor {
        use crate::close_why::CloseActor;
        let pid = match self.socket_peer {
            crate::sender_harness::SocketPeer::Pid(pid) => Some(pid),
            _ => None,
        };
        let caller = self.caller();
        let kind = match self.origin {
            Origin::Peer => "peer",
            Origin::Web => "web",
            Origin::LocalApp => "app",
            Origin::Local if caller == Some(target) => "agent_self",
            Origin::Local => "cli",
        };
        CloseActor::new(kind).session(caller).host(self.device.as_deref()).pid(pid)
    }

    /// Stats caller: name, origin, pid, named session.
    fn stats_caller(&self) -> crate::caller_stats::Caller {
        let pid = match self.socket_peer {
            crate::sender_harness::SocketPeer::Pid(pid) => Some(pid),
            _ => None,
        };
        let session = self.caller.get().map(|id| (id.clone(), true));
        let session = session.or_else(|| self.unproven_caller.get().map(|id| (id.clone(), false)));
        crate::caller_stats::Caller {
            client: self.name.lock_or_recover().clone(),
            origin: origin_usage_key(self.origin),
            pid,
            proven: session.as_ref().is_some_and(|(_, proven)| *proven),
            session: session.map(|(id, _)| id),
            host: self.peer_machine.get().cloned(),
        }
    }

    /// What its first `initialize` declared about its caller (`cli_caller.rs`).
    pub(super) fn declared(&self) -> Option<&crate::cli_caller::Declared> {
        self.declared.get()
    }

    /// Maybe owner's terminal: declared one or nothing (`requests.rs` `owner_terminal`).
    pub(super) fn may_be_owner_terminal(&self) -> bool {
        self.declared().is_none_or(crate::cli_caller::Declared::may_be_owner_terminal)
    }

    /// Maybe an agent: named a session or declared no terminal; never the person.
    pub(super) fn agent_side(&self) -> bool {
        !self.is_person()
            && (self.caller().is_some()
                || self.unproven_caller.get().is_some()
                || !self.may_be_owner_terminal())
    }

    /// Unproven, maybe an agent (old CLI, no-terminal shell, unknown token): no person verbs
    /// (team messages, workflow runs), no agent ones.
    pub(super) fn unproven_agent(&self) -> bool {
        self.caller().is_none() && self.agent_side()
    }

    /// `otherwise`; an unproven old CLI gets `cli_caller::old_cli_refused` (which CLI to run).
    /// Proven agents: as any agent.
    pub(super) fn refusal(
        &self,
        what: &str,
        otherwise: crate::rpc::RpcError,
    ) -> crate::rpc::RpcError {
        let old = self.declared().and_then(crate::cli_caller::Declared::old_client);
        match old.filter(|_| self.caller().is_none()) {
            Some(client) => crate::cli_caller::old_cli_refused(client, what),
            None => otherwise,
        }
    }

    /// [`Conn::refusal`] of `person_required`.
    pub(super) fn person_only(&self, what: &str) -> crate::rpc::RpcError {
        self.refusal(what, crate::hub::person::person_required(what))
    }

    /// Gets the person challenge.
    pub(super) fn challengeable(&self) -> bool {
        matches!(self.origin, Origin::Local | Origin::LocalApp)
    }

    /// Person binding (`hub/person.rs`), in order. `personKey` is stripped unread. A local
    /// conn whose FIRST request is `initialize` is challenged; only a matching
    /// `_acpmux/person_prove` (≤ `PROVES_PER_CONNECTION`) makes it the person. Pre-key proofs
    /// recheck once keyed (`PersonGate::proves_when_keyed`).
    fn bind_person(&self, hub: &Hub, m: &str, params: &mut Option<Value>) {
        let _ = params.as_mut().and_then(crate::hub::person::take_key);
        // Only first unix init (person.rs (a)).
        let caller = params.as_mut().and_then(crate::hub::person::take_caller);
        let n = self.requests.fetch_add(1, Ordering::SeqCst) + 1;
        if n == 1 && m == method::INITIALIZE && self.challengeable() {
            self.challenged.store(true, Ordering::SeqCst);
        }
        let first_local = n == 1 && m == method::INITIALIZE && self.origin == Origin::Local;
        if let Some(declared) =
            params.as_ref().filter(|_| first_local).and_then(crate::cli_caller::of_initialize)
        {
            let _ = self.declared.set(declared);
        }
        if let Some((id, token)) = caller.filter(|_| first_local) {
            let proven = hub.proven_caller((id.clone(), token)).is_some();
            let _ = if proven { &self.caller } else { &self.unproven_caller }.set(id);
        }
        if n >= 2 && m == method::MUX_PERSON_PROVE && self.may_prove() {
            let proof = params.as_ref().and_then(|p| p.get("proof")).and_then(Value::as_str);
            if proof.is_some_and(|p| {
                hub.person.proves(self.person_transport(), &self.nonce, &self.id, p)
            }) {
                self.person.store(true, Ordering::SeqCst);
            }
        }
    }

    /// Challenged and under `PROVES_PER_CONNECTION` tries; counts this one.
    fn may_prove(&self) -> bool {
        self.challenged.load(Ordering::SeqCst)
            && self.prove_calls.fetch_add(1, Ordering::SeqCst)
                < crate::hub::person::PROVES_PER_CONNECTION
    }

    /// The transport a person proof on this connection names (`hub/person.rs`).
    pub(super) fn person_transport(&self) -> &'static str {
        match self.origin {
            Origin::LocalApp => crate::hub::person::TRANSPORT_APP,
            _ => crate::hub::person::TRANSPORT_UNIX,
        }
    }

    /// Is it the person now. A proof `bind_person` couldn't check (no key yet, or one being
    /// replaced) waits for a matching key, unproven only at close; blocks no other request.
    pub(super) async fn settle_prove(&self, hub: &Hub, params: &Value) -> bool {
        if self.is_person() {
            return true;
        }
        let tried = self.prove_calls.load(Ordering::SeqCst);
        if !self.challenged.load(Ordering::SeqCst)
            || tried == 0
            || tried > crate::hub::person::PROVES_PER_CONNECTION
        {
            return false;
        }
        let Some(proof) = params.get("proof").and_then(Value::as_str) else { return false };
        let keyed =
            hub.person.proves_when_keyed(self.person_transport(), &self.nonce, &self.id, proof);
        tokio::select! {
            () = keyed => self.person.store(true, Ordering::SeqCst),
            () = self.closed() => {}
        }
        self.is_person()
    }

    /// Hold `lease` until this connection closes; ended now if it already did.
    pub(super) fn hold_peer_lease(&self, hub: &Hub, lease: crate::hub::PeerLease) {
        let mut leases = self.peer_leases.lock().unwrap_or_else(|e| e.into_inner());
        match leases.as_mut() {
            Some(held) => {
                // Renewal replaces the old lease, whose end would no-op.
                held.retain(|old| old.name != lease.name);
                held.push(lease);
            }
            None => {
                drop(leases);
                hub.end_peer_lease(&lease);
            }
        }
    }

    /// The connection closed: every peer it leased stops.
    fn end_peer_leases(&self, hub: &Hub) {
        let held = self.peer_leases.lock().unwrap_or_else(|e| e.into_inner()).take();
        for lease in held.unwrap_or_default() {
            hub.end_peer_lease(&lease);
        }
    }

    /// Client gone: replies unread or reads ended (a unix writer only sees closure on write).
    async fn closed(&self) {
        let mut ended = self.ended.subscribe();
        tokio::select! {
            () = self.out.closed() => {}
            _ = ended.wait_for(|ended| *ended) => {}
        }
    }

    fn send(&self, msg: &Message) {
        self.send_replying(msg, None);
    }

    /// The next line may show every change acknowledged so far (`durable_gate.rs`).
    fn raise_gate(&self) {
        if let Some(gate) = &self.gate {
            gate.raise();
        }
    }

    /// A raw shared line (`HubEvent::update_line`), enqueued as `send` would locally.
    // perf-hot: 1us acpmux-token-fanout
    fn send_line(&self, line: &str) {
        self.raise_gate();
        if crate::perf_watch::on() {
            self.perf_bytes(|| crate::rpc::method::SESSION_UPDATE.to_owned(), line.len());
        }
        if let Some(line) = self.written_down_line(line) {
            self.out.push(line);
            return;
        }
        self.out.push(line.to_owned());
    }

    /// Perf meter (`perf_watch.rs`).
    fn perf_bytes(&self, what: impl FnOnce() -> String, bytes: usize) {
        crate::perf_watch::bytes(
            crate::perf_watch::channel_of(self.origin),
            || {
                let name = self.name.lock_or_recover();
                let client = if name.is_empty() { "(unnamed)" } else { name.as_str() };
                format!("{} \u{2192} {client}", what())
            },
            bytes,
        );
    }

    /// A reply to `reply_to`, named in `wire_size.rs`.
    fn send_replying(&self, msg: &Message, reply_to: Option<&str>) {
        self.send_as(msg, reply_to, outbound::Row::None, false);
    }

    /// Kept in order when asked ([`outbound::asks_in_order`]).
    fn send_reply(&self, msg: &Message, reply_to: Option<&str>, in_order: bool) {
        self.send_as(msg, reply_to, outbound::Row::None, in_order);
    }

    /// Chat row or follower ([`outbound::Row`]); newer replaces queued.
    fn send_row(&self, msg: &Message, row: outbound::Row) {
        self.send_as(msg, None, row, false);
    }

    fn send_as(&self, msg: &Message, reply_to: Option<&str>, row: outbound::Row, in_order: bool) {
        self.raise_gate();
        let redacted = if self.origin == Origin::Peer && message_has_hosts(msg) {
            let mut copy = msg.clone();
            let changed = match &mut copy {
                Message::Notification { params: Some(params), .. } => {
                    crate::server::pending::redact_message_hosts(params)
                }
                Message::Response { result: Some(result), .. } => {
                    crate::server::pending::redact_message_hosts(result)
                }
                _ => false,
            };
            changed.then_some(copy)
        } else {
            None
        };
        let base = redacted.as_ref().unwrap_or(msg);
        let masked = (!self.raw_text).then(|| peer_text::masked(base)).flatten();
        let msg = masked.as_ref().unwrap_or(base);
        let down = self.written_down(msg, reply_to);
        let msg = down.as_ref().unwrap_or(msg);
        // Over `rpc::MAX_MESSAGE_BYTES`: a reply becomes its error, a notice is dropped.
        match msg.bounded_line_replying(reply_to) {
            Ok(line) => {
                if crate::perf_watch::on() {
                    self.perf_bytes(
                        || crate::wire_size::What::of(msg, reply_to).label(),
                        line.len(),
                    );
                }
                // The reply's share of its caller's bytes (`caller_stats.rs`).
                if let (Some(m), Message::Response { .. }) = (reply_to, msg) {
                    crate::caller_stats::global().observe_reply(
                        &self.stats_caller(),
                        m,
                        line.len(),
                    );
                }
                if reply_to == Some(controls::METHOD) {
                    self.controls.reply(self, msg, line);
                } else {
                    self.out.lock().push_row(
                        line,
                        outbound::reply_lane(msg, reply_to, in_order),
                        row,
                    );
                }
            }
            Err(bytes) => self.left_out_too_large(msg.method(), bytes),
        }
    }

    /// A too-large notice was dropped (`bounded_line` warns ≤1/min/method): tell the client it
    /// lagged.
    fn left_out_too_large(&self, method: Option<&str>, bytes: usize) {
        tracing::debug!(conn = %self.id, method = ?method, bytes, "left out a notification too large to send");
        self.out.push(
            Message::notification(
                "_acpmux/lagged",
                json!({"dropped": 1, "reason": "message_too_large"}),
            )
            .to_line(),
        );
    }
    /// Reply for `id` from a serialized, peer-masked result (`list_reply.rs`). A
    /// `session_changed` may precede it; clients keep the higher `listSeq` (`hub/row_log.rs`).
    /// Too large: its error, as [`Self::send`]. Returns whether it went whole into an
    /// open queue. `method` feeds the size watch (`wire_size.rs`), counted only when sent.
    /// `claim` takes the in-flight entry under the outbound lock (`in_flight.rs`): if a cancel
    /// answered first the reply is unsent (Some(false)), so the client never gets both.
    fn send_serialized(
        &self,
        id: &Value,
        method: Option<&str>,
        claim: Option<&in_flight::Claim>,
        result: Arc<String>,
    ) -> bool {
        let result = self.written_down_result(method, result);
        // Over cap: refused, never copied.
        let (line, bytes, whole) = if result.len() > crate::rpc::MAX_MESSAGE_BYTES {
            let error = Message::err(id.clone(), RpcError::too_large(result.len())).to_line();
            (error, result.len(), false)
        } else {
            let line = list_reply::reply_line_in(id, result);
            let bytes = line.len();
            if bytes <= crate::rpc::MAX_MESSAGE_BYTES {
                (line, bytes, true)
            } else {
                (Message::err(id.clone(), RpcError::too_large(bytes)).to_line(), bytes, false)
            }
        };
        self.raise_gate();
        let mut queue = self.out.lock();
        if claim.is_some_and(|claim| !self.in_flight.claim(claim)) {
            return false;
        }
        let what = method.map_or(crate::wire_size::What::Reply, crate::wire_size::What::ReplyTo);
        crate::wire_size::observe(what, bytes);
        if let Some(m) = method {
            crate::caller_stats::global().observe_reply(&self.stats_caller(), m, bytes);
        }
        // Per-client list share (`list_bytes.rs`).
        if matches!(method, Some(crate::rpc::method::MUX_WATCH | crate::rpc::method::MUX_SESSIONS))
        {
            let name = self.name.lock_or_recover().clone();
            let name = if name.is_empty() { "(unnamed)" } else { name.as_str() };
            crate::list_bytes::global().observe(&format!("{name} ({:?})", self.origin), bytes);
        }
        // Cheap reads skip the bulk lane; reordering is fine (higher `listSeq` wins).
        if !queue.push_in(line, outbound::method_lane(method)) {
            return false;
        }
        // Metered after unlock: no append under it.
        drop(queue);
        if crate::perf_watch::on() {
            self.perf_bytes(|| what.label(), bytes);
        }
        whole
    }

    /// A request sent after every queued line, e.g. a GitHub action after its watch answer
    /// (`hub/github_owner.rs`). Refused if closed or over a frame.
    fn send_request_in_order(&self, msg: &Message) -> Result<(), RpcError> {
        self.raise_gate();
        let masked = (!self.raw_text).then(|| peer_text::masked(msg)).flatten();
        let msg = masked.as_ref().unwrap_or(msg);
        let down = self.written_down(msg, None);
        let msg = down.as_ref().unwrap_or(msg);
        let line = msg.bounded_line().map_err(RpcError::too_large)?;
        if self.out.is_closed() || !self.out.push(line) {
            return Err(RpcError::internal("the connection that would answer ended"));
        }
        Ok(())
    }

    /// Last seq sent (or 0), now `seq`; a client behind rereads `_acpmux/events`.
    /// Leo, 2026-11-22: "we need to make sure any solutions that reloading would help with, we
    /// never encounter those classes of bugs in the first place."
    fn stream_prev(&self, session_id: &str, seq: u64) -> u64 {
        let mut subs = self.subs.lock_or_recover();
        let Some(sub) = subs.get_mut(session_id) else { return 0 };
        let prev = sub.stream_sent;
        if seq <= prev {
            return 0;
        }
        sub.stream_sent = seq;
        prev
    }

    fn sub_opts(&self, session_id: &str) -> Option<SubOpts> {
        self.subs.lock_or_recover().get(session_id).cloned()
    }

    /// Dropped while its quiet attachment is hidden (`SubOpts::quiet_hidden`); counted under
    /// `_acpmux/view`'s lock so its `_acpmux/lagged` covers them (`view.rs`).
    // perf-hot: 1us acpmux-token-fanout
    fn leaves_out_hidden(&self, session_id: &str, seq: u64) -> bool {
        let mut subs = self.subs.lock_or_recover();
        match subs.get_mut(session_id) {
            Some(sub) if sub.quiet_hidden && sub.hidden && !sub.remote => {
                if sub.left_out == 0 {
                    sub.left_from = seq.saturating_sub(1);
                }
                sub.left_out += 1;
                true
            }
            _ => false,
        }
    }
    /// Others' rows dropped while all its chats are quiet-hidden (`SubOpts::quiet_hidden`); the
    /// app already holds them (`AcpmuxPaneShedding.listNotices`, `setAsleep`): 205 kB/s wasted,
    /// 8 chats streaming, 6 panes hidden (app-stream-bytes). Counted in `rows_left_out`.
    // perf-hot: 1us acpmux-row-fanout (every row change, per watching connection)
    fn leaves_out_row(&self) -> bool {
        let subs = self.subs.lock_or_recover();
        let mut local = subs.values().filter(|sub| !sub.remote).peekable();
        if local.peek().is_none() || !local.all(|sub| sub.quiet_hidden && sub.hidden) {
            // Unhidden by detach/attach (not `view.rs`): owed rows first.
            let rows = self.rows_left_out.swap(0, Ordering::SeqCst);
            if rows > 0 {
                let notice =
                    json!({"dropped": rows, "reason": "hidden", "watch": true, "sessionIds": []});
                self.send(&Message::notification("_acpmux/lagged", notice));
            }
            return false;
        }
        self.rows_left_out.fetch_add(1, Ordering::SeqCst);
        true
    }
    /// This daemon's own chats this connection is attached to.
    #[allow(dead_code)]
    fn local_attached_ids(&self) -> Vec<String> {
        let subs = self.subs.lock_or_recover();
        subs.iter().filter(|(_, opts)| !opts.remote).map(|(id, _)| id.clone()).collect()
    }
    pub(super) fn bind_mailbox_receipt(&self, receipt: SessionReceipt) {
        self.mailbox_bindings.lock_or_recover().insert(receipt.mux_session_id.clone(), receipt);
    }
    pub(super) fn mailbox_receipt(&self, session_id: &str) -> Option<SessionReceipt> {
        let key = session_id.strip_prefix("acp:").unwrap_or(session_id);
        self.mailbox_bindings
            .lock_or_recover()
            .values()
            .find(|receipt| key == receipt.mux_session_id || key == receipt.qualified_id())
            .cloned()
    }
    pub(super) fn unbind_mailbox_receipt(&self, session_id: &str) {
        self.mailbox_bindings.lock_or_recover().remove(session_id);
    }
    /// Subscribe with default options; keeps options already set.
    fn subscribe(&self, session_id: &str) -> bool {
        let mut subs = self.subs.lock_or_recover();
        if subs.contains_key(session_id) {
            return false;
        }
        self.interest.attach(session_id);
        subs.insert(session_id.to_owned(), SubOpts::default());
        true
    }

    /// `_acpmux/watch {enabled}`; off stops other chats waking it (`interest.rs`).
    pub(super) fn set_watching(&self, on: bool) {
        if on {
            self.interest.set_watching(true);
            self.watch_all.store(true, Ordering::SeqCst);
        } else {
            self.watch_all.store(false, Ordering::SeqCst);
            self.interest.set_watching(false);
        }
    }
    fn label(&self) -> String {
        let n = self.name.lock_or_recover().clone();
        if n.is_empty() {
            self.id.clone()
        } else {
            format!("{n}#{}", self.id.get(..6).unwrap_or(self.id.as_str()))
        }
    }
}

// ----------------------------------------------------------------- listen

pub async fn listen_unix(hub: Arc<Hub>, path: PathBuf) -> Result<()> {
    let listener = bind_unix(&path).await?;
    serve_unix(hub, listener).await
}

#[cfg(unix)]
pub(crate) use unix_bind::bind_daemon_unix;
#[cfg(unix)]
pub use unix_bind::bind_unix;
#[cfg(all(test, unix))]
use unix_bind::tighten_socket_dir;
#[cfg(unix)]
pub(crate) use unix_bind::{peer_uid_allowed, stream_peer_uid};

#[cfg_attr(not(any(feature = "tailnet", feature = "hub-carrier")), allow(unused_imports))]
pub(crate) use crate::accept_errors::accept_ends_listener;
pub(crate) use crate::accept_errors::accept_retry_delay;

#[cfg(unix)]
pub async fn serve_unix(hub: Arc<Hub>, listener: UnixListener) -> Result<()> {
    serve_unix_with_v2(hub, listener, None).await
}

#[cfg(unix)]
pub async fn serve_unix_with_v2(
    hub: Arc<Hub>,
    listener: UnixListener,
    v2: Option<Arc<acpmux_core::life::V2>>,
) -> Result<()> {
    // Beat per accept (`daemon/hung_holder.rs`): no idle timer; stalls/EMFILE write none.
    let mut beat = crate::daemon::hung_holder::AcceptBeat::start();
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(s) => s,
            Err(e) => {
                tracing::warn!("accept failed: {e}");
                tokio::time::sleep(accept_retry_delay(&e)).await;
                continue;
            }
        };
        beat.accepted();
        serve_accepted(hub.clone(), stream, v2.clone());
    }
}

/// Serve a socket conn, accepted or handed over (`conn_handover.rs`); peer read from the
/// socket, must be this user.
#[cfg(unix)]
pub(crate) fn serve_accepted(
    hub: Arc<Hub>,
    stream: tokio::net::UnixStream,
    v2: Option<Arc<acpmux_core::life::V2>>,
) {
    // Mode admits this user; uid rechecks (one getsockopt).
    let cred = stream.peer_cred();
    // macOS: a failed pid read (LOCAL_PEERPID) lost the uid, refusing this user (uid=None).
    // The uid alone decides.
    let uid = match &cred {
        Ok(c) => Some(c.uid()),
        Err(_) => {
            use std::os::fd::AsRawFd;
            unix_bind::peer_uid(stream.as_raw_fd())
        }
    };
    let cred_err = cred.as_ref().err().map(|e| e.to_string());
    let cred = cred.ok();
    // SAFETY: geteuid has no preconditions and cannot fail.
    let own = unsafe { libc::geteuid() };
    if !peer_uid_allowed(uid, own) {
        tracing::warn!(uid = ?uid, cred_err = ?cred_err, "refused a socket peer that is not this user");
        return;
    }
    tokio::spawn(async move {
        // Named by its audit token, read once here, never by pid.
        let peer = {
            use std::os::fd::AsRawFd;
            cmux_link::app_caller::peer_token(stream.as_raw_fd())
        };
        // Root Cloud peer may carry person key.
        let provisioner = crate::daemon::provision::accept_provisioner(&stream);
        let socket_peer = cred
            .and_then(|c| c.pid())
            .and_then(|p| u32::try_from(p).ok())
            .map_or(SocketPeer::Unknown, SocketPeer::Pid);
        stream::serve_stream(hub, stream, peer, provisioner, socket_peer, v2).await;
    });
}

static INDEX_HTML: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../web/index.html"));

/// HTTP GET and WebSocket on one port; the head is peeked, not consumed. Localhost
/// rule (plans/cmux-next/identity.md section 4): loopback `Host`, no foreign
/// `Origin`, mandatory header-only WS token (`ws_auth.rs`).
pub async fn listen_ws(hub: Arc<Hub>, addr: String, token: String) -> Result<()> {
    let listener = bind_ws(&addr).await?;
    serve_ws(hub, listener, token).await
}

/// Loopback only (`ws_auth::check_listen`); `:0` picks a port. See [`bind_ws_with`].
pub async fn bind_ws(addr: &str) -> Result<TcpListener> {
    bind_ws_with(addr, false).await
}

/// [`bind_ws`]; network too via `--insecure-network-listen`.
pub async fn bind_ws_with(addr: &str, allow_network: bool) -> Result<TcpListener> {
    check_listen_address(addr, allow_network).await?;
    let listener = TcpListener::bind(addr).await.with_context(|| format!("bind {addr}"))?;
    let bound = listener.local_addr().with_context(|| format!("bind {addr}"))?;
    // The address that was bound, should a name resolve differently now.
    ws_auth::check_listen(addr, &[bound], allow_network)?;
    if !ws_auth::is_loopback(&bound) {
        tracing::warn!(
            "the web + websocket listener {bound} is on a network address (opted in): plain ws:// sends the listener token in clear"
        );
    }
    tracing::info!("web + websocket listening on {bound}");
    Ok(listener)
}

/// Refuse non-loopback `addr` unless opted in.
pub async fn check_listen_address(addr: &str, allow_network: bool) -> Result<()> {
    if allow_network {
        return Ok(());
    }
    let addrs: Vec<std::net::SocketAddr> = match addr.parse() {
        Ok(one) => vec![one],
        Err(_) => tokio::net::lookup_host(addr).await.map(Iterator::collect).unwrap_or_default(),
    };
    ws_auth::check_listen(addr, &addrs, false)
}
pub use crate::ws_auth::check_listen_address_blocking;

/// Bundled agent pane origin (`cmux-agent` scheme); `file://` sends refused `null`.
pub const AGENT_PANE_ORIGIN: &str = "cmux-agent://pane";

/// Allows own origin, agent pane, `websocket.allowed_origins`/`allowed_hosts`; never `null`;
/// unparsable entries skipped. Host rule always holds; network binds add IP literals only.
pub fn listener_policy(
    address: std::net::SocketAddr,
    extra_origins: &[String],
    extra_hosts: &[String],
) -> ListenerPolicy {
    if !address.ip().is_loopback() && extra_hosts.is_empty() {
        tracing::warn!(
            "websocket.listen {address} is not loopback: clients may connect by IP address only; list host names in websocket.allowedHosts"
        );
    }
    for origin in extra_origins {
        if cmux_local_auth::parse_origin(origin).is_none() {
            tracing::warn!(
                "websocket.allowed_origins: ignoring {origin:?} (not scheme://host[:port])"
            );
        }
    }
    policy_with(address, extra_origins, extra_hosts)
}

/// [`listener_policy`] sans warnings.
fn policy_with(
    address: std::net::SocketAddr,
    extra_origins: &[String],
    extra_hosts: &[String],
) -> ListenerPolicy {
    let mut policy =
        ListenerPolicy::for_bind_keeping_host_rule(address).with_origin(AGENT_PANE_ORIGIN);
    for origin in extra_origins {
        if cmux_local_auth::parse_origin(origin).is_some() {
            policy = policy.with_origin(origin);
        }
    }
    for host in extra_hosts {
        policy = policy.with_host(host);
    }
    policy
}

/// `websocket.allowedOrigins` + `--allow-dev-origin`s; `websocket.allowedHosts`.
async fn configured_extras(hub: &Hub) -> (Vec<String>, Vec<String>) {
    let config = hub.config.read().await;
    let (mut origins, hosts) = config
        .websocket
        .as_ref()
        .map(|w| (w.allowed_origins.clone(), w.allowed_hosts.clone()))
        .unwrap_or_default();
    origins.extend(config.dev_origins.iter().cloned());
    (origins, hosts)
}

/// [`listener_policy`] now, no warnings.
async fn configured_policy(hub: &Hub, address: std::net::SocketAddr) -> ListenerPolicy {
    let (extra_origins, extra_hosts) = configured_extras(hub).await;
    policy_with(address, &extra_origins, &extra_hosts)
}

/// Only a loopback `http` origin with explicit port (a local dev server); never a web site.
pub fn dev_origin(value: &str) -> Result<String> {
    let origin = cmux_local_auth::parse_origin(value)
        .ok_or_else(|| anyhow::anyhow!("--allow-dev-origin {value:?} is not scheme://host:port"))?;
    let rest = origin
        .strip_prefix("http://")
        .ok_or_else(|| anyhow::anyhow!("--allow-dev-origin {value:?} must be http"))?;
    let (host, port) = rest
        .rsplit_once(':')
        .ok_or_else(|| anyhow::anyhow!("--allow-dev-origin {value:?} needs a port"))?;
    anyhow::ensure!(
        matches!(host, "127.0.0.1" | "localhost" | "[::1]") && port.parse::<u16>().is_ok(),
        "--allow-dev-origin {value:?} must be a loopback host with a port"
    );
    Ok(origin)
}

/// Many small ACP deltas: no Nagle delay.
fn tune_ws_socket(stream: &tokio::net::TcpStream) {
    if let Err(e) = stream.set_nodelay(true) {
        tracing::debug!("ws TCP_NODELAY: {e}");
    }
}

pub async fn serve_ws(hub: Arc<Hub>, listener: TcpListener, token: String) -> Result<()> {
    serve_ws_with(hub, listener, token, WsAuth::default()).await
}

/// Tokens past the dashboard's: LocalApp (`local_app.rs`), peer (`peer_auth.rs`); unset: origin off.
#[derive(Default, Clone)]
pub struct WsAuth {
    pub local_app: Option<Arc<local_app::LocalAppAuth>>,
    pub peer: Option<Arc<peer_auth::PeerAuth>>,
}

/// LocalApp first-frame wait (`local_app.rs`); past it: remote-origin.
const FIRST_FRAME: std::time::Duration = std::time::Duration::from_secs(10);

/// Caps pre-auth work apart from the request budget, so a client can't hold a task and fd dribbling an upgrade.
const WS_HANDSHAKE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
const WS_HANDSHAKE_CONCURRENCY: usize = 64;

/// Agent pane frames reach 32 MiB (`AcpmuxPaneMethods.maximumFrameBytes`); tungstenite's
/// 16 MiB default silently reset screenshot prompts (2026-10-20).
pub const WS_MAX_MESSAGE_BYTES: usize = 64 << 20;

/// Accept an upgrade as `serve_ws_until` does: head alone to the handshake, a first frame
/// behind it (`Peer::early_initialize`) read after the 101; `accept_async` flakily refused
/// that as "junk after client request". No token or origin check (tests, tools).
pub async fn accept_ws(
    mut stream: tokio::net::TcpStream,
) -> Result<tokio_tungstenite::WebSocketStream<WsReplayed>, tokio_tungstenite::tungstenite::Error> {
    let peer = stream.peer_addr()?;
    let read = match ws_peek::request(&mut stream, peer).await {
        ws_peek::Request::Head { read, .. } => read,
        ws_peek::Request::TooLarge | ws_peek::Request::Gone => {
            return Err(tokio_tungstenite::tungstenite::Error::ConnectionClosed);
        }
    };
    tokio_tungstenite::accept_async_with_config(WsReplayed::new(read, stream), Some(ws_config()))
        .await
}

/// Listener and peer client limits.
pub fn ws_config() -> tokio_tungstenite::tungstenite::protocol::WebSocketConfig {
    tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
        .max_message_size(Some(WS_MAX_MESSAGE_BYTES))
        .max_frame_size(Some(WS_MAX_MESSAGE_BYTES))
}

/// `serve_ws` with launch tokens: LocalApp gets `Origin::LocalApp`, peer `Origin::Peer`, else `Origin::Web`.
pub async fn serve_ws_with(
    hub: Arc<Hub>,
    listener: TcpListener,
    token: String,
    auth: WsAuth,
) -> Result<()> {
    let shutdown = hub.ws_shutdown.clone();
    serve_ws_until(hub, listener, token, auth, shutdown).await
}

/// Daemon listener: drains via Close 1012.
pub async fn serve_ws_until(
    hub: Arc<Hub>,
    listener: TcpListener,
    token: String,
    auth: WsAuth,
    shutdown: WsShutdown,
) -> Result<()> {
    serve_ws_gated(hub, listener, token, auth, shutdown, None).await
}

/// [`serve_ws_until`] gated (`tailnet_carrier.rs`): a source `whois` doesn't name as this
/// person's node is unread; admitted ones are loopback, like `ssh -W`.
pub async fn serve_ws_gated(
    hub: Arc<Hub>,
    listener: TcpListener,
    token: String,
    auth: WsAuth,
    shutdown: WsShutdown,
    gate: Option<Arc<crate::tailnet_carrier::Gate>>,
) -> Result<()> {
    let (shutdown, _draining) = shutdown.listener();
    anyhow::ensure!(!token.is_empty(), "the acpmux web listener needs a token");
    if shutdown.is_requested() {
        return Ok(());
    }
    let bound = listener.local_addr()?;
    // Warned once; per-connection `configured_policy` makes host/origin edits apply at
    // `_acpmux/reload_config`.
    {
        let (extra_origins, extra_hosts) = configured_extras(&hub).await;
        listener_policy(bound, &extra_origins, &extra_hosts);
    }
    // Handshakes check the current token (rotation: `hub/web_token.rs`); unset (tests): `token`.
    hub.web_token.set_if_unset(token);
    let handshake_slots = Arc::new(Semaphore::new(WS_HANDSHAKE_CONCURRENCY));
    let mut connections = tokio::task::JoinSet::new();
    loop {
        let accepted = tokio::select! {
            biased;
            () = shutdown.requested() => break,
            () = shutdown.normal() => {
                shutdown.close_clients();
                break;
            }
            _ = connections.join_next(), if !connections.is_empty() => continue,
            accepted = listener.accept() => accepted,
        };
        let (stream, peer) = match accepted {
            Ok(s) => s,
            Err(e) => {
                tracing::warn!("ws accept failed: {e}");
                tokio::time::sleep(accept_retry_delay(&e)).await;
                continue;
            }
        };
        tune_ws_socket(&stream);
        let handshake_slot = match handshake_slots.clone().try_acquire_owned() {
            Ok(slot) => slot,
            Err(_) => {
                tracing::warn!(peer = %peer, error = "handshake_capacity", "rejecting websocket handshake");
                tokio::spawn(refuse_ws_transport(stream, 503, "handshake_capacity"));
                continue;
            }
        };
        let hub = hub.clone();
        // Pre-handshake, so a mid-handshake rotation still closes it.
        let (token, rotated) = hub.web_token.watch();
        let local_app = auth.local_app.clone();
        let peer_auth = auth.peer.clone();
        let shutdown = shutdown.clone();
        let gate = gate.clone();
        connections.spawn(async move {
            let _handshake_slot = handshake_slot;
            let mut stream = stream;
            let peer = match &gate {
                Some(gate) if gate.admits(peer).await => {
                    std::net::SocketAddr::new(std::net::Ipv4Addr::LOCALHOST.into(), peer.port())
                }
                Some(_) => {
                    tracing::debug!(peer = %peer, "tailnet connection refused: not this person's node");
                    return;
                }
                None => peer,
            };
            // Head routes (`ws_peek.rs`); serve_http and tungstenite each recheck it.
            let mut probed = false;
            let (head, read) = loop {
                let (head, read) = match ws_peek::request(&mut stream, peer).await {
                    ws_peek::Request::Head { head, read } => (head, read),
                    ws_peek::Request::TooLarge => {
                        refuse_http(stream, Refusal::MissingHost).await;
                        return;
                    }
                    ws_peek::Request::Gone => return,
                };
                // Answer the cmux link's one probe under the `listener.json` key (`listener_record.rs`).
                let Some(answer) = crate::listener_record::probe_answer(&read) else {
                    break (head, read);
                };
                if probed {
                    return;
                }
                probed = true;
                if tokio::io::AsyncWriteExt::write_all(&mut stream, answer.as_bytes())
                    .await
                    .is_err()
                {
                    return;
                }
            };
            let policy = Arc::new(configured_policy(&hub, bound).await);
            if !head.to_ascii_lowercase().contains("upgrade: websocket") {
                serve_http(stream, &head, &policy, peer).await;
                return;
            }
            let stream = ws_peek::Replayed::new(read, stream);
            let expected = token.clone();
            // The upgrade request's Origin headers, for the LocalApp check.
            let seen_origins: Arc<StdMutex<Vec<String>>> = Arc::default();
            let record_origins = seen_origins.clone();
            // Its peer token headers, for the Peer check.
            let seen_peer: Arc<StdMutex<Vec<String>>> = Arc::default();
            let record_peer = seen_peer.clone();
            // A ticket or a paired machine's credential (`pairing.rs`).
            let admitted: Arc<StdMutex<pairing::Admitted>> = Arc::default();
            let (record_admitted, pairing_hub) = (admitted.clone(), hub.clone());
            let browser_app = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let record_browser_app = browser_app.clone();
            let callback = move |req: &tokio_tungstenite::tungstenite::handshake::server::Request,
                                 resp: tokio_tungstenite::tungstenite::handshake::server::Response| {
                let values = |name: &str| {
                    req.headers()
                        .get_all(name)
                        .iter()
                        .map(|value| value.to_str().unwrap_or("\u{0}"))
                        .collect::<Vec<_>>()
                };
                let refuse = |refusal: Refusal| {
                    use tokio_tungstenite::tungstenite::http::{Response, StatusCode};
                    let mut response = Response::new(Some(refusal.reason().to_owned()));
                    *response.status_mut() =
                        StatusCode::from_u16(refusal.status()).unwrap_or(StatusCode::FORBIDDEN);
                    response
                };
                if let Err(refusal) = policy.check(&values("host"), &values("origin")) {
                    return Err(refuse(refusal));
                }
                // The Cloud carrier's header is read on the carrier socket only (`carrier.rs`).
                if !values(carrier::HEADER).is_empty() {
                    return Err(carrier::wrong_socket_response());
                }
                *record_origins.lock().unwrap_or_else(|e| e.into_inner()) =
                    values("origin").into_iter().map(str::to_owned).collect();
                *record_peer.lock().unwrap_or_else(|e| e.into_inner()) =
                    values(peer_auth::HEADER).into_iter().map(str::to_owned).collect();
                // Only a header carries the token, never the URL (`ws_auth.rs`).
                let presented =
                    ws_auth::presented(&values("authorization"), &values("sec-websocket-protocol"))
                        .map_err(refuse)?;
                if req.uri().path() == "/app/ws" {
                    // Only here; no other credential admits or promotes this socket.
                    cmux_local_auth::check_token(
                        presented.token,
                        &ws_auth::browser_app_token(&expected),
                    ).map_err(refuse)?;
                    record_browser_app.store(true, std::sync::atomic::Ordering::Relaxed);
                } else {
                    let tickets = values(crate::pairing::TICKET_HEADER);
                    let proof = pairing::admit(&pairing_hub, peer, presented.token, &tickets, &expected);
                    *record_admitted.lock().unwrap_or_else(|e| e.into_inner()) = proof.map_err(refuse)?;
                }
                let mut resp = resp;
                if presented.answer_protocol {
                    resp.headers_mut().insert(
                        "sec-websocket-protocol",
                        tokio_tungstenite::tungstenite::http::HeaderValue::from_static(
                            ws_auth::PROTOCOL,
                        ),
                    );
                }
                Ok(resp)
            };
            let mut ws = match tokio::time::timeout(
                WS_HANDSHAKE_TIMEOUT,
                tokio_tungstenite::accept_hdr_async_with_config(
                    stream,
                    callback,
                    Some(ws_config()),
                ),
            )
            .await
            {
                Err(_) => {
                    tracing::warn!(peer = %peer, error = "handshake_timeout", "closing stalled websocket handshake");
                    return;
                }
                Ok(Ok(ws)) => ws,
                Ok(Err(e)) => {
                    tracing::warn!("ws handshake from {peer} rejected: {e}");
                    return;
                }
            };
            // Admission caps the upgrade only; then the request budget.
            drop(_handshake_slot);
            let admitted = std::mem::take(&mut *admitted.lock().unwrap_or_else(|e| e.into_inner()));
            let device = match admitted {
                pairing::Admitted::Ticket(secret) => {
                    let close = tokio::select! {
                        biased;
                        () = shutdown.normal() => true,
                        () = shutdown.closing() => true,
                        () = pairing::serve_redeem(hub, &mut ws, secret) => false,
                    };
                    if close {
                        ws_shutdown::close(&mut ws, shutdown.close_code_restart()).await;
                    }
                    return;
                }
                pairing::Admitted::Device(device) => Some(device),
                pairing::Admitted::Dashboard => None,
            };
            let (sink, mut source) = ws.split();
            let (in_tx, in_rx) = mpsc::channel::<String>(256);
            let (out_tx, out_rx) = mpsc::channel::<String>(4096);
            let mut children = ws_shutdown::Children::new();
            let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
            let wire = Arc::new(crate::frame_compress::Wire::default());
            // v2 list stream slot; peer links only.
            let slot = hub.link_v2.slot();
            let writer = tokio::spawn(ws_shutdown::write_link(
                sink,
                out_rx,
                slot.clone(),
                stopped,
                shutdown.clone(),
                wire.clone(),
            ));
            children.track(&writer);
            // Handshake passed: authenticated (`conn_auth.rs`).
            let mut proof = ConnAuth::ListenerToken;
            // First frame picks LocalApp; token cut.
            let mut origin = Origin::Web;
            let mut first = None;
            let presented =
                std::mem::take(&mut *seen_peer.lock().unwrap_or_else(|e| e.into_inner()));
            if browser_app.load(std::sync::atomic::Ordering::Relaxed) {
                proof = ConnAuth::BrowserApp;
            } else if let Some(device) = &device {
                (origin, proof) = pairing::origin_of(device);
            } else if peer_auth.as_ref().is_some_and(|a| a.is_peer(peer, &presented)) {
                origin = Origin::Peer;
                proof = ConnAuth::PeerToken;
            } else if let Some(auth) = &local_app {
                let frame = tokio::select! {
                    biased;
                    () = shutdown.closing() => None,
                    frame = async {
                        tokio::time::timeout(FIRST_FRAME, async {
                            while let Some(Ok(frame)) = source.next().await {
                                if let tokio_tungstenite::tungstenite::Message::Text(t) = frame {
                                    return Some(t.to_string());
                                }
                            }
                            None
                        }).await.ok().flatten()
                    } => frame,
                };
                let origins = seen_origins.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let hello = local_app::Hello {
                    listener: bound,
                    peer,
                    origins: &origins,
                    first_frame: frame.as_deref(),
                };
                if auth.is_local_app(&hello) {
                    origin = Origin::LocalApp;
                    proof = ConnAuth::LocalApp;
                } else if auth.from_page(&hello) {
                    // Wrong LocalApp token: Claude chats refuse it (D13); log why.
                    tracing::warn!(
                        "a pane connection from {peer} without this launch's LocalApp token: served as remote-origin"
                    );
                }
                first = frame.map(|f| local_app::strip_token(&f));
            }
            if let Some(first) = first
                && in_tx.send(first).await.is_err()
            {
                return;
            }
            // Binary frames: local-app-only uploads (`upload_frames.rs`), ordered worker.
            // Replies: outbound queue, in order, byte-bounded (`outbound.rs`).
            let (uploads, replies) = tokio::sync::watch::channel(None);
            let frames = Arc::new(upload_frames::spawn(hub.clone(), origin, proof, replies));
            let read_shutdown = shutdown.clone();
            let reader_end = crate::link_v2::ReaderEnd::new(slot.clone());
            let reader = tokio::spawn(async move {
                let _reader_end = reader_end;
                tokio::select! {
                    biased;
                    () = read_shutdown.closing() => {},
                    () = async {
                        // Pings are answered while a frame waits to be taken (`ws_read_ahead.rs`).
                        let ended = ws_read_ahead::read_ahead(ws_read_ahead::idle_bound(source, ws_read_ahead::IDLE_BOUND), |frame| {
                            let (frames, in_tx) = (frames.clone(), in_tx.clone());
                            async move {
                                match frame {
                                    // After the frames before it are written (`upload_frames::InFlight`).
                                    tokio_tungstenite::tungstenite::Message::Text(t) => {
                                        frames.in_flight.drained().await;
                                        in_tx.send(t.to_string()).await.is_ok()
                                    }
                                    tokio_tungstenite::tungstenite::Message::Binary(b) => frames.send(b).await,
                                    _ => true,
                                }
                            }
                        })
                        .await;
                        // A read error ends the connection; say why, or the client sees only a reset.
                        if let Some(e) = ended {
                            tracing::warn!("closing a {origin:?} connection from {peer}: {e}");
                        }
                    } => {},
                }
            });
            children.track(&reader);
            // Rotation ends Web/Peer (dashboard token); revocation ends a paired machine's. Ending the
            // read closes `in_rx`, so `serve_connection_with` cleans up before Close. LocalApp stays.
            let _open = device.as_ref().map(|d| hub.pairing.opened(&d.id));
            let ends: std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> =
                match &device {
                    Some(d) => Box::pin(hub.pairing.revoked(&d.id)),
                    None => Box::pin(rotated),
                };
            let watcher = matches!(origin, Origin::Web | Origin::Peer).then(|| {
                let read_half = reader.abort_handle();
                tokio::spawn(async move {
                    ends.await;
                    tracing::info!("closing a {origin:?} connection: its credential ended");
                    read_half.abort();
                })
            });
            if let Some(watcher) = &watcher {
                children.track(watcher);
            }
            // `/app/ws` page's sole Origin; browser sign-in binds to it (`web_device.rs`).
            let page_origin = if browser_app.load(std::sync::atomic::Ordering::Relaxed) {
                let origins = seen_origins.lock().unwrap_or_else(|e| e.into_inner());
                match origins.as_slice() {
                    [one] if one.len() <= web_device::MAX_ORIGIN_BYTES => Some(one.clone()),
                    _ => None,
                }
            } else {
                None
            };
            let (origin, proof, device) = match device {
                Some(device) => {
                    let (origin, proof) = pairing::origin_of(&device);
                    (origin, proof, Some(device.id))
                }
                None => (origin, proof, None),
            };
            serve_connection_from(
                hub,
                in_rx,
                out_tx,
                origin,
                proof,
                None,
                Transport::Messages,
                SocketPeer::Unknown,
                device,
                Some(wire),
                None,
                Some(uploads),
                slot,
                page_origin,
            )
            .await;
            if let Some(watcher) = watcher {
                watcher.abort();
            }
            let _ = stop.send(());
            // Its read half may wait on a silent client; the close is ours.
            reader.abort();
            let _ = writer.await;
        });
    }
    // Stop admission before 1012 so retries miss this dying listener.
    ws_shutdown::close_admission(listener);
    shutdown.close_clients();
    if tokio::time::timeout(ws_shutdown::DRAIN_BUDGET, async {
        while connections.join_next().await.is_some() {}
    })
    .await
    .is_err()
    {
        connections.abort_all();
        while connections.join_next().await.is_some() {}
    }
    Ok(())
}

use http_refusal::{refuse_http, refuse_ws_transport, serve_http};

// ------------------------------------------------------------ connection

pub use crate::conn_origin::Origin;

/// A connection from the local Unix socket.
pub async fn serve_connection(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
) {
    serve_connection_with(hub, inbound, out, Origin::Local).await
}

/// In-process, caller-vouched (`ConnAuth::proven_for`); else `serve_connection_authed`.
pub async fn serve_connection_with(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    origin: Origin,
) {
    serve_connection_authed(hub, inbound, out, origin, ConnAuth::proven_for(origin)).await
}

/// Outbox send (`outbox.rs` `attempt_once`); daemon-owned `senderHarnessChecked`
/// (`sender_harness::check_trust`).
pub(super) async fn serve_outbox_connection(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    origin: Origin,
) {
    let auth = ConnAuth::proven_for(origin);
    serve_connection_from(
        hub,
        inbound,
        out,
        origin,
        auth,
        None,
        Transport::Messages,
        SocketPeer::Outbox,
        None,
        None,
        None,
        None,
        None,
        None,
    )
    .await
}

/// Proof checked by the transport; `ConnAuth::None` is refused at once (`conn_auth.rs`).
pub async fn serve_connection_authed(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    origin: Origin,
    auth: ConnAuth,
) {
    serve_connection_from(
        hub,
        inbound,
        out,
        origin,
        auth,
        None,
        Transport::Messages,
        SocketPeer::Unknown,
        None,
        None,
        None,
        None,
        None,
        None,
    )
    .await
}

/// Test peer link (`link_v2_tests.rs`).
#[cfg(test)]
pub(crate) async fn serve_peer_link(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    slot: Arc<crate::link_v2::Slot>,
) {
    serve_connection_from(
        hub,
        inbound,
        out,
        Origin::Peer,
        ConnAuth::PeerToken,
        None,
        Transport::Messages,
        SocketPeer::Unknown,
        None,
        None,
        None,
        None,
        Some(slot),
        None,
    )
    .await;
}

/// Paired machine's link as the listener serves it (`link_v2_tests.rs`).
#[cfg(test)]
pub(crate) async fn serve_device_link(
    hub: Arc<Hub>,
    inbound: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    slot: Arc<crate::link_v2::Slot>,
    device: crate::pairing::DeviceAuth,
) {
    let (origin, auth) = pairing::origin_of(&device);
    serve_connection_from(
        hub,
        inbound,
        out,
        origin,
        auth,
        None,
        Transport::Messages,
        SocketPeer::Unknown,
        Some(device.id),
        None,
        None,
        None,
        Some(slot),
        None,
    )
    .await;
}

/// The usage-patterns key of a listener.
fn origin_usage_key(origin: Origin) -> &'static str {
    match origin {
        Origin::Local => "local",
        Origin::Web => "web",
        Origin::LocalApp => "app",
        Origin::Peer => "peer",
    }
}

use connection_loop::serve_connection_from;

use delivery::deliver;

fn str_param<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str)
}

pub(crate) fn session_key(params: &Value) -> Result<&str, RpcError> {
    str_param(params, "sessionId")
        .or_else(|| str_param(params, "session"))
        .or_else(|| str_param(params, "name"))
        .ok_or_else(|| RpcError::invalid_params("sessionId or session is required"))
}

fn mux_meta(params: &Value) -> Option<&Value> {
    params.get("_meta").and_then(|m| m.get("acpmux"))
}

pub(crate) use crate::clock_text::{civil_from_days, iso};
use crate::hub::is_permission_ask;
pub use crate::ws_auth;
pub(crate) use agent_login::claude_machine_login_env;
pub(crate) use change_kind::session_change_kind;
pub use chat_windows::live_tasks as live_chat_window_tasks;
pub(crate) use chats::usage_upload_loop;
pub use conn_auth::ConnAuth;
use lane_parent::lane_parent;
pub(crate) use outbound::is_cheap_read;
pub use pairing::serve_connection_device;
pub(crate) use peer_forward::strip_asks as strip_peer_asks;
pub use pending::{event_value, into_event_value};
use pending::{peer_permission_pending, permission_pending};
pub(crate) use redact::url_without_secrets;
use requests::handle_notification;
pub use requests::{DURABLE_DISPATCH_FEATURE, SESSION_RESUME_FEATURE};
pub(crate) use vault::reply as vault_reply;
pub(crate) use workflow_activity::owner_call as workflow_owner_call;

/// Hosts to redact (`pending::redact_message_hosts`)? Only then copied.
fn message_has_hosts(msg: &Message) -> bool {
    match msg {
        Message::Notification { params: Some(params), .. } => pending::has_message_hosts(params),
        Message::Response { result: Some(result), .. } => pending::has_message_hosts(result),
        _ => false,
    }
}
