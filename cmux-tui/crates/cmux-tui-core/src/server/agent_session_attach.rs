//! Tab-scoped acpmux session attach for trusted Unix clients and the Native
//! owner carrier (other remote clients refused): bounded replay, live
//! records, prompts, cancels, permission answers. Bounded throughout; lag
//! closes with a replay cursor.

use crate::panic_free::JsonFields;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::time::Duration;

use serde::Deserialize;
use serde_json::{Value, json};

#[path = "agent_session_children.rs"]
pub(super) mod agent_session_children;
#[path = "agent_session_folders.rs"]
mod agent_session_folders;
#[path = "agent_session_home_pull.rs"]
pub(super) mod agent_session_home_pull;
#[path = "agent_session_host_call.rs"]
pub(super) mod host_call;
pub use host_call::AGENT_SESSION_HOST_CALL_CAPABILITY;
#[cfg(all(test, unix))]
#[path = "agent_session_kin_parity_tests.rs"]
mod agent_session_kin_parity_tests;
#[path = "agent_session_link.rs"]
pub(super) mod agent_session_link;
#[path = "agent_session_observe.rs"]
pub(super) mod agent_session_observe;
#[path = "agent_session_start.rs"]
pub(super) mod agent_session_start;
pub(crate) use agent_session_start::ENDPOINT_HARNESS_CAPABILITIES;
#[path = "agent_session_trust.rs"]
mod agent_session_trust;
#[path = "agent_session_bad_field.rs"]
mod bad_field;
#[path = "agent_session_context.rs"]
mod context;
#[path = "agent_session_inventory_socket.rs"]
mod inventory_socket;
#[path = "agent_session_refusal.rs"]
mod refusal;
pub(crate) use refusal::Refusal;
#[path = "agent_session_side.rs"]
mod side;
#[path = "agent_session_side_known.rs"]
mod side_known;
#[cfg(test)]
#[path = "agent_session_test_hooks.rs"]
mod test_hooks;
use super::{MessageWriter, OutboundStream, Response, SurfaceId, send_response};
use crate::mux::Mux;
use crate::state::conversation_tabs_store::ConversationTabRecord;
pub use agent_session_folders::AGENT_SESSION_FOLDERS_CAPABILITY;
use agent_session_link::{AcpmuxLink, Inbound, LinkError};
pub(crate) use agent_session_start::chat_folder_prewarm_on;
pub use agent_session_start::{
    AGENT_SESSION_PREWARM_CAPABILITY, AGENT_SESSION_PREWARM_CHAT_FOLDER_CAPABILITY,
    AGENT_SESSION_START_CAPABILITY, AGENT_SESSION_START_CODEX_CREDENTIALS_CAPABILITY,
    AGENT_SESSION_START_CREDENTIALS_CAPABILITY,
    AGENT_SESSION_START_ENDPOINT_CREDENTIALS_CAPABILITY,
    AGENT_SESSION_START_KEYED_REASON_CAPABILITY, AGENT_SESSION_START_MODE_CAPABILITY,
    AGENT_SESSION_START_MODEL_CAPABILITY, AGENT_SESSION_START_NO_CWD_CAPABILITY,
    AGENT_SESSION_START_OWNER_CLOUD_CAPABILITY, AGENT_SESSION_START_PERMISSION_MODE_CAPABILITY,
    AGENT_SESSION_START_VM_KIND_CAPABILITY, AcpmuxStarter, AgentStartHost, AgentStartHostSource,
};
pub use agent_session_trust::{
    AGENT_SESSION_TRUST_CAPABILITY, AGENT_SESSION_TRUST_VM_KIND_CAPABILITY,
};

pub const AGENT_SESSION_ATTACH_CAPABILITY: &str = "agent-session-attach-v1";
/// Withdrawal by saved binding (moves too).
pub(super) const CREDENTIAL_WITHDRAWAL_CAPABILITY: &str = "agent-session-credential-withdrawal-v1";
/// Ordered ACP content (else `text`).
pub const AGENT_SESSION_CONTENT_CAPABILITY: &str = "agent-session-content-v1";
/// Cloud mobile carrier: tab-scoped agent-session verbs over an authed
/// remote link, never a raw acpmux socket.
pub const CLOUD_MOBILE_CHAT_CAPABILITY: &str = "cloud-mobile-chat-v1";
/// Fork at the last completed turn.
pub const AGENT_SESSION_FORK_CAPABILITY: &str = "agent-session-fork-v1";
/// Side chat, `/side [prompt]` (`agent_session_side.rs`).
pub const AGENT_SESSION_SIDE_CAPABILITY: &str = "agent-session-side-v1";
/// Typing/view verbs and presence event (hq#4389) via `_acpmux/typing`,
/// `view`, `presence`. Event only to echoers in `set-client-info`: older
/// apps end on unknown events.
pub const AGENT_SESSION_PRESENCE_CAPABILITY: &str = "agent-session-presence-v1";
/// `attending`/`seen_seq` on view, to `_acpmux/view`: turns stay unread
/// while away (`hub/seen.rs`); answer has `lastReturn`.
pub const AGENT_SESSION_ATTENTION_CAPABILITY: &str = "agent-session-attention-v1";
/// Model, mode, option picks as ACP `session/set_model`, `set_mode`,
/// `set_config_option` on the tab's session; else app says update cmux-tui.
pub const AGENT_SESSION_SETTINGS_CAPABILITY: &str = "agent-session-settings-v1";
/// Cloud chat sign-in card via `_acpmux/agent_login/{start,finish,api_key,cancel}`;
/// owner only, writable. Refusal returns as `refused.reason`.
pub const AGENT_SESSION_LOGIN_CAPABILITY: &str = "agent-session-login-v1";
/// `subscribe` event on share/invite changes, so an open Invite People sheet
/// rereads, not polls. Only owner connections that may share and echoed it.
pub const AGENT_SESSION_SHARE_EVENTS_CAPABILITY: &str = "agent-session-share-events-v1";
/// Login for an unbound tab (start refused, agent signed out, hq#11225): runs
/// on this acpmux without `sessionId`. Gated as `agent-session-start`
/// (`vm_kind: "owner"` on Cloud VMs); else `agent_session.not_attached`.
pub const AGENT_SESSION_LOGIN_MACHINE_CAPABILITY: &str = "agent-session-login-machine-v1";
/// Owner Cloud Claude login, no chat.
pub const AGENT_SESSION_LOGIN_SETTINGS_CAPABILITY: &str = "agent-session-login-settings-v1";
/// Owner-only context and overrides.
pub const AGENT_SESSION_CONTEXT_CAPABILITY: &str = "agent-session-context-v1";
/// `/btw` via inline `_acpmux/btw` (`hub/btw.rs`), leaving the chat untouched.
/// It approves reads, so owner only: no teammate, guest, mobile carrier
/// (widens Web asking) or read-only attach.
pub const AGENT_SESSION_BTW_CAPABILITY: &str = "agent-session-btw-v1";
/// Page byte budget (`maxBytes`, ≤ [`MAX_PAGE_BYTES`]). The pane asks 128 KiB;
/// acpmux's 1 MiB default made Cloud reads 8x local (hq#14027).
pub const AGENT_SESSION_PAGE_BYTES_CAPABILITY: &str = "agent-session-page-bytes-v1";
/// Above acpmux's 110 s inline limit.
const BTW_TIMEOUT: Duration = Duration::from_secs(120);
/// Longest side question, bytes.
const MAX_QUESTION_BYTES: usize = 16 * 1024;
/// Codex waits for browser approval.
const LOGIN_FINISH_TIMEOUT: Duration = Duration::from_secs(15 * 60);
/// The longest login id, code or API key a login step carries, in bytes.
const MAX_LOGIN_BYTES: usize = 4096;

// No count cap: each tab costs one socket and a [`THREAD_STACK_BYTES`] thread.
/// Records per attach or events page.
pub(crate) const MAX_PAGE: u64 = 500;
pub(crate) const MAX_PROMPT_BYTES: usize = 64 * 1024;
/// Cap on `answers` JSON; acpmux bounds items.
const MAX_ANSWERS_BYTES: usize = 64 * 1024;
/// Permission ids remembered per attachment (announced, not yet answered).
const MAX_PERMISSIONS: usize = 64;
/// The pane asks 9 kinds (since cx-kpd0v); room to grow.
const MAX_KINDS: usize = 32;
/// Worker calls (pages, prompts, permission answers) per attachment.
const MAX_CALLS: usize = 8;
const CALL_TIMEOUT: Duration = Duration::from_secs(5);
/// A fresh chat's first prompt waits for log and adoption: over 5 s on a new
/// Cloud machine (cloud-start-matrix run 42617701877 timed out at 1.4 s),
/// while the turn may still run. Bounded as login start.
pub(super) const PROMPT_ACCEPT_TIMEOUT: Duration = Duration::from_secs(30);
/// Notifications held while the attach call waits for its reply.
const MAX_EARLY: usize = 256;
/// Older records past it wait for the next page (`hasMore`).
pub(crate) const MAX_PAGE_BYTES: usize = 8 << 20;
/// Bytes of notifications held while the attach call waits.
const MAX_EARLY_BYTES: usize = 16 << 20;
const THREAD_STACK_BYTES: usize = 256 * 1024;

// MARK: State

/// The daemon's acpmux socket and every live attachment.
#[derive(Default)]
pub(crate) struct AgentSessions {
    socket: RwLock<inventory_socket::SocketState>,
    #[cfg(test)]
    inventory_socket_hook: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// Bounded cache reads share this owner's socket, never its start path.
    pub(super) inventory_reads: AtomicUsize,
    pub(super) inventory_watches: super::agent_inventory::watch::Watches,
    state: Mutex<AttachState>,
    /// Host proxy WhoIs attestations per link. Every line checks it, so with
    /// publishing on (R-DAEMON-STATE S1) reads never wait on a bind or disconnect.
    proxy_authors: crate::published::Published<HashMap<u64, Value>, HashMap<u64, Value>>,
    /// Link shares for guests (`agent-session-share-*`, agent_session_shares.rs).
    link_shares: proxy::shares::LinkShares,
    /// Unix connections past their first line: a proxy binds only on its first.
    spoken: Mutex<HashSet<u64>>,
    /// Teammates whose bind asked presence (`labs.chatMultiplayer`); bind only.
    proxy_presence: Mutex<HashSet<u64>>,
    /// Rebinds write-lock; teammate writes read-lock from tab check to write.
    rebinding: RwLock<()>,
    /// `agent-session-start-v1`: the acpmux starter and the tabs starting.
    starts: agent_session_start::AgentSessionStarts,
    /// Descendants a `registry:` tab may show.
    pub(crate) known_children: agent_session_children::KnownChildren,
    /// Side chats opened or seen tagged; owner-only, not in the team list.
    pub(crate) sides: side_known::SideSessions,
    /// Agent calls to the app showing its chat.
    host_calls: host_call::HostCalls,
}

#[derive(Default)]
struct AttachState {
    attachments: HashMap<(u64, SurfaceId), Arc<Attachment>>,
    /// Slots taken by attaches that are still connecting.
    reserved: HashSet<(u64, SurfaceId)>,
}

impl AttachState {
    /// Attached+reserved tabs, for trust; no cap.
    fn count(&self, client: u64) -> usize {
        self.attachments.keys().chain(self.reserved.iter()).filter(|(c, _)| *c == client).count()
    }
}

impl AgentSessions {
    /// `publish_proxy_authors`: R-DAEMON-STATE S1.
    pub(crate) fn new(publish_proxy_authors: bool) -> Self {
        Self {
            proxy_authors: crate::published::Published::new(
                HashMap::new(),
                HashMap::clone,
                publish_proxy_authors,
            ),
            ..Self::default()
        }
    }

    /// The live attachment of `surface` on `client`; an ended one is dropped.
    fn attachment(&self, client: u64, surface: SurfaceId) -> Option<Arc<Attachment>> {
        let mut state = self.lock();
        let key = (client, surface);
        let attachment = state.attachments.get(&key).cloned()?;
        if attachment.ended.load(Ordering::Acquire) {
            state.attachments.remove(&key);
            return None;
        }
        Some(attachment)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, AttachState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// While a tab's session changes.
    pub(super) fn rebinding(&self) -> std::sync::RwLockWriteGuard<'_, ()> {
        self.rebinding.write().unwrap_or_else(|e| e.into_inner())
    }

    /// Teammate write, tab check to write.
    pub(super) fn shared(&self) -> std::sync::RwLockReadGuard<'_, ()> {
        self.rebinding.read().unwrap_or_else(|e| e.into_inner())
    }

    /// No proxy bind after the first line.
    pub(crate) fn first_line_done(&self, client: u64) {
        self.spoken.lock().unwrap_or_else(|e| e.into_inner()).insert(client);
    }

    /// The link shares (`agent-session-share-*`).
    pub(super) fn link_shares(&self) -> &proxy::shares::LinkShares {
        &self.link_shares
    }

    pub(super) fn past_first_line(&self, client: u64) -> bool {
        self.spoken.lock().unwrap_or_else(|e| e.into_inner()).contains(&client)
    }

    /// The connection ended: every attachment of it closes.
    pub(crate) fn disconnect(&self, client: u64) {
        self.inventory_watches.disconnect(client);
        {
            let mut authors = self.proxy_authors.lock().unwrap_or_else(|e| e.into_inner());
            // Never bound: nothing to publish.
            if let Some(author) = authors.get(&client) {
                // Note the end first (`LinkShares::present`).
                self.link_shares.left(author);
                authors.remove(&client);
            }
        }
        self.spoken.lock().unwrap_or_else(|e| e.into_inner()).remove(&client);
        self.proxy_presence.lock().unwrap_or_else(|e| e.into_inner()).remove(&client);
        let gone: Vec<Arc<Attachment>> = {
            let mut state = self.lock();
            state.reserved.retain(|(c, _)| *c != client);
            let keys: Vec<_> =
                state.attachments.keys().filter(|(c, _)| *c == client).copied().collect();
            keys.iter().filter_map(|key| state.attachments.remove(key)).collect()
        };
        for attachment in gone {
            attachment.end(None);
        }
    }

    /// The bind asked for presence for `client` (`agent_session_proxy::bind`).
    pub(super) fn set_proxy_presence(&self, client: u64) {
        self.proxy_presence.lock().unwrap_or_else(|e| e.into_inner()).insert(client);
    }

    /// Whether `client`'s bind asked for presence.
    pub(super) fn proxy_presence(&self, client: u64) -> bool {
        self.proxy_presence.lock().unwrap_or_else(|e| e.into_inner()).contains(&client)
    }

    fn remove(&self, attachment: &Attachment) {
        let mut state = self.lock();
        let key = (attachment.client, attachment.surface);
        if state.attachments.get(&key).is_some_and(|live| std::ptr::eq(live.as_ref(), attachment)) {
            state.attachments.remove(&key);
        }
    }
}

/// One attached tab: its acpmux link and the client stream it feeds.
struct Attachment {
    author: Option<Value>,
    client: u64,
    surface: SurfaceId,
    /// The acpmux session id (resolved by acpmux from the record's session).
    session: String,
    /// Record's session; changes end the attach.
    record_session: String,
    read_only: AtomicBool,
    /// Opened by the Cloud mobile carrier: prompts carry Web asking policy.
    cloud_mobile: bool,
    mux: Weak<Mux>,
    link: Arc<AcpmuxLink>,
    writer: MessageWriter,
    outbound: OutboundStream,
    /// Calls running on worker threads (at most [`MAX_CALLS`]).
    calls: AtomicUsize,
    /// Unfiltered local streams are contiguous; filtered or peer (`MUX_UNSENT`) skip.
    ordered_stream: bool,
    /// Next expected seq; 0 until seeded.
    next_stream_seq: AtomicU64,
    ended: AtomicBool,
    /// Permission ids acpmux announced on this attachment, oldest first.
    permissions: Mutex<VecDeque<String>>,
    /// Prompts awaiting `prompt_accepted`; `session/prompt` reply first is a refusal.
    prompts: Mutex<HashMap<String, std::sync::mpsc::SyncSender<Result<Value, LinkError>>>>,
    /// Followed descendants; their changes stream too.
    children: Mutex<HashSet<String>>,
    /// Person's writable chat: attach and first record are echo marks.
    person: bool,
    /// This attachment's key in the echo marks, unique in the daemon.
    echo_key: u64,
}

impl Attachment {
    /// A person's prompt went out on this attachment: the wake echo's input.
    fn arm_echo(&self) {
        if self.person
            && let Some(mux) = self.mux.upgrade()
        {
            mux.activity.arm_chat_echo(self.echo_key);
        }
    }

    /// The prompt armed by [`Self::arm_echo`] never reached acpmux.
    fn disarm_echo(&self) {
        if self.person
            && let Some(mux) = self.mux.upgrade()
        {
            mux.activity.disarm_chat_echo(self.echo_key);
        }
    }

    /// A record went out to this attachment's person: the echo of an armed prompt.
    fn note_streamed(&self) {
        if self.person
            && let Some(mux) = self.mux.upgrade()
        {
            mux.activity.note_chat_output(self.echo_key);
        }
    }

    /// The connection echoed `agent-session-presence-v1` in `set-client-info`.
    fn wants_presence(&self) -> bool {
        self.mux.upgrade().is_some_and(|mux| {
            mux.control_clients()
                .supports_capability(self.client, AGENT_SESSION_PRESENCE_CAPABILITY)
        })
    }

    /// Presence goes to the owner app echoing `agent-session-presence-v1` or a
    /// teammate whose bind asked (`labs.chatMultiplayer`); never guests or members.
    fn hears_presence(&self) -> bool {
        match &self.author {
            None => self.wants_presence(),
            Some(author) if proxy::is_guest(author) || proxy::is_member(author) => false,
            Some(_) => self.mux.upgrade().is_some_and(|mux| {
                mux.control_clients().agent_sessions.proxy_presence(self.client)
            }),
        }
    }

    fn stamp(&self, mut params: Value) -> Value {
        if let Some(author) = &self.author {
            params["_meta"]["acpmux"]["author"] = author.clone();
        }
        params
    }

    /// Teammates get no `composer` records, and nothing after a rebind.
    fn private(&self, page: Value) -> Result<Value, Refusal> {
        if self.author.is_none() {
            return Ok(page);
        }
        if !self.tab_current() {
            return Err(Refusal::NotShared);
        }
        Ok(stream::without_drafts(page))
    }

    fn note_permission(&self, id: &str) {
        let mut permissions = self.permissions.lock().unwrap_or_else(|e| e.into_inner());
        if permissions.iter().any(|known| known == id) {
            return;
        }
        if permissions.len() >= MAX_PERMISSIONS {
            permissions.pop_front();
        }
        permissions.push_back(id.to_string());
    }

    fn has_permission(&self, id: &str) -> bool {
        self.permissions.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|known| known == id)
    }

    /// An answered request: it cannot be answered again.
    fn forget_permission(&self, id: &str) {
        self.permissions.lock().unwrap_or_else(|e| e.into_inner()).retain(|known| known != id);
    }

    /// Owner: now. Teammate: only while tab shows the shared chat (`AgentSessions::shared`).
    fn while_shared<T>(&self, write: impl FnOnce() -> T) -> Result<T, Refusal> {
        if self.author.is_none() {
            return Ok(write());
        }
        let Some(mux) = self.mux.upgrade() else { return Err(Refusal::NotShared) };
        let _shared = mux.control_clients().agent_sessions.shared();
        if self.ended.load(Ordering::Acquire) || !self.tab_current() {
            return Err(Refusal::NotShared);
        }
        Ok(write())
    }

    /// True while the tab's store record still shows the attached session.
    fn tab_current(&self) -> bool {
        self.mux.upgrade().is_some_and(|mux| {
            tab_session(&mux, self.surface).as_deref() == Some(self.record_session.as_str())
        })
    }

    /// Once; `reason` goes as `agent-session-closed`, maybe before queued records.
    fn end(&self, reason: Option<&str>) {
        if self.ended.swap(true, Ordering::AcqRel) {
            return;
        }
        self.link.close();
        if let Some(reason) = reason {
            // The stream may be full; the close notice is a control message.
            self.outbound.close();
            let _ = self.writer.send_control(&closed_event(self.surface, reason));
        } else {
            self.outbound.close();
        }
    }

    /// Client always hears why: the queued `overflow` notice or `send_failed`. A
    /// silent end left a dead chat (cloud-carrier-chaos-staging, drop 60 s).
    pub(super) fn end_unsent(&self) {
        self.end(unsent_reason(&self.outbound));
    }

    /// A seq gap is unrecoverable: end so after-seq replay refills it. Seqs at
    /// or below coverage are overlaps the client drops. `deliver` is serial, so
    /// load-then-store doesn't race.
    pub(super) fn accepts_stream_seq(&self, seq: u64) -> bool {
        if !self.ordered_stream || seq == 0 {
            return true;
        }
        let expected = self.next_stream_seq.load(Ordering::Relaxed);
        if expected != 0 && seq > expected {
            return false;
        }
        if expected == 0 || seq == expected {
            self.next_stream_seq.store(seq.saturating_add(1), Ordering::Relaxed);
        }
        true
    }
}

/// Client got a gap-free prefix; it reattaches with its newest `after_seq`.
fn closed_event(surface: SurfaceId, reason: &str) -> Value {
    json!({"event": "agent-session-closed", "surface": surface, "reason": reason})
}

/// None if the overflow notice is queued (`terminal_enqueued`).
fn unsent_reason(stream: &OutboundStream) -> Option<&'static str> {
    (!stream.terminal_enqueued.load(Ordering::Acquire)).then_some("send_failed")
}

// MARK: Requests

/// Page params shared by attach and events.
#[derive(Deserialize, Default)]
struct PageParams {
    surface: SurfaceId,
    #[serde(default)]
    after_seq: Option<u64>,
    #[serde(default)]
    before_seq: Option<u64>,
    #[serde(default)]
    limit: Option<u64>,
    #[serde(default)]
    kinds: Option<Vec<String>>,
    #[serde(default)]
    max_bytes: Option<u64>,
}

/// Params that would retarget a verb: refused, unlike other unknown params.
const REDIRECT_PARAMS: &[&str] =
    &["session", "sessionId", "cwd", "command", "initial_command", "mcpServers", "_meta"];

enum AgentSessionCommand {
    Attach(PageParams),
    Events(PageParams),
    Prompt(PromptParams),
    Cancel(SurfaceParams),
    Permission(PermissionParams),
    Detach(SurfaceParams),
    Children(SurfaceParams),
    Fork(ForkParams),
    Side(side::Params),
    Media(MediaParams),
    Typing(TypingParams),
    View(ViewParams),
    SetModel(SetModelParams),
    SetMode(SetModeParams),
    SetConfig(SetConfigParams),
    Login(LoginParams),
    Context(context::Params),
    QueueApprove(QueueDecisionParams),
    QueueDecline(QueueDecisionParams),
    Btw(BtwParams),
}

impl AgentSessionCommand {
    /// Undeclared params are dropped unread, so newer fields never refuse;
    /// [`REDIRECT_PARAMS`] stay a bad request on every verb.
    fn parse(cmd: &str, params: Value) -> Option<Self> {
        use serde_json::from_value;
        if params.as_object()?.keys().any(|key| REDIRECT_PARAMS.contains(&key.as_str())) {
            return None;
        }
        Some(match cmd {
            "agent-session-attach" => Self::Attach(from_value(params).ok()?),
            "agent-session-events" => Self::Events(from_value(params).ok()?),
            "agent-session-prompt" => Self::Prompt(from_value(params).ok()?),
            "agent-session-cancel" => Self::Cancel(from_value(params).ok()?),
            "agent-session-permission" => Self::Permission(from_value(params).ok()?),
            "agent-session-detach" => Self::Detach(from_value(params).ok()?),
            "agent-session-children" => Self::Children(from_value(params).ok()?),
            "agent-session-fork" => Self::Fork(from_value(params).ok()?),
            "agent-session-side" => Self::Side(from_value(params).ok()?),
            "agent-session-media" => Self::Media(from_value(params).ok()?),
            "agent-session-typing" => Self::Typing(from_value(params).ok()?),
            "agent-session-view" => Self::View(from_value(params).ok()?),
            "agent-session-set-model" => Self::SetModel(from_value(params).ok()?),
            "agent-session-set-mode" => Self::SetMode(from_value(params).ok()?),
            "agent-session-set-config" => Self::SetConfig(from_value(params).ok()?),
            "agent-session-login" => Self::Login(from_value(params).ok()?),
            "agent-session-context" => Self::Context(from_value(params).ok()?),
            "agent-session-queue-approve" => Self::QueueApprove(from_value(params).ok()?),
            "agent-session-queue-decline" => Self::QueueDecline(from_value(params).ok()?),
            "agent-session-btw" => Self::Btw(from_value(params).ok()?),
            _ => return None,
        })
    }
}

#[derive(Deserialize)]
struct SurfaceParams {
    surface: SurfaceId,
}

#[derive(Deserialize)]
struct ForkParams {
    surface: SurfaceId,
    through_seq: u64,
    #[serde(default)]
    name: Option<String>,
}

/// Typing starts (`on`) or stops.
#[derive(Deserialize)]
struct TypingParams {
    surface: SurfaceId,
    on: bool,
}

/// Whether the window shows the chat.
#[derive(Deserialize)]
struct ViewParams {
    surface: SurfaceId,
    visible: bool,
    /// `hub/seen.rs` attention; absent means attending.
    #[serde(default)]
    attending: Option<bool>,
    /// Log seq at last input: where it's left off.
    #[serde(default)]
    seen_seq: Option<u64>,
}

/// Model from the next turn on.
#[derive(Deserialize)]
struct SetModelParams {
    surface: SurfaceId,
    model_id: String,
}

/// A mode the agent reported.
#[derive(Deserialize)]
struct SetModeParams {
    surface: SurfaceId,
    mode_id: String,
}

/// A reported config option's value.
#[derive(Deserialize)]
struct SetConfigParams {
    surface: SurfaceId,
    config_id: String,
    value: String,
}

/// `agent-session-btw`: the person's side question about the attached chat.
#[derive(Deserialize)]
struct BtwParams {
    surface: SurfaceId,
    question: String,
}

/// One sign-in step: `start` (`agent`), `finish` (`login_id`, `code`),
/// `api_key`, `cancel`.
#[derive(Deserialize)]
struct LoginParams {
    surface: SurfaceId,
    op: String,
    #[serde(default)]
    agent: Option<String>,
    #[serde(default)]
    login_id: Option<String>,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    key: Option<String>,
    #[serde(default)]
    reauthenticate: bool,
    #[serde(default)]
    recovery_session: Option<String>,
    /// Cloud `vmKind`, read only for a sessionless tab's start-gated sign-in.
    #[serde(default, deserialize_with = "crate::server::command_args::present_nullable")]
    vm_kind: Option<Option<String>>,
}

/// acpmux params for a step on `session`'s machine (none: this one);
/// `None` if fields are missing or out of bounds.
fn login_request(session: Option<&str>, params: LoginParams) -> Option<(String, Value, Duration)> {
    let scoped = matches!(params.op.as_str(), "recover_start" | "recover_finish");
    if scoped != params.recovery_session.is_some() || (scoped && session.is_some()) {
        return None;
    }
    fn text(value: &Option<String>) -> Option<&str> {
        value.as_deref().filter(|v| (1..=MAX_LOGIN_BYTES).contains(&v.len()) && !v.contains('\0'))
    }
    // Any id: acpmux's `agent_login::Agent` decides; local lists fell behind.
    let agent = || {
        text(&params.agent).filter(|a| {
            a.len() <= 32
                && a.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
    };
    let (mut body, timeout) = match params.op.as_str() {
        "start" | "recover_start" => (json!({"agent": agent()?}), CALL_TIMEOUT * 6),
        "status" | "logout" if agent() == Some("claude") => {
            (json!({"agent": "claude"}), CALL_TIMEOUT * 6)
        }
        "finish" | "recover_finish" => {
            let login_id = text(&params.login_id)?;
            let body = match &params.code {
                Some(_) => json!({"loginId": login_id, "code": text(&params.code)?}),
                None => json!({"loginId": login_id}),
            };
            (body, LOGIN_FINISH_TIMEOUT)
        }
        // acpmux waits up to 60 s for a Codex key to save.
        "api_key" => (json!({"agent": agent()?, "key": text(&params.key)?}), CALL_TIMEOUT * 15),
        "cancel" => (json!({"loginId": text(&params.login_id)?}), CALL_TIMEOUT),
        _ => return None,
    };
    if let Some(session) = session {
        body["sessionId"] = json!(session);
    }
    if let Some(session) = params.recovery_session {
        // Older acpmux ignores unknown fields; new methods make it refuse.
        body["recoverySession"] = json!(session);
    }
    Some((format!("_acpmux/agent_login/{}", params.op), body, timeout))
}

/// Refusal is an answer (`refused.reason`, `unsupported` on old acpmux); code
/// and key never logged.
fn login(attachment: &Attachment, params: LoginParams) -> Result<Value, Refusal> {
    let (method, body, timeout) =
        login_request(Some(&attachment.session), params).ok_or(Refusal::BadRequest)?;
    login_answer(attachment.link.call(&method, attachment.stamp(body), timeout))
}

/// A login step's answer as the page reads it ([`login`]).
fn login_answer(answer: Result<Value, LinkError>) -> Result<Value, Refusal> {
    match answer {
        Ok(result) => Ok(result),
        Err(LinkError::Rpc(_, data)) => {
            let reason = data.get("reason").and_then(Value::as_str).unwrap_or("failed");
            Ok(json!({"refused": {"reason": reason}}))
        }
        Err(LinkError::MethodNotFound(_)) => Ok(json!({"refused": {"reason": "unsupported"}})),
        Err(error) => Err(Refusal::of(error)),
    }
}

/// The person's side question on acpmux, answered inline (`{text}`). A refusal is an answer:
/// `{"refused": {"reason": ...}}` from `data.reason` (`btw.no_read_only_mode`, `trust.pending`,
/// `unsupported`); acpmux's message stays here. Asked `via: app`, so the folder-trust gate
/// (`trust_gate.rs`) blocks pending or untrusted folders. An older acpmux ignoring `inline`
/// opens a side session (`{sessionId}`): ended at once, answered `unsupported`.
fn btw(attachment: &Attachment, question: String) -> Result<Value, Refusal> {
    let question = question.trim();
    if question.is_empty() || question.len() > MAX_QUESTION_BYTES {
        return Err(Refusal::BadRequest);
    }
    let params = json!({"sessionId": attachment.session, "question": question, "inline": true,
                        "_meta": {"acpmux": {"via": "app"}}});
    match attachment.link.call("_acpmux/btw", attachment.stamp(params), BTW_TIMEOUT) {
        Ok(result) if result.get("text").is_some_and(Value::is_string) => Ok(result),
        Ok(result) => {
            if let Some(side) = result.get("sessionId").and_then(Value::as_str) {
                let kill = json!({"sessionId": side, "purge": true});
                let _ = attachment.link.call("_acpmux/kill", kill, CALL_TIMEOUT);
            }
            Ok(json!({"refused": {"reason": "unsupported"}}))
        }
        Err(LinkError::Rpc(_, data)) => {
            let reason = data.get("reason").and_then(Value::as_str).unwrap_or("failed");
            Ok(json!({"refused": {"reason": reason}}))
        }
        Err(LinkError::MethodNotFound(_)) => Ok(json!({"refused": {"reason": "unsupported"}})),
        Err(error) => Err(Refusal::of(error)),
    }
}

/// Max bytes of a setting's id or value.
const MAX_SETTING_BYTES: usize = 256;

/// 1 to [`MAX_SETTING_BYTES`] ASCII letters, digits or `._-/:@[]+`, no leading `-`
/// (the app's `AcpmuxPaneMethods.isModelID`).
fn is_setting_id(value: &str) -> bool {
    (1..=MAX_SETTING_BYTES).contains(&value.len())
        && !value.starts_with('-')
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-/:@[]+".contains(&b))
}

#[derive(Deserialize)]
struct MediaParams {
    surface: SurfaceId,
    path: String,
    /// First byte (`media_range`); none: whole image.
    #[serde(default)]
    offset: Option<u64>,
    /// The range's most bytes, at most `MAX_RANGE` (the default).
    #[serde(default)]
    length: Option<u64>,
    /// Earlier range's open file, reused.
    #[serde(default)]
    handle: Option<String>,
}

#[derive(Deserialize)]
struct PromptParams {
    surface: SurfaceId,
    prompt_id: String,
    text: Option<String>,
    content: Option<Vec<Value>>,
    /// Steer the running turn (`agent-session-steer-v1`); acpmux may still hold or queue it.
    #[serde(default)]
    steer: bool,
}

/// Owner-only `agent-session-queue-approve`/`-decline` of a held guest prompt
/// (`_acpmux/queue_approve`/`_decline`).
#[derive(Deserialize)]
struct QueueDecisionParams {
    surface: SurfaceId,
    prompt_id: String,
    #[serde(default)]
    turn_id: Option<String>,
    #[serde(default)]
    revision: Option<u64>,
}

#[derive(Deserialize)]
struct PermissionParams {
    surface: SurfaceId,
    permission_id: String,
    option_id: String,
    /// Answers (`hub/questions.rs`), as-is; proof-covered.
    #[serde(default)]
    answers: Option<Value>,
    /// Annotations (`questions::check_annotations`), as-is; proof-covered.
    #[serde(default)]
    annotations: Option<Value>,
    /// Decision proof (`hub/person.rs`, cx-0q7o); acpmux decides.
    #[serde(default)]
    decision_nonce: Option<String>,
    #[serde(default)]
    person_decision: Option<String>,
    /// Device; recorded only with a valid proof.
    #[serde(default)]
    answered_by: Option<AnsweredBy>,
}

#[derive(Deserialize)]
struct AnsweredBy {
    device: String,
    feed_item: String,
}

/// acpmux `answered_by`: 1-128 of `[A-Za-z0-9_.:-]`.
fn is_answer_id(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// 64 lowercase hex characters: a decision nonce or proof.
fn is_hex64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// `agent-session-*` frames, else `None`; remote: Native-owner subset.
pub(super) fn try_handle(
    mux: &Arc<Mux>,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    if !message.contains("\"agent-session-") {
        return None;
    }
    let Ok(Value::Object(mut object)) = serde_json::from_str::<Value>(message) else {
        return None;
    };
    if object.get("cmd").and_then(Value::as_str) == Some("agent-session-proxy-bind") {
        return Some(proxy::bind(mux, client, object, writer));
    }
    // Only the preface's identity, for the pinned chat.
    let (author, pinned) = match proxy::check(mux, client, &mut object) {
        Ok(Some(teammate)) => (Some(teammate.author), teammate.pinned),
        Ok(None) => (None, None),
        Err(refusal) => return Some(refuse(writer, object.remove("id"), refusal)),
    };
    // Bound links reach only their verbs.
    if let Some(handled) = proxy::scope(mux, client, &mut object, author.as_ref(), writer) {
        return Some(handled);
    }
    if object.get("cmd").and_then(Value::as_str) == Some("agent-session-observe") {
        let clean = Value::Object(object).to_string();
        return agent_session_observe::try_handle(mux, client, &clean, writer, author, pinned);
    }
    let cmd = match object.remove("cmd") {
        Some(Value::String(cmd)) if cmd.starts_with("agent-session-") => cmd,
        _ => return None,
    };
    let id = object.remove("id");
    // Agent-app host calls (cmux#66086): owner only.
    if cmd == "agent-session-host-call" || cmd == "agent-session-host-reply" {
        if author.is_some() {
            return Some(refuse(writer, id, Refusal::NotTrusted));
        }
        return Some(if cmd == "agent-session-host-call" {
            host_call::call(mux, client, id, object, writer)
        } else {
            host_call::reply(mux, client, id, object, writer)
        });
    }
    if cmd == "agent-session-start" {
        return Some(start(mux, client, id, object, writer));
    }
    // Owner's prewarm (cmux#45953): owner only.
    if cmd == "agent-session-prewarm" {
        if author.is_some() {
            return Some(refuse(writer, id, Refusal::NotTrusted));
        }
        return Some(prewarm(mux, client, id, object, writer));
    }
    // Owner's credential refresh: owner only.
    if cmd == "agent-session-credentials" {
        if author.is_some() {
            return Some(refuse(writer, id, Refusal::NotTrusted));
        }
        return Some(if object.contains_key("withdraw_bindings") {
            withdraw_credentials(mux, client, id, object, writer)
        } else {
            credentials(mux, client, id, object, writer)
        });
    }
    if cmd == "agent-session-trust" {
        return Some(trust(mux, client, id, object, writer));
    }
    if cmd == "agent-session-folders" {
        return Some(folders(mux, client, id, object, writer));
    }
    if cmd == "agent-session-login-settings" {
        let Ok(params) = serde_json::from_value::<LoginParams>(Value::Object(object)) else {
            return Some(refuse(writer, id, Refusal::BadRequest));
        };
        if author.is_some() || !mux.agent_carrier_allowed(client) || phone_sign_in(mux, client) {
            return Some(refuse(writer, id, Refusal::NotTrusted));
        }
        let vm_kind = agent_session_start::vm_word(&params.vm_kind);
        if vm_kind != Some("owner")
            || !mux.control_clients().agent_sessions.starts.owner_cloud(true)
        {
            return Some(ok(writer, id, json!({"refused": {"reason": "shared_machine"}})));
        }
        if let Err(refusal) = mux.agent_host_gate(client, vm_kind) {
            return Some(refuse(writer, id, refusal));
        }
        if params.key.is_some() || !settings_login_step(&params) {
            return Some(refuse(writer, id, Refusal::BadRequest));
        }
        let Some(socket) = mux.control_clients().agent_sessions.socket() else {
            return Some(refuse(writer, id, Refusal::Unavailable));
        };
        return Some(run_machine_login(mux, id, socket, params, true, writer));
    }
    let Some(command) = AgentSessionCommand::parse(&cmd, Value::Object(object)) else {
        return Some(refuse(writer, id, Refusal::BadRequest));
    };
    // Trust: verified Cloud mobile peer (not declared capability), or a member's signed
    // Native dial (`member.rs`).
    let member = author.as_ref().is_some_and(proxy::is_member) && mux.is_native_team_member(client);
    if !mux.agent_carrier_allowed(client) && !mux.cloud_mobile_client(client) && !member {
        return Some(refuse(writer, id, Refusal::NotTrusted));
    }
    if let AgentSessionCommand::Login(_) = &command
        && mux.control_clients().agent_sessions.starts.on_cloud_vm()
    {
        if phone_sign_in(mux, client) || !mux.agent_carrier_allowed(client) || author.is_some() {
            return Some(refuse(writer, id, Refusal::NotTrusted));
        }
        if !mux.control_clients().agent_sessions.starts.owner_cloud(true) {
            return Some(ok(writer, id, json!({"refused": {"reason": "shared_machine"}})));
        }
    }
    let sessions = &mux.control_clients().agent_sessions;
    let Some(socket) = sessions.socket() else {
        return Some(refuse(writer, id, Refusal::Unavailable));
    };
    Some(match command {
        AgentSessionCommand::Attach(params) => {
            attach(mux, client, id, socket, params, false, author, pinned, writer)
        }
        AgentSessionCommand::Detach(SurfaceParams { surface }) => {
            if let Some(attachment) = sessions.attachment(client, surface) {
                sessions.remove(&attachment);
                attachment.end(None);
            }
            ok(writer, id, json!({}))
        }
        command => {
            let surface = command_surface(&command);
            match (sessions.attachment(client, surface), command) {
                // A teammate's attachment is for the chat this request's share pins, only.
                (Some(attachment), _)
                    if author.is_some()
                        && pinned.as_deref() != Some(attachment.record_session.as_str()) =>
                {
                    refuse(writer, id, Refusal::NotShared)
                }
                (Some(attachment), command) => run_on_worker(mux, attachment, id, command, writer),
                // A new chat with no session yet signs its agent in on this machine (hq#11225).
                (None, AgentSessionCommand::Login(params)) => {
                    machine_login(mux, client, id, socket, author.is_some(), params, writer)
                }
                (None, _) => refuse(writer, id, Refusal::NotAttached),
            }
        }
    })
}

/// `agent-session-login` with no attachment (`agent-session-login-machine-v1`): an unbound
/// agent tab here (start refused, not signed in, hq#11225) signs in this machine's acpmux,
/// no `sessionId`, no restart. Gated as `agent-session-start`: trusted carrier, not proxied,
/// [`Mux::agent_host_gate`] on `vm_kind`. Other tabs need attachment (`not_attached`).
/// Runs on a worker; code and key never logged.
fn machine_login(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: PathBuf,
    teammate: bool,
    params: LoginParams,
    writer: &MessageWriter,
) -> bool {
    if agent_session_start::startable(mux, params.surface).is_err() {
        return refuse(writer, id, Refusal::NotAttached);
    }
    if teammate || !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    if let Err(refusal) = mux.agent_host_gate(client, agent_session_start::vm_word(&params.vm_kind))
    {
        return refuse(writer, id, refusal);
    }
    if params.recovery_session.is_some() || matches!(params.op.as_str(), "status" | "logout") {
        return refuse(writer, id, Refusal::BadRequest);
    }
    run_machine_login(mux, id, socket, params, false, writer)
}

fn phone_sign_in(mux: &Mux, client: u64) -> bool {
    mux.cloud_mobile_client(client)
        || mux.control_clients().supports_capability(client, CLOUD_MOBILE_CHAT_CAPABILITY)
}

fn settings_login_step(params: &LoginParams) -> bool {
    if let Some(session) = params.recovery_session.as_deref() {
        return !session.is_empty()
            && session.len() <= 128
            && session.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.:@".contains(&b))
            && match params.op.as_str() {
                "recover_start" => params.agent.as_deref() == Some("claude"),
                "recover_finish" => params.agent.is_none(),
                _ => false,
            };
    }
    match params.op.as_str() {
        "start" | "status" | "logout" => params.agent.as_deref() == Some("claude"),
        "finish" | "cancel" => params.agent.is_none(),
        _ => false,
    }
}

fn run_machine_login(
    mux: &Arc<Mux>,
    id: Option<Value>,
    socket: PathBuf,
    params: LoginParams,
    from_settings: bool,
    writer: &MessageWriter,
) -> bool {
    let reuse_existing = (from_settings && matches!(params.op.as_str(), "start" | "recover_start"))
        .then_some(!params.reauthenticate);
    let Some((method, mut body, timeout)) = login_request(None, params) else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    if let Some(reuse) = reuse_existing {
        body["reuseExisting"] = json!(reuse);
    }
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let spawned = std::thread::Builder::new()
        .name("mux-agent-login".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            let answer = agent_session_start::connect(&worker_mux, &socket).and_then(|link| {
                let answer = login_answer(link.call(&method, body, timeout));
                link.close();
                answer
            });
            match answer {
                Ok(data) => ok(&worker_writer, worker_id, data),
                Err(refusal) => refuse(&worker_writer, worker_id, refusal),
            };
        });
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// `agent-session-prewarm`, start's checks.
fn prewarm(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let params = match bad_field::decode(params) {
        Ok(params) => params,
        Err(field) => return bad_field::refuse_field(writer, id, field.as_deref()),
    };
    if !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    let Some(socket) = mux.control_clients().agent_sessions.socket() else {
        return refuse(writer, id, Refusal::Unavailable);
    };
    agent_session_start::prewarm(mux, client, id, socket, params, writer)
}

/// `agent-session-start`, with attach checks.
fn start(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let params = match bad_field::decode(params) {
        Ok(params) => params,
        Err(field) => return bad_field::refuse_field(writer, id, field.as_deref()),
    };
    if !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    let Some(socket) = mux.control_clients().agent_sessions.socket() else {
        return refuse(writer, id, Refusal::Unavailable);
    };
    agent_session_start::start(mux, client, id, socket, params, writer)
}

/// `agent-session-credentials`: owner's refreshed credential (ChatGPT token) as
/// `agent/credentials.update`; agent restarts, chat resumes.
/// Own VM only ([`agent_session_start::credentials_admitted`]).
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CredentialsParams {
    surface: SurfaceId,
    session: Option<String>,
    env: Option<std::collections::BTreeMap<String, String>>,
    endpoint: Option<agent_session_start::StartEndpoint>,
    #[serde(default, deserialize_with = "crate::server::command_args::present_nullable")]
    vm_kind: Option<Option<String>>,
}

fn credentials(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let CredentialsParams { surface, session: expected, env, endpoint, vm_kind } =
        match bad_field::decode(params) {
            Ok(params) => params,
            Err(field) => return bad_field::refuse_field(writer, id, field.as_deref()),
        };
    let credential =
        env.map(|env| agent_session_start::StartCredentials { env, endpoint, connection: None });
    // An empty environment is the owner withdrawing a credential from this tab.
    if credential.as_ref().is_some_and(|c| !c.env.is_empty() && !c.valid()) {
        return bad_field::refuse_field(writer, id, Some("env"));
    }
    if !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    if !agent_session_start::credentials_admitted(mux, client, &vm_kind) {
        return refuse(writer, id, Refusal::OwnerOnly);
    }
    // Before durable ids, the Mac sent only the surface for a ChatGPT refresh.
    let legacy_refresh = expected.is_none()
        && credential.as_ref().is_some_and(|c| {
            c.endpoint.is_none() && c.env.contains_key("CMUX_CHATGPT_ACCESS_TOKEN")
        });
    if expected.as_deref() == Some("")
        || (credential.is_some() && expected.is_none() && !legacy_refresh)
    {
        return bad_field::refuse_field(writer, id, Some("session"));
    }
    // Restarts reuse surfaces: check identity.
    let session =
        mux.surface(surface).and_then(|runtime| match mux.conversation_tab_of(&runtime) {
            Some(ConversationTabRecord::AgentSession { host, session: Some(session), .. })
                if host == agent_session_start::store_host(mux) =>
            {
                Some(session)
            }
            _ => None,
        });
    let Some(session) = session.filter(|session| expected.as_ref().is_none_or(|id| id == session))
    else {
        return refuse(writer, id, Refusal::UnknownTab);
    };
    let mut params = credential.as_ref().map_or_else(|| json!({}), |c| c.wire());
    params["sessionId"] = json!(session);
    if legacy_refresh {
        params["legacyRefresh"] = json!(true);
    }
    forward_credential_update(mux, id, writer, Some(surface), params)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WithdrawCredentialsParams {
    // Withdrawal is machine-scoped.
    #[serde(rename = "surface")]
    _surface: Option<SurfaceId>,
    withdraw_bindings: Vec<String>,
    #[serde(default, deserialize_with = "crate::server::command_args::present_nullable")]
    vm_kind: Option<Option<String>>,
}

fn withdraw_credentials(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let WithdrawCredentialsParams { withdraw_bindings, vm_kind, .. } =
        match bad_field::decode(params) {
            Ok(params) => params,
            Err(field) => return bad_field::refuse_field(writer, id, field.as_deref()),
        };
    if !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    if !agent_session_start::credentials_admitted(mux, client, &vm_kind) {
        return refuse(writer, id, Refusal::OwnerOnly);
    }
    forward_credential_update(mux, id, writer, None, json!({"withdrawBindings": withdraw_bindings}))
}

fn forward_credential_update(
    mux: &Arc<Mux>,
    id: Option<Value>,
    writer: &MessageWriter,
    surface: Option<SurfaceId>,
    mut params: Value,
) -> bool {
    let Some(socket) = mux.control_clients().agent_sessions.socket() else {
        return refuse(writer, id, Refusal::Unavailable);
    };
    let (worker_mux, worker_writer, worker_id) = (mux.clone(), writer.clone(), id.clone());
    let spawned =
        std::thread::Builder::new().name("mux-agent-credentials".into()).spawn(move || {
            let answer = agent_session_start::connect(&worker_mux, &socket).and_then(|link| {
                // A restart waits for the agent's new process (spawn, initialize, resume).
                let mut reply =
                    link.call("agent/credentials.update", params.clone(), CREDENTIALS_TIMEOUT);
                // The merge-base acpmux only accepted sessionId and env and had no bound chats.
                if params["legacyRefresh"] == true
                    && matches!(&reply, Err(LinkError::Rpc(message, _))
                        if message == "agent/credentials.update takes sessionId and env")
                {
                    if let Some(params) = params.as_object_mut() {
                        params.remove("legacyRefresh");
                    }
                    reply = link.call("agent/credentials.update", params, CREDENTIALS_TIMEOUT);
                }
                link.close();
                reply.map_err(Refusal::of)
            });
            match answer {
                Ok(mut reply) => {
                    if let Some(surface) = surface {
                        let mut fields = reply.as_object().cloned().unwrap_or_default();
                        fields.insert("surface".into(), json!(surface));
                        reply = Value::Object(fields);
                    }
                    ok(&worker_writer, worker_id, reply)
                }
                Err(refusal) => refuse(&worker_writer, worker_id, refusal),
            };
        });
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// Agent restarts between turns.
const CREDENTIALS_TIMEOUT: Duration = Duration::from_secs(60);

/// `agent-session-trust` (agent_session_trust.rs), with the same checks.
fn trust(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let Ok(params) = serde_json::from_value(Value::Object(params)) else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    if !mux.agent_carrier_allowed(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    let Some(socket) = mux.control_clients().agent_sessions.socket() else {
        return refuse(writer, id, Refusal::Unavailable);
    };
    agent_session_trust::trust(mux, client, id, socket, params, writer)
}

/// `agent-session-folders`, trust's checks, no acpmux.
fn folders(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    params: serde_json::Map<String, Value>,
    writer: &MessageWriter,
) -> bool {
    let Ok(params) = serde_json::from_value(Value::Object(params)) else {
        return refuse(writer, id, Refusal::BadRequest);
    };
    if !mux.control_clients().is_unix(client) || mux.is_remote_client(client) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    agent_session_folders::folders(mux, id, params, writer)
}

/// The page router's owner `agent_session.trust` (page_router.rs).
pub(super) fn routed_trust(
    mux: &Arc<Mux>,
    client: u64,
    operation: &str,
    params: serde_json::Map<String, Value>,
) -> Result<Value, crate::resource::ResourceError> {
    agent_session_trust::routed(mux, client, operation, params)
}

fn command_surface(command: &AgentSessionCommand) -> SurfaceId {
    match command {
        AgentSessionCommand::Attach(params) | AgentSessionCommand::Events(params) => params.surface,
        AgentSessionCommand::Prompt(params) => params.surface,
        AgentSessionCommand::Permission(params) => params.surface,
        AgentSessionCommand::Cancel(params)
        | AgentSessionCommand::Detach(params)
        | AgentSessionCommand::Children(params) => params.surface,
        AgentSessionCommand::Fork(params) => params.surface,
        AgentSessionCommand::Side(params) => params.surface,
        AgentSessionCommand::Media(params) => params.surface,
        AgentSessionCommand::Typing(params) => params.surface,
        AgentSessionCommand::View(params) => params.surface,
        AgentSessionCommand::SetModel(params) => params.surface,
        AgentSessionCommand::SetMode(params) => params.surface,
        AgentSessionCommand::SetConfig(params) => params.surface,
        AgentSessionCommand::Login(params) => params.surface,
        AgentSessionCommand::Context(params) => params.surface(),
        AgentSessionCommand::QueueApprove(params) | AgentSessionCommand::QueueDecline(params) => {
            params.surface
        }
        AgentSessionCommand::Btw(params) => params.surface,
    }
}

/// Teammate's bound proxy link.
pub(super) fn proxy_bound(mux: &Mux, client: u64) -> bool {
    proxy::author(mux, client).is_some()
}

/// Owner's share-verb connection (unix, unbound, local) that echoed
/// [`AGENT_SESSION_SHARE_EVENTS_CAPABILITY`]; read per event.
pub(super) fn hears_share_events(mux: &Mux, client: u64) -> bool {
    mux.control_clients().is_unix(client)
        && !mux.is_remote_client(client)
        && !proxy_bound(mux, client)
        && mux.control_clients().supports_capability(client, AGENT_SESSION_SHARE_EVENTS_CAPABILITY)
}

/// A teammate link's frame: [`try_handle`] verbs, else refused.
pub(super) fn handle_bound(
    mux: &Arc<Mux>,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> bool {
    try_handle(mux, client, message, writer).unwrap_or_else(|| {
        let id =
            serde_json::from_str::<Value>(message).ok().and_then(|frame| frame.get("id").cloned());
        refuse(writer, id, proxy::scope_refusal(mux, client))
    })
}

pub(super) fn tab_session(mux: &Mux, surface: SurfaceId) -> Option<String> {
    let runtime = mux.surface(surface)?;
    match mux.conversation_tab_of(&runtime)? {
        ConversationTabRecord::AgentSession { session: Some(session), .. } => Some(session),
        _ => None,
    }
}

/// A teammate reads only `transcript` kinds (`paging.rs`): no drafts or raw protocol;
/// acpmux filters live records the same.
fn teammate_kinds(params: &mut Value) {
    params["kinds"] = json!(["transcript"]);
}

fn page_params(session: &str, params: &PageParams, attach: bool) -> Result<Value, Refusal> {
    let mut out =
        json!({"sessionId": session, "limit": params.limit.unwrap_or(200).clamp(1, MAX_PAGE)});
    if let Some(after) = params.after_seq {
        out.insert("afterSeq", json!(after));
    }
    if let Some(before) = params.before_seq {
        out.insert("beforeSeq", json!(before));
    }
    if let Some(kinds) = &params.kinds {
        let valid = kinds.len() <= MAX_KINDS
            && kinds.iter().all(|kind| {
                (1..=64).contains(&kind.len())
                    && kind.bytes().all(|b| b.is_ascii_lowercase() || b == b'_' || b == b'.')
            });
        if !valid {
            return Err(Refusal::BadRequest);
        }
        out.insert("kinds", json!(kinds));
    }
    if let Some(bytes) = params.max_bytes {
        if bytes == 0 {
            return Err(Refusal::BadRequest);
        }
        out.insert("maxBytes", json!(bytes.min(MAX_PAGE_BYTES as u64)));
    }
    if attach {
        out.insert("eventStream", json!(true));
        // Skip `waitLogs` like `direct.ts` `sendAttach`: a long chat's restore outlasted
        // `CALL_TIMEOUT`, opening empty.
        out.insert("waitLogs", json!(false));
    }
    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn attach(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: PathBuf,
    params: PageParams,
    read_only: bool,
    author: Option<Value>,
    pinned: Option<String>,
    writer: &MessageWriter,
) -> bool {
    let cloud_mobile =
        mux.control_clients().supports_capability(client, CLOUD_MOBILE_CHAT_CAPABILITY);
    let sessions = &mux.control_clients().agent_sessions;
    if let Some(attachment) = sessions.attachment(client, params.surface) {
        if author.is_some() && pinned.as_deref() != Some(attachment.record_session.as_str()) {
            return refuse(writer, id, Refusal::NotShared);
        }
        if attachment.read_only.load(Ordering::Acquire) != read_only {
            return refuse(writer, id, Refusal::ModeConflict);
        }
        // Already attached in the same mode: page only, on the attachment's own link.
        return run_on_worker(mux, attachment, id, AgentSessionCommand::Attach(params), writer);
    }
    let Some(session) = tab_session(mux, params.surface) else {
        return refuse(writer, id, Refusal::UnknownTab);
    };
    // Only the chat `proxy::check` pinned; rebinds refused.
    if author.is_some() && pinned.as_deref() != Some(session.as_str()) {
        return refuse(writer, id, Refusal::NotShared);
    }
    // A side chat is the owner's alone, whoever shares or lists its tab.
    if author.is_some() && sessions.sides.contains(&session) {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    let record_session = session.clone();
    let mut acpmux_params = match page_params(&session, &params, true) {
        Ok(value) => value,
        Err(refusal) => return refuse(writer, id, refusal),
    };
    // Stamp the accepted author; the worker stamps the watch too, surviving disconnect.
    if let Some(author) = &author {
        acpmux_params["_meta"]["acpmux"]["author"] = author.clone();
        // Teammates: transcript only.
        teammate_kinds(&mut acpmux_params);
    }
    {
        let mut state = sessions.lock();
        let key = (client, params.surface);
        if state.reserved.contains(&key) {
            return refuse(writer, id, Refusal::Limit);
        }
        state.reserved.insert(key);
    }
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let surface = params.surface;
    let spawned = std::thread::Builder::new()
        .name("mux-agent-attach".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            connect_and_attach(
                worker_mux,
                client,
                worker_id,
                socket,
                surface,
                record_session,
                acpmux_params,
                read_only,
                cloud_mobile,
                author,
                worker_writer,
            );
        });
    if spawned.is_err() {
        sessions.lock().reserved.remove(&(client, surface));
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// Notifications wait (bounded) until the attach reply queues: none overtakes it, and
/// the reader carrying it never blocks.
#[derive(Default)]
struct ReaderSlot {
    attachment: Option<Arc<Attachment>>,
    early: VecDeque<Inbound>,
    early_bytes: usize,
    overflowed: bool,
    /// Resolved session; other sessions' aren't held.
    session: Option<String>,
}

impl ReaderSlot {
    /// Holds one early notification; false when the attachment is live.
    fn hold(&mut self, inbound: Inbound) -> Result<(), Inbound> {
        if self.attachment.is_some() {
            return Err(inbound);
        }
        if let (Some(session), Inbound::Notification(_, params)) = (&self.session, &inbound)
            && params.get("sessionId").and_then(Value::as_str).is_some_and(|id| id != session)
        {
            return Ok(());
        }
        let bytes = match &inbound {
            Inbound::Notification(method, params) => {
                method.len() + serde_json::to_string(params).map_or(0, |text| text.len())
            }
            Inbound::Closed(_) => 0,
        };
        if self.overflowed
            || self.early.len() >= MAX_EARLY
            || self.early_bytes + bytes > MAX_EARLY_BYTES
        {
            self.overflowed = true;
        } else {
            self.early_bytes += bytes;
            self.early.push_back(inbound);
        }
        Ok(())
    }
}

#[path = "agent_session_media.rs"]
mod media;
#[path = "agent_session_member.rs"]
pub(super) mod member;
#[path = "agent_session_proxy.rs"]
mod proxy;
use media::{media, media_range};
pub use proxy::shares::room::{set_link_share_app_scheme, start_link_share_bridge};
pub(crate) use proxy::shares::{
    TRANSFER_FIELD, abort_transferred_chat_shares, close_chat_shares, close_listed_chat_shares,
    close_unlisted_chat_shares, detach_transferred_chat_shares, finish_transferred_chat_shares,
    freeze_transferred_chat_shares, open_chat_shares, reconcile_transferred_chat_shares,
    stage_transferred_chat_shares,
};

#[cfg(test)]
pub(crate) fn export_transferred_chat_shares(mux: &Mux, session: &str) -> Option<Value> {
    mux.control_clients()
        .agent_sessions
        .link_shares
        .export_for_transfer(mux.session_state_directory().as_deref(), session)
}

#[path = "agent_session_stream.rs"]
mod stream;
pub(crate) use stream::bound_page;
use stream::connect_and_attach;
#[path = "agent_session_call.rs"]
mod call;
use call::call;

/// Runs acpmux waits off-thread; the link bounds concurrency.
fn run_on_worker(
    mux: &Arc<Mux>,
    attachment: Arc<Attachment>,
    id: Option<Value>,
    command: AgentSessionCommand,
    writer: &MessageWriter,
) -> bool {
    // Closed or rebound tabs detach.
    if tab_session(mux, attachment.surface).as_deref() != Some(attachment.record_session.as_str()) {
        mux.control_clients().agent_sessions.remove(&attachment);
        attachment.end(Some("detached"));
        return refuse(writer, id, Refusal::UnknownTab);
    }
    if attachment.read_only.load(Ordering::Acquire)
        && matches!(
            &command,
            AgentSessionCommand::Prompt(_)
                | AgentSessionCommand::Cancel(_)
                | AgentSessionCommand::Permission(_)
                | AgentSessionCommand::Typing(_)
                | AgentSessionCommand::Fork(_)
                | AgentSessionCommand::Side(_)
                | AgentSessionCommand::SetModel(_)
                | AgentSessionCommand::SetMode(_)
                | AgentSessionCommand::SetConfig(_)
                | AgentSessionCommand::Login(_)
                | AgentSessionCommand::Context(_)
                | AgentSessionCommand::QueueApprove(_)
                | AgentSessionCommand::QueueDecline(_)
                | AgentSessionCommand::Btw(_)
        )
    {
        return refuse(writer, id, Refusal::ReadOnly);
    }
    // Authors never set model, mode or options (a mode can stop asking before acting on the
    // owner's machine), sign in, or read context. A side question approves reads unasked, and
    // would widen the Cloud mobile Web policy.
    if (attachment.author.is_some()
        && matches!(
            &command,
            AgentSessionCommand::SetModel(_)
                | AgentSessionCommand::SetMode(_)
                | AgentSessionCommand::SetConfig(_)
                | AgentSessionCommand::Login(_)
                | AgentSessionCommand::Context(_)
                | AgentSessionCommand::Btw(_)
        ))
        || (attachment.cloud_mobile && matches!(&command, AgentSessionCommand::Btw(_)))
    {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    // Teammates never answer host asks (design section 7) nor, without presence, type or
    // view; a guest's carry its author.
    let guest = attachment.author.as_ref().is_some_and(proxy::is_guest);
    // Members' presence carries their author.
    let member = attachment.author.as_ref().is_some_and(proxy::is_member);
    // Teammates binding with presence (`labs.chatMultiplayer`, 1b) too.
    let teammate_presence = attachment.author.is_some()
        && !guest
        && !member
        && mux.control_clients().agent_sessions.proxy_presence(attachment.client);
    // Owner only (acpmux also refuses).
    if attachment.author.is_some()
        && matches!(
            &command,
            AgentSessionCommand::Permission(_)
                | AgentSessionCommand::QueueApprove(_)
                | AgentSessionCommand::QueueDecline(_)
        )
    {
        return refuse(writer, id, if member { Refusal::OwnerOnly } else { Refusal::NotTrusted });
    }
    if attachment.author.is_some()
        && (!(guest || member || teammate_presence)
            || matches!(&command, AgentSessionCommand::Permission(_)))
        && matches!(
            &command,
            AgentSessionCommand::Permission(_)
                | AgentSessionCommand::Typing(_)
                | AgentSessionCommand::View(_)
        )
    {
        return refuse(writer, id, Refusal::NotTrusted);
    }
    // A cancel is a notification on the link and never waits.
    if let AgentSessionCommand::Cancel(_) = command {
        let sent = attachment
            .while_shared(|| {
                attachment
                    .link
                    .notify(
                        "session/cancel",
                        attachment.stamp(json!({"sessionId": attachment.session})),
                    )
                    .map_err(Refusal::of)
            })
            .and_then(|sent| sent);
        return match sent {
            Ok(()) => ok(writer, id, json!({})),
            Err(refusal) => refuse(writer, id, refusal),
        };
    }
    if attachment.calls.fetch_add(1, Ordering::AcqRel) >= MAX_CALLS {
        attachment.calls.fetch_sub(1, Ordering::AcqRel);
        return refuse(writer, id, Refusal::Limit);
    }
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let worker = attachment.clone();
    let spawned = std::thread::Builder::new()
        .name("mux-agent-call".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            let result = call(&worker, command);
            worker.calls.fetch_sub(1, Ordering::AcqRel);
            // A teammate's answer goes out only while its tab still shows the shared chat.
            let replied = worker.while_shared(|| match result {
                Ok(data) => ok(&worker_writer, worker_id.clone(), data),
                Err(refused) => refused.send(&worker_writer, worker_id.clone()),
            });
            if let Err(refusal) = replied {
                refuse(&worker_writer, worker_id, refusal);
            }
        });
    if spawned.is_err() {
        attachment.calls.fetch_sub(1, Ordering::AcqRel);
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// `session/set_model|mode|config_option` with pinned `sessionId`, if `valid`.
fn setting(
    attachment: &Attachment,
    valid: bool,
    method: &str,
    mut params: Value,
) -> Result<Value, Refusal> {
    if !valid {
        return Err(Refusal::BadRequest);
    }
    params.insert("sessionId", json!(attachment.session));
    attachment.link.call(method, attachment.stamp(params), CALL_TIMEOUT).map_err(Refusal::of)
}

/// Content only, no routing; order kept.
fn valid_prompt_block(block: &Value) -> bool {
    let Some(object) = block.as_object() else { return false };
    let nonempty =
        |key| block.get(key).and_then(Value::as_str).is_some_and(|s| !s.trim().is_empty());
    let allowed: &[&str] = match block.get("type").and_then(Value::as_str) {
        Some("text") if block.get("text").is_some_and(Value::is_string) => {
            if block.get("_meta").is_some_and(|meta| meta != &json!({"cmux": {"pasted": true}})) {
                return false;
            }
            &["type", "text", "_meta"]
        }
        Some("image" | "audio" | "document") if nonempty("mimeType") && nonempty("data") => {
            &["type", "mimeType", "data", "name"]
        }
        Some("resource_link") if nonempty("uri") => &["type", "uri", "name"],
        _ => return false,
    };
    object.keys().all(|key| allowed.contains(&key.as_str()))
        && block.get("name").is_none_or(Value::is_string)
}

/// A prompt id as the attach verbs take it: 1 to 128 of `[A-Za-z0-9_-]`.
fn valid_prompt_id(prompt_id: &str) -> bool {
    (1..=128).contains(&prompt_id.len())
        && prompt_id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Answers once acpmux records the prompt; not at turn end.
fn prompt(
    attachment: &Attachment,
    prompt_id: String,
    text: Option<String>,
    content: Option<Vec<Value>>,
    steer: bool,
) -> Result<Value, Refused> {
    if !valid_prompt_id(&prompt_id) {
        return Err(Refusal::BadRequest.into());
    }
    let blocks = match (text, content) {
        (Some(text), None) if !text.trim().is_empty() && text.len() <= MAX_PROMPT_BYTES => {
            vec![json!({"type": "text", "text": text})]
        }
        (None, Some(blocks)) if !blocks.is_empty() && blocks.iter().all(valid_prompt_block) => {
            blocks
        }
        _ => return Err(Refusal::BadRequest.into()),
    };
    if blocks.iter().all(|block| {
        block["type"] == "text" && block["text"].as_str().is_some_and(|text| text.trim().is_empty())
    }) {
        return Err(Refusal::BadRequest.into());
    }
    // Authors: text only, no host files.
    if attachment.author.is_some() && blocks.iter().any(|block| block["type"] != "text") {
        return Err(Refusal::NotTrusted.into());
    }
    submit_steering_prompt(attachment, &attachment.session, blocks, prompt_id, steer)
}

/// Answers on `_acpmux/prompt_accepted`, else refuses: never reported sent untaken.
fn submit_prompt(
    attachment: &Attachment,
    session: &str,
    blocks: Vec<Value>,
    prompt_id: String,
) -> Result<Value, Refused> {
    submit_steering_prompt(attachment, session, blocks, prompt_id, false)
}

/// [`submit_prompt`], steering (`agent-session-steer-v1`).
fn submit_steering_prompt(
    attachment: &Attachment,
    session: &str,
    blocks: Vec<Value>,
    prompt_id: String,
    steer: bool,
) -> Result<Value, Refused> {
    // Acceptance + request's reply: a refused prompt only errors; dropping it timed
    // out the phone (cloud-start-matrix, run 43626610988).
    let (sender, receiver) = std::sync::mpsc::sync_channel(2);
    {
        let mut prompts = attachment.prompts.lock().unwrap_or_else(|e| e.into_inner());
        if prompts.len() >= MAX_CALLS || prompts.contains_key(&prompt_id) {
            return Err(Refusal::Limit.into());
        }
        prompts.insert(prompt_id.clone(), sender.clone());
    }
    let mut params = json!({
        "sessionId": session,
        "prompt": blocks,
        "_meta": {"acpmux": {"promptId": prompt_id}},
    });
    // Cloud mobile keeps the Web asking policy; typed path only, never from the phone.
    if attachment.cloud_mobile {
        if let Some(meta) = params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
            meta.insert("via".to_owned(), json!("cloud-mobile"));
            // Admitted phone (owner_phone.rs): D13, no Full access (RFD 0135 gate 4).
            #[cfg(unix)]
            if let Some(device) =
                attachment.mux.upgrade().and_then(|mux| mux.owner_phone(attachment.client))
            {
                meta.insert(
                    "ownerPhone".to_owned(),
                    json!({"device": device, "fullAccess": false}),
                );
            }
        }
    }
    // Owner and members steer; guests queue.
    let guest = attachment.author.as_ref().is_some_and(proxy::is_guest);
    if steer
        && !guest
        && let Some(meta) = params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
    {
        meta.insert("steer".to_owned(), json!(true));
    }
    // Its echo ends a wake; armed early, records may beat acceptance.
    attachment.arm_echo();
    // Listen for the reply only until acceptance, so queued prompts free call slots; at most
    // [`MAX_CALLS`].
    let sent = attachment
        .while_shared(|| {
            attachment
                .link
                .send_replying_to("session/prompt", attachment.stamp(params), sender)
                .map_err(Refusal::of)
        })
        .and_then(|sent| sent);
    let request = match sent {
        Ok(request) => request,
        Err(refusal) => {
            attachment.prompts.lock().unwrap_or_else(|e| e.into_inner()).remove(&prompt_id);
            attachment.disarm_echo();
            return Err(refusal.into());
        }
    };
    let heard = receiver.recv_timeout(PROMPT_ACCEPT_TIMEOUT);
    attachment.link.forget(request);
    attachment.prompts.lock().unwrap_or_else(|e| e.into_inner()).remove(&prompt_id);
    match heard {
        // The acceptance, or the turn's own result when it ended before one was seen.
        Ok(Ok(accepted)) => Ok(json!({
            "prompt_id": prompt_id,
            "turn_id": accepted.get("turnId").cloned().unwrap_or(Value::Null),
            "queued": accepted.get("queued").cloned().unwrap_or(json!(false)),
            // acpmux's state; null if older.
            "state": accepted.get("state").cloned().unwrap_or(Value::Null),
            // Missing marker: Talk guests await owner.
            "awaiting_owner": accepted.get("awaitingOwner").and_then(Value::as_bool)
                .unwrap_or_else(|| attachment.author.as_ref().is_some_and(|author|
                    proxy::is_guest(author) && author.get("role").and_then(Value::as_str) != Some("drive"))),
        })),
        Ok(Err(error)) => Err(Refused::of_prompt(error)),
        Err(_) => Err(Refusal::Timeout.into()),
    }
}

/// Prompt refusal with acpmux's `data.reason` (`remote.local_claude_session`) if any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Refused {
    pub(super) refusal: Refusal,
    pub(super) reason: Option<String>,
}

impl From<Refusal> for Refused {
    fn from(refusal: Refusal) -> Self {
        Self { refusal, reason: None }
    }
}

impl Refused {
    /// Passes on acpmux's short code, never its message.
    fn of_prompt(error: LinkError) -> Self {
        let reason = match &error {
            LinkError::Rpc(_, data) => data.get("reason").and_then(Value::as_str).filter(|code| {
                (1..=64).contains(&code.len())
                    && code.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            }),
            _ => None,
        };
        Self { reason: reason.map(str::to_owned), refusal: Refusal::of(error) }
    }

    /// Reply to `id`, reason in text and `data.reason`.
    fn send(self, writer: &MessageWriter, id: Option<Value>) -> bool {
        let Some(reason) = self.reason else { return refuse(writer, id, self.refusal) };
        send_response(
            writer,
            Response {
                id,
                ok: false,
                data: Some(json!({"reason": reason})),
                error: Some(format!("{} ({reason})", self.refusal.message())),
                error_code: Some(self.refusal.code().to_string()),
                error_delivery: None,
            },
        )
    }
}

fn ok(writer: &MessageWriter, id: Option<Value>, data: Value) -> bool {
    send_response(
        writer,
        Response {
            id,
            ok: true,
            data: Some(data),
            error: None,
            error_code: None,
            error_delivery: None,
        },
    )
}

fn refuse(writer: &MessageWriter, id: Option<Value>, refusal: Refusal) -> bool {
    send_response(
        writer,
        Response {
            id,
            ok: false,
            data: None,
            error: Some(refusal.message().to_string()),
            error_code: Some(refusal.code().to_string()),
            error_delivery: None,
        },
    )
}

/// Refusal with typed `data` (`needs_keyed_start`); `refused` names the reason.
fn refuse_with_data(
    writer: &MessageWriter,
    id: Option<Value>,
    refusal: Refusal,
    data: Value,
) -> bool {
    send_response(
        writer,
        Response {
            id,
            ok: false,
            error: Some(refusal_text(refusal, &data)),
            data: Some(data),
            error_code: Some(refusal.code().to_string()),
            error_delivery: None,
        },
    )
}

/// `refused` names `data.reason`, `data.step` (`StartTimings::at`); bad requests
/// `data.field` ([`bad_field`]); others keep their own text.
fn refusal_text(refusal: Refusal, data: &Value) -> String {
    let text = |key: &str| data.get(key).and_then(Value::as_str);
    match (refusal, text("reason"), text("field")) {
        (Refusal::Refused, reason, _) if text("step").is_some() || reason.is_some() => {
            let mut out = refusal.message().to_string();
            if let Some(reason) = reason {
                out.push_str(&format!(" ({reason})"));
            }
            if let Some(step) = text("step") {
                out.push_str(&format!(" at {step}"));
            }
            out
        }
        (Refusal::BadRequest, _, Some(field)) => format!("{} (field: {field})", refusal.message()),
        // The phase acpmux went away or went quiet in (the start's `data.step`).
        (Refusal::Unavailable | Refusal::Timeout, _, _) if text("step").is_some() => {
            format!("{} at {}", refusal.message(), text("step").unwrap_or_default())
        }
        _ => refusal.message().to_string(),
    }
}

impl Mux {
    /// acpmux socket (as `cmux acp`); none: no `agent-session-attach-v1`, verbs refused.
    pub fn set_acpmux_socket(&self, socket: Option<PathBuf>) {
        self.control_clients().agent_sessions.set_socket(socket);
    }

    /// A socket path resolved. A dead socket answers `agent_session.unavailable`: acpmux
    /// runs on its own schedule.
    pub(crate) fn serves_agent_session_attach(&self) -> bool {
        self.control_clients().agent_sessions.socket().is_some()
    }

    /// Starts acpmux (`cmux acp daemon start`); none: `agent_session.acpmux_unavailable`.
    pub fn set_acpmux_starter(&self, starter: Option<AcpmuxStarter>) {
        self.control_clients().agent_sessions.starts.set_starter(starter);
    }

    /// Reads machine kind per start; unset: `agent_session.host_unverified`.
    pub fn set_agent_start_host(&self, host: AgentStartHostSource) {
        self.control_clients().agent_sessions.starts.set_host(host);
    }

    /// As attach; no starter needs acpmux running.
    pub(crate) fn serves_agent_session_start(&self) -> bool {
        self.serves_agent_session_attach()
    }

    pub(super) fn endpoint_start_harnesses(&self) -> &[&'static str] {
        self.control_clients().agent_sessions.starts.endpoint_harnesses()
    }

    /// Starts any agent on owner word: Cloud VM, no team evidence. Else no
    /// `agent-session-start-owner-cloud-v1`; Codex/opencode can't send.
    pub(crate) fn serves_owner_cloud_start(&self) -> bool {
        self.serves_agent_session_start()
            && self.control_clients().agent_sessions.starts.owner_cloud(true)
    }
}

#[cfg(test)]
#[path = "agent_session_attach_unsent_tests.rs"]
mod unsent_tests;

#[cfg(test)]
#[path = "agent_session_attach_unknown_params_tests.rs"]
mod unknown_params_tests;
