//! The acpmux JSON-RPC surface as one registry: every method and
//! notification name, and for the typed ones the serde types of their
//! params, result or payload. `ir()` emits it as `spec/acpmux-protocol.json`
//! (JSON Schema 2020-12 subschemas from schemars); the web generates its
//! types and typed client from that file (`webviews/scripts/acpmux-protocol-codegen.ts`).
//!
//! A method whose types are not declared yet is listed with `params` and
//! `result` of `true` (any JSON), so the registry names the whole surface.
//! Tests fail when the committed IR is stale or when the dispatcher serves
//! a name this registry lacks (`protocol/tests.rs`).

pub mod auth;
pub mod composer_status;
pub mod events;
pub mod here;
pub mod inventory;
pub mod mailbox;
pub mod params;
pub mod peer_state;
pub mod permission;
pub mod presence;
pub mod process;
pub mod range;
pub mod session;
mod session_changes;
pub mod signature;
pub mod sync;
/// Outbound extension for Codex and OpenCode. Never a client-callable hub method.
pub(crate) const SESSION_STEERING: &str = "_session/steering";
/// The `_meta.acpmux` field of `session/new` that asks for a mode that asks the person
/// (`hub/require_asking.rs`).
pub const REQUIRE_ASKING_FIELD: &str = "requireAsking";
/// The `_meta.acpmux` field of `session/new` that keys a create (`hub/create_key.rs`).
pub const CREATE_KEY_FIELD: &str = "createKey";

#[cfg(all(test, acpmux_tests_rest))]
mod tests;

#[cfg(any(test, feature = "protocol-ir"))]
use std::collections::BTreeMap;

#[cfg(any(test, feature = "protocol-ir"))]
use schemars::JsonSchema;
#[cfg(any(test, feature = "protocol-ir"))]
use schemars::generate::{SchemaGenerator, SchemaSettings};
#[cfg(any(test, feature = "protocol-ir"))]
use serde_json::Map;
use serde_json::{Value, json};

#[cfg(any(test, feature = "protocol-ir"))]
use crate::rpc::method;

/// The IR format version. Bump on a change to the IR's own shape.
pub const IR_VERSION: &str = "1";

/// The wire ABI this build speaks, sent at initialize as `_meta.acpmux.abi` (hq RFD 0178, build 3).
/// It is the newest revision in `spec/acpmux-abi.compat.json`, the cmux-api-compat gate's file:
/// it goes up only when a gated break adds a revision there, never for an additive change.
/// Additive changes are announced by `features` and `capabilities` instead. A peer that sends no
/// `abi` is read as 0 ([`peer_abi`]): an older build that degrades, never an error.
/// `protocol::tests::abi_is_the_compat_files_newest_revision` keeps the two equal.
pub const ABI: u32 = 5;

/// The ABI a peer's initialize reply or hello names in `_meta.acpmux.abi`; 0 when it names none
/// (a build from before the field), so callers degrade instead of failing.
pub fn peer_abi(init: &Value) -> u32 {
    init.pointer("/_meta/acpmux/abi")
        .and_then(Value::as_u64)
        .and_then(|abi| u32::try_from(abi).ok())
        .unwrap_or(0)
}

/// Who sends a message, and whether it is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A client asks the daemon and gets a result.
    Request,
    /// A client tells the daemon; no answer (`session/cancel`).
    ClientNotification,
    /// The daemon tells clients; no answer.
    Notification,
    /// The daemon asks a client and gets a result (`session/request_permission`).
    ServerRequest,
    /// Handled inside a client or its host relay, never sent to the daemon.
    ClientLocal,
}

#[cfg(any(test, feature = "protocol-ir"))]
impl Kind {
    fn as_str(self) -> &'static str {
        match self {
            Kind::Request => "request",
            Kind::ClientNotification => "client_notification",
            Kind::Notification => "notification",
            Kind::ServerRequest => "server_request",
            Kind::ClientLocal => "client_local",
        }
    }
}

/// `_acpmux/protocol` takes no params.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(deny_unknown_fields))]
pub struct ProtocolParams {}

/// The sender and receiver projection of a persisted session-to-session message.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct MessageEvent {
    pub at: u64,
    pub message_id: String,
    pub sender: MessageSender,
    pub session_id: String,
    pub text: String,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct MessageSender {
    /// The sender's given name (`session_handle.rs`), shown first: "Mango · HOST/NAME".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    pub name: String,
    pub session_id: String,
}

/// What `_acpmux/protocol` answers: `ir()`, built once per daemon run.
pub fn served() -> &'static Value {
    static IR: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    IR.get_or_init(ir)
}

#[cfg(not(any(test, feature = "protocol-ir")))]
static PACKED_PROTOCOL_IR: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../spec/acpmux-protocol.json"));

/// The committed protocol IR (`spec/acpmux-protocol.json`), zstd-compressed in
/// release builds so shipping binaries omit `schemars` and ~2,000 generated
/// `JsonSchema` functions. `protocol_ir_is_current` and `acpmux-protocol-ir --check`
/// prove this matches the live `schemars` generator byte for byte.
#[cfg(not(any(test, feature = "protocol-ir")))]
pub fn ir_text() -> String {
    PACKED_PROTOCOL_IR.inflate()
}

/// The protocol IR document (`{version, methods[], types{}}`), parsed from the
/// packed `spec/acpmux-protocol.json` in shipping builds.
#[cfg(not(any(test, feature = "protocol-ir")))]
pub fn ir() -> Value {
    serde_json::from_str(&ir_text()).unwrap_or(Value::Null)
}

#[cfg(any(test, feature = "protocol-ir"))]
type SchemaFn = fn(&mut SchemaGenerator) -> schemars::Schema;

/// One registry entry.
#[cfg(any(test, feature = "protocol-ir"))]
#[derive(Clone, Copy)]
pub struct MethodDecl {
    pub name: &'static str,
    pub kind: Kind,
    /// Standard ACP, passed through to the session's agent.
    pub acp: bool,
    /// `None`: not declared yet (any JSON).
    pub params: Option<SchemaFn>,
    /// `None`: not declared yet, or a notification.
    pub result: Option<SchemaFn>,
}

#[cfg(any(test, feature = "protocol-ir"))]
fn schema_of<T: JsonSchema>(generator: &mut SchemaGenerator) -> schemars::Schema {
    generator.subschema_for::<T>()
}

#[cfg(any(test, feature = "protocol-ir"))]
const fn untyped(name: &'static str, kind: Kind) -> MethodDecl {
    MethodDecl { name, kind, acp: false, params: None, result: None }
}

#[cfg(any(test, feature = "protocol-ir"))]
const fn acp(name: &'static str, kind: Kind) -> MethodDecl {
    MethodDecl { name, kind, acp: true, params: None, result: None }
}

#[cfg(any(test, feature = "protocol-ir"))]
fn request<P: JsonSchema, R: JsonSchema>(name: &'static str) -> MethodDecl {
    MethodDecl {
        name,
        kind: Kind::Request,
        acp: false,
        params: Some(schema_of::<P>),
        result: Some(schema_of::<R>),
    }
}

#[cfg(any(test, feature = "protocol-ir"))]
fn notification<P: JsonSchema>(name: &'static str) -> MethodDecl {
    MethodDecl {
        name,
        kind: Kind::Notification,
        acp: false,
        params: Some(schema_of::<P>),
        result: None,
    }
}

/// A method whose params are the closed key set `P` (`params.rs`) and whose result is not
/// declared yet.
#[cfg(any(test, feature = "protocol-ir"))]
fn keyed<P: JsonSchema>(name: &'static str, kind: Kind) -> MethodDecl {
    MethodDecl { name, kind, acp: false, params: Some(schema_of::<P>), result: None }
}

/// [`keyed`] for a standard ACP method.
#[cfg(any(test, feature = "protocol-ir"))]
fn acp_keyed<P: JsonSchema>(name: &'static str, kind: Kind) -> MethodDecl {
    MethodDecl { name, kind, acp: true, params: Some(schema_of::<P>), result: None }
}

/// Every method and notification acpmux serves or sends, in wire-name order
/// within each group.
#[cfg(any(test, feature = "protocol-ir"))]
pub fn registry() -> Vec<MethodDecl> {
    use Kind::*;
    use mailbox::*;
    use permission::*;
    use process::*;
    use session::*;
    vec![
        // Standard ACP.
        acp_keyed::<params::InitializeParams>(method::INITIALIZE, Request),
        acp(method::AUTHENTICATE, Request),
        acp_keyed::<params::SessionNewParams>(method::SESSION_NEW, Request),
        acp(method::SESSION_LOAD, Request),
        acp(method::SESSION_RESUME, Request),
        acp(method::SESSION_LIST, Request),
        acp(method::SESSION_FORK, Request),
        acp(method::SESSION_CLOSE, Request),
        acp(method::SESSION_DELETE, Request),
        acp_keyed::<params::SessionPromptParams>(method::SESSION_PROMPT, Request),
        acp_keyed::<params::SessionCancelParams>(method::SESSION_CANCEL, ClientNotification),
        acp_keyed::<params::SessionSetModeParams>(method::SESSION_SET_MODE, Request),
        acp_keyed::<params::SessionSetModelParams>(method::SESSION_SET_MODEL, Request),
        acp_keyed::<params::SessionSetConfigOptionParams>(
            method::SESSION_SET_CONFIG_OPTION,
            Request,
        ),
        acp(method::SESSION_UPDATE, Notification),
        acp(method::SESSION_REQUEST_PERMISSION, ServerRequest),
        acp(method::CANCEL_REQUEST, ClientNotification),
        // acpmux's own, in the session/ space: each session's dot glyph.
        request::<signature::SignatureParams, signature::SignatureResult>(
            method::SESSION_SIGNATURE,
        ),
        // Which of the connection's requests still run (server/in_flight.rs `states`).
        untyped(method::MUX_REQUEST_STATE, Request),
        // ACP extensions acpmux names in the acp.* space.
        request::<ForkParams, Value>(method::ACP_SESSION_FORK),
        keyed::<params::TrustGetParams>(method::ACP_TRUST_GET, Request),
        keyed::<params::TrustSetParams>(method::ACP_TRUST_SET, Request),
        untyped("catalog.get", Request),
        untyped("catalog.refresh", Request),
        untyped("catalog.changed", Notification),
        // First-request transport upgrade, answered before framed v2 traffic.
        untyped(method::MUX_V2, Request),
        // First-request pipe to another machine's cmux-tui remote daemon (cmux_tui_service.rs).
        untyped(method::MUX_REMOTE_PIPE, Request),
        // The pipe host's redial of a pipe it holds: a pipe this daemon does not hold.
        untyped(crate::remote_circuit::METHOD, Request),
        // Embedded tailnet controls (also report not_built in unsupported builds).
        untyped(method::MUX_TAILNET_JOIN, Request),
        untyped(method::MUX_TAILNET_LOGIN, Request),
        untyped(method::MUX_TAILNET_LOGOUT, Request),
        untyped(method::MUX_TAILNET_START, Request),
        untyped(method::MUX_TAILNET_STATE, Request),
        // Its params and answer are cmux_tailnet_front's versioned PlacementMessage and
        // PlacementReply (their own lockstep tests).
        untyped(method::MUX_TAILNET_PLACEMENT, Request),
        // Sessions.
        keyed::<params::StatusParams>(method::MUX_STATUS, Request),
        // The live perf commentator (perf_watch.rs).
        untyped(method::MUX_PERF, Request),
        // The app's and webviews' own trace spans, written to the daemon's trace sink (perf_trace.rs).
        untyped(crate::perf_trace::METHOD_SPANS, Request),
        untyped(crate::perf_trace::METHOD_STATUS, Request),
        // Each caller's requests over a recent window (caller_stats.rs).
        untyped(method::MUX_CALLERS, Request),
        // The felt-latency histograms (cmux-felt).
        untyped(method::MUX_FELT_SNAPSHOT, Request),
        untyped(method::MUX_CONTEXT, Request),
        untyped(method::MUX_CONTEXT_OVERRIDE, Request),
        // Cloud whole-machine turn fencing. These methods are served by the
        // daemon's request dispatcher and intentionally use untyped envelopes
        // while the owner capability payload remains private to Cloud clients.
        untyped(method::AGENT_SESSION_TURN_PREPARE, Request),
        untyped(method::AGENT_SESSION_TURN_ABANDON, Request),
        // Scoped Cloud trigger chat operations.
        untyped(method::TRIGGER_CHAT_ENSURE, Request),
        untyped(method::TRIGGER_CHAT_SEND, Request),
        untyped(method::TRIGGER_CHAT_STATUS, Request),
        // Start a local issue fix from a GitHub URL in a new worktree.
        untyped(method::CHAT_FIX_FROM_LINK_PREPARE, Request),
        untyped(method::CHAT_FIX_FROM_LINK, Request),
        request::<SessionsParams, SessionsResult>(method::MUX_SESSIONS),
        request::<session::UsageParams, session::UsageResult>(method::MUX_USAGE),
        request::<events::AttachParams, events::AttachResult>(method::MUX_ATTACH),
        request::<events::SessionRef, events::Done>(method::MUX_DETACH),
        request::<events::ViewParams, events::ViewDone>(method::MUX_VIEW),
        request::<presence::TypingParams, events::Done>(method::MUX_TYPING),
        request::<presence::LiveParams, presence::LiveResult>(method::MUX_LIVE),
        request::<presence::LiveListParams, presence::LiveListResult>(method::MUX_LIVE_LIST),
        request::<presence::RoomsParams, presence::RoomsResult>(method::MUX_ROOMS),
        request::<presence::FollowParams, presence::FollowResult>(method::MUX_FOLLOW),
        request::<here::HereBeatParams, here::HereBeatDone>(method::MUX_HERE_BEAT),
        request::<here::HereParams, here::HereResult>(method::MUX_HERE),
        request::<sync::SyncPullParams, sync::SyncPullResult>(method::MUX_SYNC_PULL),
        request::<sync::SyncPushParams, sync::SyncPushDone>(method::MUX_SYNC_PUSH),
        request::<events::MarkUnreadParams, events::Done>(method::MUX_MARK_UNREAD),
        request::<events::SessionRef, events::Done>(method::MUX_MARK_READ),
        request::<events::PinParams, session::SessionSummary>(method::MUX_PIN),
        request::<events::SeenParams, events::SeenDone>(method::MUX_SEEN),
        request::<events::WatchParams, session::SessionsResult>(method::MUX_WATCH),
        untyped(method::MUX_RENAME, Request),
        untyped(method::MUX_SUCCEED, Request),
        untyped(method::MUX_ROLE, Request),
        untyped(method::MUX_REGISTER, Request),
        untyped(method::MUX_INBOX_RELAY, Request),
        untyped(method::MUX_OFFER_SESSION, Request),
        keyed::<params::OfferRespondParams>(method::MUX_OFFER_RESPOND, Request),
        // Sub-sessions (`server/subsessions.rs`).
        untyped(method::MUX_SUBSESSION_ANSWER, Request),
        untyped(method::MUX_SUBSESSION_GET, Request),
        keyed::<params::SubsessionLimitsParams>(method::MUX_SUBSESSION_LIMITS, Request),
        untyped(method::MUX_SUBSESSION_LIST, Request),
        untyped(method::MUX_SUBSESSION_RETRY, Request),
        untyped(method::MUX_SUBSESSION_SEND, Request),
        untyped(method::MUX_SUBSESSION_START, Request),
        untyped(method::MUX_SUBSESSION_STOP, Request),
        // Model races (`server/races.rs`).
        untyped(method::MUX_RACE_CANCEL, Request),
        untyped(method::MUX_RACE_GET, Request),
        untyped(method::MUX_RACE_LIST, Request),
        untyped(method::MUX_RACE_START, Request),
        untyped(method::MUX_RACE_STATS, Request),
        // Forum announcements (`server/forum.rs`).
        untyped(method::MUX_FORUM_ACK, Request),
        untyped(method::MUX_FORUM_ANNOUNCE, Request),
        untyped(method::MUX_FORUM_POST, Request),
        untyped(method::MUX_FORUM_REPLY, Request),
        keyed::<params::ForumRulesParams>(method::MUX_FORUM_RULES, Request),
        untyped(method::MUX_FORUM_SEARCH, Request),
        keyed::<params::SetToolsParams>(method::MUX_SET_TOOLS, Request),
        untyped(method::MUX_SET_DIRECTORIES, Request),
        untyped(method::MUX_PROJECT_NEW, Request),
        keyed::<params::McpReconnectParams>(method::MUX_MCP_RECONNECT, Request),
        keyed::<params::SubagentStopParams>(method::MUX_SUBAGENT_STOP, Request),
        keyed::<params::SubagentTranscriptParams>(method::MUX_SUBAGENT_TRANSCRIPT, Request),
        keyed::<params::SubagentListParams>(method::MUX_SUBAGENT_LIST, Request),
        keyed::<params::NativeHistoryParams>(method::MUX_NATIVE_HISTORY, Request),
        untyped(method::MUX_WORKFLOWS, Request),
        keyed::<params::AppReplyParams>(method::MUX_APP_REPLY, Request),
        untyped(method::MUX_STATS, Request),
        untyped(method::MUX_LEDGER, Request),
        untyped(method::MUX_TEAM_AUDIT, Request),
        untyped(method::MUX_WORKSPACE_PURGE, Request),
        untyped(method::MUX_REVIEW_QUEUE, Request),
        untyped(method::MUX_REVIEW_VERDICT, Request),
        untyped(method::MUX_AUDIT, Request),
        untyped(method::MUX_GITHUB_ACTION, Request),
        untyped(method::MUX_GITHUB_APP_LEASE, Request),
        untyped(method::MUX_GITHUB_REST, Request),
        keyed::<params::BookmarkGetParams>(method::MUX_BOOKMARK_GET, Request),
        keyed::<params::BookmarkSetParams>(method::MUX_BOOKMARK_SET, Request),
        // Saved prompts (`prompts.rs`).
        keyed::<params::PromptsListParams>(method::MUX_PROMPTS_LIST, Request),
        keyed::<params::PromptsSaveParams>(method::MUX_PROMPTS_SAVE, Request),
        keyed::<params::PromptsDeleteParams>(method::MUX_PROMPTS_DELETE, Request),
        // Stashed drafts (`stash.rs`).
        keyed::<params::StashListParams>(method::MUX_STASH_LIST, Request),
        keyed::<params::StashPushParams>(method::MUX_STASH_PUSH, Request),
        keyed::<params::StashGetParams>(method::MUX_STASH_GET, Request),
        keyed::<params::StashDropParams>(method::MUX_STASH_DROP, Request),
        keyed::<params::StashMoveParams>(method::MUX_STASH_MOVE, Request),
        keyed::<params::MemoryResolveParams>(method::MUX_MEMORY_RESOLVE, Request),
        keyed::<params::AgentHomeParams>(method::MUX_AGENT_HOME, Request),
        keyed::<params::AgentHomeResolveParams>(method::MUX_AGENT_HOME_RESOLVE, Request),
        keyed::<params::PullRequestActionParams>(method::MUX_PULL_REQUEST_ACTION, Request),
        untyped(method::MUX_PROMPT_WITHDRAW, Request),
        untyped(method::MUX_INBOX_DIGEST, Request),
        untyped(method::MUX_SEND_QUEUE, Request),
        untyped(method::MUX_SEND_STATUS, Request),
        untyped(method::MUX_SEND_HOP, Request),
        untyped(method::MUX_MESH_CONTROL, Request),
        // The hub asks a session's agent adapter (claude_stdio, the Codex bridge).
        untyped(method::MUX_STEP_NOW, Request),
        untyped(method::MUX_STEER_WITHDRAW, Request),
        keyed::<params::AgentPairResumeParams>(method::MUX_AGENT_PAIR_RESUME, Request),
        keyed::<params::AgentHoldParams>(method::MUX_AGENT_HOLD, Request),
        request::<RetryParams, RetryResult>(method::MUX_RETRY),
        request::<auth::SessionAuthParams, auth::SessionAuthResult>(method::MUX_SESSION_AUTH),
        keyed::<params::ProcessListParams>(method::MUX_PROCESS_LIST, Request),
        keyed::<params::ProcessTailParams>(method::MUX_PROCESS_TAIL, Request),
        keyed::<params::ProcessKillParams>(method::MUX_PROCESS_KILL, Request),
        untyped(method::MUX_PROCESS_CENSUS, Request),
        untyped(method::MUX_BG_START, Request),
        untyped(method::MUX_BG_LIST, Request),
        untyped(method::MUX_BG_OUTPUT, Request),
        untyped(method::MUX_BG_STOP, Request),
        untyped(method::MUX_WAIT_PARK, Request),
        untyped(method::MUX_WAIT_UNPARK, Request),
        untyped(method::MUX_BG_REARM, Request),
        untyped(method::MUX_RUN_ELSEWHERE_PLAN, Request),
        untyped(method::MUX_RUN_ELSEWHERE_START, Request),
        untyped(method::MUX_GOAL_SET, Request),
        untyped(method::MUX_GOAL_UPDATE, Request),
        untyped(method::MUX_GOAL_GET, Request),
        untyped(method::ARTIFACT_CREATE, Request),
        untyped(method::ARTIFACT_UPDATE, Request),
        untyped(method::ARTIFACT_LIST, Request),
        untyped(method::ARTIFACT_GET, Request),
        untyped(method::ARTIFACT_DELETE, Request),
        untyped(method::ARTIFACT_EXPORT, Request),
        untyped(method::MUX_HISTORY_READ, Request),
        untyped(method::MUX_SURGERY, Request),
        untyped(method::MUX_PLAN_BUILD, Request),
        untyped(method::MUX_PLAN_COMPARE, Request),
        untyped(method::MUX_PLAN_KEEP, Request),
        request::<ProcessBackgroundParams, ProcessBackgroundResult>(method::MUX_PROCESS_BACKGROUND),
        untyped(method::MUX_GITHUB_PR_STATE, Request),
        untyped(method::MUX_GITHUB_PR_WAIT, Request),
        untyped(method::MUX_GITHUB_READ, Request),
        untyped(method::MUX_GITHUB_WRITE, Request),
        untyped(method::MUX_WORKTREE_REPORT, Request),
        untyped(method::MUX_WORKTREE_CLEAN, Request),
        untyped(method::MUX_WORKTREE_RESTORE, Request),
        untyped(method::MUX_RETENTION, Request),
        untyped(method::MUX_HISTORY_DELETE, Request),
        untyped(method::MUX_HISTORY_OFFLOAD, Request),
        untyped(method::MUX_LIFECYCLE, Request),
        untyped(method::MUX_TRANSCRIPT_OFFLOAD, Request),
        untyped(method::MUX_COLD_ARCHIVE, Request),
        untyped(method::MUX_AUTO_SESSION_SET, Request),
        untyped(method::MUX_AUTO_SESSION_MOVE, Request),
        untyped(method::MUX_CHAT_MOVE, Request),
        untyped(method::MUX_AUTO_SESSION_LEFTOVER, Request),
        untyped(method::MUX_AUTO_SESSION_WAKE, Request),
        untyped(method::MUX_AUTO_SESSION_TRANSCRIPT, Request),
        untyped(method::MUX_PROCESS_UPDATE, Notification),
        keyed::<params::KillParams>(method::MUX_KILL, Request),
        untyped(method::MUX_PAUSE, Request),
        untyped(method::MUX_WAKE, Request),
        untyped(method::MUX_SESSION_HOLD, Request),
        untyped(method::MUX_FLEET_HOLD, Request),
        untyped(method::MUX_KEEP, Request),
        keyed::<params::WatchTakeOverParams>(method::MUX_WATCH_TAKE_OVER, Request),
        keyed::<params::ReleaseToWatchParams>(method::MUX_RELEASE_TO_WATCH, Request),
        keyed::<params::ArchiveParams>(method::MUX_ARCHIVE, Request),
        keyed::<params::UndeleteParams>(method::MUX_UNDELETE, Request),
        untyped(method::MUX_DELETED, Request),
        keyed::<params::SideParams>(method::MUX_SIDE, Request),
        keyed::<params::BtwParams>(method::MUX_BTW, Request),
        untyped(method::MUX_TAG, Request),
        untyped(method::MUX_DETACH_PARENT, Request),
        untyped(method::MUX_CONTROLS, Request),
        untyped(method::MUX_INFO, Request),
        untyped(method::MUX_SESSION_RESYNC, Request),
        untyped(method::MUX_MACHINE_INFO, Request),
        untyped(method::MUX_SCORECARD, Request),
        untyped(method::MUX_SCORECARD_REPLAY, Request),
        untyped(method::MUX_SESSION_FILES, Request),
        untyped(method::MUX_LAST_REPLIES, Request),
        untyped(method::MUX_PAUSED_FILES, Request),
        request::<events::EventsParams, events::EventsResult>(method::MUX_EVENTS),
        keyed::<params::AttachmentParams>(method::MUX_ATTACHMENT, Request),
        keyed::<params::TurnShotsParams>(method::MUX_TURN_SHOTS, Request),
        keyed::<params::TurnFramesParams>(method::MUX_TURN_FRAMES, Request),
        keyed::<params::CustomizeRunParams>(method::MUX_CUSTOMIZE_RUN, Request),
        request::<MailSendParams, MailSendResult>(method::MUX_MAIL_SEND),
        request::<MailReadParams, MailPageResult>(method::MUX_MAIL_READ),
        request::<MailWaitParams, MailPageResult>(method::MUX_MAIL_WAIT),
        request::<MailAckParams, MailAckResult>(method::MUX_MAIL_ACK),
        untyped(method::MUX_TEAM_SEND, Request),
        untyped(method::MUX_TEAM_INBOX, Request),
        untyped(method::MUX_TEAM_READ, Request),
        untyped(method::MUX_TEAM_ACK, Request),
        untyped(method::MUX_TEAM_LISTEN, Request),
        untyped(method::MUX_TEAM_NAVIGATOR, Request),
        untyped(method::MUX_TEAM_PICK, Request),
        untyped(method::MUX_TEAM_SESSION_INFO, Request),
        untyped(method::MUX_TEAM_CUSTOMIZATION, Request),
        untyped(method::MUX_TEAM_CUSTOMIZE, Request),
        untyped(method::MUX_TEAM_HANDOFF, Request),
        untyped(method::MUX_HISTORY, Request),
        untyped(method::MUX_LAST, Request),
        untyped(method::MUX_SESSION_SEARCH, Request),
        untyped(method::MUX_SESSION_RESOURCES, Request),
        untyped(method::MUX_COMPLETE, Request),
        untyped(method::MUX_HUNK_SUMMARY, Request),
        untyped(method::MUX_WAIT, Request),
        untyped(method::MUX_WATCH_ADD, Request),
        untyped(method::MUX_WATCH_LS, Request),
        untyped(method::MUX_WATCH_RM, Request),
        untyped(method::MUX_ASK, Request),
        keyed::<params::WarmParams>(method::MUX_WARM, Request),
        keyed::<params::PrewarmParams>(method::MUX_PREWARM, Request),
        keyed::<params::StartModeParams>(method::MUX_START_MODE, Request),
        untyped(method::MUX_PICK_NEXT, Request),
        keyed::<params::QueueRemoveParams>(method::MUX_QUEUE_REMOVE, Request),
        keyed::<params::QueueEditParams>(method::MUX_QUEUE_EDIT, Request),
        keyed::<params::QueueApproveParams>(method::MUX_QUEUE_APPROVE, Request),
        keyed::<params::QueueDeclineParams>(method::MUX_QUEUE_DECLINE, Request),
        untyped(method::MUX_QUEUE_TEXT, Request),
        untyped(method::MUX_ROWS, Request),
        untyped(method::MUX_ROWS_PATCH, Notification),
        untyped(method::MUX_ROWS_LAGGED, Notification),
        keyed::<params::QueueGetParams>(method::MUX_QUEUE_GET, Request),
        keyed::<params::DraftGetParams>(method::MUX_DRAFT_GET, Request),
        keyed::<params::DraftSetParams>(method::MUX_DRAFT_SET, Request),
        untyped(method::MUX_COMPOSER_SET, Request),
        untyped(method::MUX_COMPOSERS, Request),
        untyped(method::MUX_EXPORT, Request),
        untyped(method::MUX_IMPORT, Request),
        untyped(method::MUX_FILE_PUT, Request),
        untyped(method::MUX_FILE_PUT_BEGIN, Request),
        untyped(method::MUX_FILE_PUT_CHUNK, Request),
        untyped(method::MUX_FILE_PUT_FINISH, Request),
        untyped(method::MUX_FILE_PUT_CANCEL, Request),
        untyped(method::MUX_FILE_PUT_STATUS, Request),
        untyped(method::MUX_FILE_PUT_DATA, Request),
        untyped(method::MUX_UPLOADS_KEEP, Request),
        untyped(method::MUX_DISPATCH, Request),
        untyped(method::MUX_STEER, Request),
        untyped(method::MUX_BRIEFS, Request),
        untyped(method::MUX_REPORT, Request),
        untyped(method::MUX_TASK_NEW, Request),
        untyped(method::MUX_TASKS, Request),
        keyed::<params::ResolveParams>(method::MUX_RESOLVE, Request),
        untyped(method::MUX_WHO_ELSE, Request),
        untyped(method::MUX_WORKSPACE_ROSTER, Request),
        untyped(method::MUX_SEND_FANOUT, Request),
        untyped(method::MUX_MEDIA_OPEN, Request),
        untyped(method::MUX_MEDIA_RANGE, Request),
        // Permissions.
        request::<PermissionRespondParams, PermissionRespondResult>(method::MUX_PERMISSION_RESPOND),
        request::<PermissionGroupsParams, PermissionGroupList>(method::MUX_PERMISSION_GROUPS),
        request::<PermissionGroupRespondParams, PermissionGroupReceipt>(
            method::MUX_PERMISSION_GROUP_RESPOND,
        ),
        request::<PermissionChatRevokeParams, PermissionChatRevokeReceipt>(
            method::MUX_PERMISSION_CHAT_REVOKE,
        ),
        untyped(method::MUX_SET_POLICY, Request),
        untyped("_acpmux/set_default_policy", Request),
        untyped(method::MUX_SET_RULES, Request),
        untyped(method::MUX_SET_TURN_CAP, Request),
        untyped(method::MUX_INBOX_THREADS, Request),
        keyed::<params::InboxThreadParams>(method::MUX_INBOX_THREAD, Request),
        untyped(method::MUX_INBOX_REPLY, Request),
        untyped(method::MUX_INBOX_SUBSCRIPTION_SET, Request),
        untyped(method::MUX_INBOX_SUBSCRIPTION_REMOVE, Request),
        untyped(method::MUX_INBOX_SUBSCRIPTIONS, Request),
        untyped(method::MUX_PERSON_ENROLL, Request),
        untyped(method::MUX_COMPUTER_USE_CALL, Request),
        untyped(method::MUX_COMPUTER_USE_MACHINES, Request),
        untyped(method::MUX_COMPUTER_USE_STATE, Request),
        untyped(method::MUX_MACHINE_FILES_CALL, Request),
        untyped(method::MUX_MACHINE_PORTS_CALL, Request),
        untyped(method::MUX_KEYS_MINT, Request),
        untyped(method::MUX_PERSON_PROVE, Request),
        untyped(method::MUX_PERSON_HOLDS, Request),
        // The person's phones and their chats (`hub/approvers.rs`, `hub/person.rs`).
        untyped(method::MUX_APPROVERS, Request),
        untyped(method::MUX_APPROVERS_SET, Request),
        // Enrolled Macs (`hub/mac_approvers.rs`).
        untyped(method::MUX_MAC_APPROVER_SET, Request),
        untyped(method::MUX_MAC_APPROVERS, Request),
        untyped(method::MUX_NEW_CHAT_PICKS_SET, Request),
        untyped(method::MUX_WORKSPACE_ROOTS_SET, Request),
        untyped(method::MUX_BROWSER_WORKSPACE_SOURCE_SET, Request),
        untyped(method::MUX_BROWSER_WORKSPACES, Request),
        untyped(method::MUX_SECRET_REQUEST, Request),
        keyed::<params::SecretSubmitParams>(method::MUX_SECRET_SUBMIT, Request),
        untyped(method::MUX_SECRET_RUN, Request),
        untyped(method::MUX_CHAT_SECRETS_SET, Request),
        untyped(method::MUX_CHAT_SECRETS_CLEAR, Request),
        untyped(method::MUX_CHAT_SECRETS_LIST, Request),
        untyped(method::MUX_ELEVATION_REQUEST, Request),
        untyped(method::MUX_MCP_CONNECT_REQUEST, Request),
        untyped(method::MUX_MCP_CONNECT_ANSWER, Request),
        // Chats (`server/chats.rs`).
        untyped("_acpmux/chats", Request),
        untyped("_acpmux/chats_watch", Request),
        untyped("_acpmux/chat_open", Request),
        untyped("_acpmux/chat_resolve", Request),
        untyped("_acpmux/chat_roots", Request),
        untyped("_acpmux/chat_roots_record", Request),
        untyped("_acpmux/chat_settings", Request),
        untyped("_acpmux/chat_settled", Request),
        untyped("_acpmux/chat_transcript", Request),
        untyped(method::MUX_CHAT_TRANSCRIPT_PAGE, Request),
        untyped(method::MUX_CHAT_TRANSCRIPT_FIND, Request),
        untyped("_acpmux/chat_export", Request),
        untyped("_acpmux/chats_search", Request),
        untyped("_acpmux/chats_warm", Request),
        untyped("_acpmux/chat_fork", Request),
        untyped("_acpmux/chat_projects", Request),
        untyped("_acpmux/chat_changed", Notification),
        untyped("_acpmux/chats_lagged", Notification),
        // A client's window over the chat index (`server/chat_windows.rs`).
        untyped("_acpmux/chats_window", Request),
        untyped("_acpmux/chats_window_close", Request),
        untyped("_acpmux/chats_window_changed", Notification),
        // Moving a chat to another daemon (`transfer_out.rs`).
        untyped("_acpmux/transfer_abort", Request),
        untyped("_acpmux/transfer_base", Request),
        untyped("_acpmux/transfer_begin", Request),
        untyped("_acpmux/transfer_commit", Request),
        untyped("_acpmux/transfer_digest", Request),
        untyped("_acpmux/transfer_end_stale", Request),
        untyped("_acpmux/transfer_finish", Request),
        untyped("_acpmux/transfer_forget", Request),
        untyped("_acpmux/transfer_preflight", Request),
        untyped("_acpmux/transfer_interrupts", Request),
        untyped("_acpmux/transfer_history", Request),
        untyped("_acpmux/transfer_history_export", Request),
        untyped("_acpmux/transfer_history_have", Request),
        untyped("_acpmux/transfer_prepare", Request),
        untyped("_acpmux/transfer_progress", Request),
        untyped("_acpmux/transfer_read", Request),
        untyped("_acpmux/transfer_receive", Request),
        untyped("_acpmux/transfer_stage", Request),
        untyped("_acpmux/transfer_stage_finish", Request),
        untyped("_acpmux/transfer_write", Request),
        // Handoff.
        keyed::<params::HandoffPrepareParams>(method::MUX_HANDOFF_PREPARE, Request),
        keyed::<params::HandoffGetParams>(method::MUX_HANDOFF_GET, Request),
        keyed::<params::HandoffDraftParams>(method::MUX_HANDOFF_DRAFT, Request),
        keyed::<params::HandoffStartParams>(method::MUX_HANDOFF_START, Request),
        keyed::<params::HandoffDiscardParams>(method::MUX_HANDOFF_DISCARD, Request),
        // Harnesses, models, routes.
        keyed::<params::HarnessesParams>(method::MUX_HARNESSES, Request),
        keyed::<params::HarnessEnableParams>(method::MUX_HARNESS_ENABLE, Request),
        keyed::<params::HarnessDisableParams>(method::MUX_HARNESS_DISABLE, Request),
        untyped(method::MUX_HARNESS_ADD, Request),
        untyped(method::MUX_HARNESS_REMOVE, Request),
        untyped(method::MUX_HARNESS_RESTORE, Request),
        untyped(method::MUX_HARNESS_DOCTOR, Request),
        untyped(method::MUX_HARNESS_SECRET_SET, Request),
        untyped(method::MUX_HARNESS_ICON, Request),
        keyed::<params::HarnessHealthParams>(method::MUX_HARNESS_HEALTH, Request),
        untyped(method::MUX_AGENT_LOGIN_STATUS, Request),
        untyped(method::MUX_AGENT_LOGIN_LOGOUT, Request),
        keyed::<params::AgentLoginStartParams>(method::MUX_AGENT_LOGIN_START, Request),
        keyed::<params::AgentLoginFinishParams>(method::MUX_AGENT_LOGIN_FINISH, Request),
        keyed::<params::AgentLoginStartParams>(method::MUX_AGENT_LOGIN_RECOVER_START, Request),
        keyed::<params::AgentLoginFinishParams>(method::MUX_AGENT_LOGIN_RECOVER_FINISH, Request),
        keyed::<params::AgentLoginCancelParams>(method::MUX_AGENT_LOGIN_CANCEL, Request),
        keyed::<params::AgentLoginApiKeyParams>(method::MUX_AGENT_LOGIN_API_KEY, Request),
        request::<inventory::InventoryWatchParams, Value>(method::MUX_HARNESS_INVENTORY_WATCH),
        request::<inventory::InventoryRefreshParams, Value>(method::MUX_HARNESS_INVENTORY_REFRESH),
        request::<inventory::HarnessUpdatePlanParams, Value>(method::MUX_HARNESS_UPDATE_PLAN),
        request::<inventory::HarnessUpdatePlanParams, Value>(method::MUX_HARNESS_UPDATE_PREPARE),
        untyped(method::MUX_HARNESS_UPDATE, Request),
        untyped(method::MUX_SESSIONS_RESTART_HARNESS, Request),
        untyped(method::MUX_REGISTRY, Request),
        untyped(method::MUX_DEFAULTS, Request),
        untyped(method::MUX_PRESETS, Request),
        keyed::<params::ModelsParams>("_acpmux/models", Request),
        untyped("_acpmux/directories", Request),
        keyed::<params::RouteListParams>(method::MUX_ROUTE_LIST, Request),
        untyped(method::MUX_ROUTE_SHOW, Request),
        untyped(method::MUX_ROUTE_ADD, Request),
        untyped(method::MUX_ROUTE_EDIT, Request),
        untyped(method::MUX_ROUTE_REMOVE, Request),
        untyped(method::MUX_ROUTE_RESTORE, Request),
        untyped(method::MUX_ROUTE_TEST, Request),
        untyped(method::MUX_ROUTE_DEFAULT_SET, Request),
        keyed::<params::ChatRouteSetParams>(method::MUX_CHAT_ROUTE_SET, Request),
        untyped(method::MUX_ACCOUNTS, Request),
        untyped(method::MUX_ACCOUNT_SET, Request),
        untyped(method::MUX_ACCOUNT_USAGE, Request),
        keyed::<params::AccountSignInParams>(method::MUX_ACCOUNT_SIGN_IN, Request),
        keyed::<params::AccountSignInFinishParams>(method::MUX_ACCOUNT_SIGN_IN_FINISH, Request),
        keyed::<params::AccountSignInCancelParams>(method::MUX_ACCOUNT_SIGN_IN_CANCEL, Request),
        keyed::<params::AccountIdParams>(method::MUX_ACCOUNT_SWITCH, Request),
        keyed::<params::AccountIdParams>(method::MUX_ACCOUNT_REMOVE, Request),
        keyed::<params::AccountIdParams>(method::MUX_ACCOUNT_SIGN_OUT, Request),
        untyped(method::MUX_ACCOUNT_READINESS, Request),
        untyped(method::MUX_ACCOUNTS_STATE, Request),
        untyped(method::MUX_ACCOUNTS_MODELS, Request),
        untyped(method::MUX_CHAT_SELECT, Request),
        untyped(method::MUX_CONNECTIONS, Request),
        untyped(method::MUX_CONNECTIONS_ORDER_SET, Request),
        untyped(method::MUX_CONNECTIONS_SPREAD_SET, Request),
        untyped(method::MUX_CONNECTIONS_REMOVE, Request),
        untyped(method::MUX_CONNECTIONS_KEY_ADD, Request),
        untyped(method::MUX_CONNECTIONS_KEY_CHECK, Request),
        untyped(method::MUX_CONNECTIONS_SECRET_STORE, Request),
        untyped(method::MUX_CONNECTIONS_SECRET_DELETE, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_BEGIN, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_WAIT, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_CANCEL, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL, Request),
        untyped(method::MUX_CONNECTIONS_SUBSCRIPTION_BEGIN, Request),
        untyped(method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT, Request),
        untyped(method::MUX_CONNECTIONS_SUBSCRIPTION_CANCEL, Request),
        untyped(method::MUX_CONNECTIONS_GROK_HOOK, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_TOKEN, Request),
        untyped(method::MUX_CONNECTIONS_CHATGPT_IMPORT, Request),
        untyped(method::MUX_CONNECTIONS_CLAUDE_TOKEN_ADD, Request),
        untyped(method::MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN, Request),
        untyped(method::MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT, Request),
        untyped(method::MUX_CONNECTIONS_CLAUDE_TOKEN_CODE, Request),
        untyped(method::MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL, Request),
        untyped(method::MUX_CONNECTIONS_CREDENTIAL, Request),
        // Daemon.
        untyped(method::MUX_WEB_MODES, Request),
        untyped(method::MUX_WEB_TOKEN_ROTATE, Request),
        untyped(method::MUX_RELOAD_CONFIG, Request),
        untyped(method::MUX_SCHEMA, Request),
        untyped(crate::api::API_LIST, Request),
        untyped(crate::api::API_DESCRIBE, Request),
        untyped(crate::api::API_LLMS, Request),
        // The result is this IR document (`ir()`), left open: its own
        // schema would describe itself.
        request::<ProtocolParams, Value>(method::MUX_PROTOCOL),
        untyped(method::MUX_SHUTDOWN, Request),
        untyped(method::MUX_WATCHDOG_HOLD, Request),
        untyped(method::MUX_HEAP_PROFILE, Request),
        keyed::<params::PeersParams>("_acpmux/peers", Request),
        untyped("_acpmux/peer_status", Request),
        untyped("_acpmux/host_health", Request),
        untyped("_acpmux/wireguard_admit", Request),
        untyped("_acpmux/vm_host", Request),
        untyped("_acpmux/autocloud_enroll", Request),
        untyped("_acpmux/host_notice", Request),
        untyped("_acpmux/place", Request),
        untyped("_acpmux/place_set", Request),
        untyped("_acpmux/place_undo", Request),
        untyped("_acpmux/place_get", Request),
        untyped("_acpmux/place_cancel", Request),
        untyped("_acpmux/chat_place", Request),
        untyped("_acpmux/chat_place_set", Request),
        untyped(method::MUX_PLACE_CHAT, Request),
        untyped(method::MUX_FORK_MERGE, Request),
        keyed::<params::MoveTargetsParams>("_acpmux/move_targets", Request),
        untyped("_acpmux/peer_add", Request),
        untyped("_acpmux/peer_lease", Request),
        keyed::<params::PeerReconnectParams>("_acpmux/peer_reconnect", Request),
        untyped("_acpmux/peer_remove", Request),
        keyed::<params::PeerSnapshotParams>("_acpmux/peer_snapshot", Request),
        untyped("_acpmux/peer_snapshots_clear", Request),
        untyped("_acpmux/journal_restore", Request),
        untyped("_acpmux/attachments_held", Request),
        untyped(crate::agent_credentials::UPDATE_METHOD, Request),
        untyped(method::MUX_PAIR_TICKET_NEW, Request),
        untyped(method::MUX_PAIR_LIST, Request),
        untyped(method::MUX_PAIR_REVOKE, Request),
        untyped(method::MUX_PAIR_ISSUE, Request),
        untyped(method::MUX_PAIR_SET, Request),
        untyped(method::MUX_OWNER_PHONE_CHANGED, Request),
        untyped(method::MUX_MACHINE_CONSENT_SET, Request),
        untyped(method::MUX_MACHINE_CONSENT_GET, Request),
        untyped(method::MUX_READ_GRANTS_GET, Request),
        untyped(method::MUX_READ_GRANT_SET, Request),
        untyped(method::MUX_READ_GRANT_ANSWER, Request),
        untyped(method::MUX_READ_GRANT_REVOKE, Request),
        untyped(method::MUX_MACHINE_CONSENT_REFUSED, Request),
        untyped(method::MUX_CONSENT_REMOTE_STATUS, Request),
        untyped(method::MUX_CONSENT_REMOTE_SET, Request),
        untyped(method::MUX_CONSENT_GRANTOR_TRUST, Request),
        untyped(method::MUX_CONSENT_ACCOUNT_SET, Request),
        untyped(method::MUX_CONSENT_TRUST_REFRESH, Request),
        untyped(method::MUX_CONSENT_SCREEN_AUTO, Request),
        untyped(method::MUX_MACHINE_ROUTES, Request),
        untyped(method::MUX_MACHINE_ROUTE_PROBE, Request),
        untyped(method::MUX_MACHINE_ECHO, Request),
        untyped(method::MUX_SHARE_HOST_STATUS, Request),
        untyped(method::MUX_MACHINE_ENROLL, Request),
        untyped(method::MUX_MACHINE_JOIN_SSH, Request),
        untyped(method::MUX_MACHINE_CANDIDATES, Request),
        untyped(method::MUX_MACHINE_LEAVE_IF_AUTO, Request),
        untyped(method::MUX_MACHINE_SIGNED_IN, Request),
        untyped(method::MUX_MACHINE_JOIN_APPLY, Request),
        untyped(method::MUX_DEVICE_HELLO, Request),
        untyped(method::MUX_DEVICE_CHALLENGE, Request),
        untyped(method::MUX_DEVICE_ENROLL, Request),
        untyped(method::MUX_BROWSER_SIGN_IN_START, Request),
        untyped(method::MUX_BROWSER_SIGN_IN_COMPLETE, Request),
        untyped(method::MUX_MACHINE_TUNNEL_ATTACH, Request),
        untyped(method::MUX_MACHINE_TUNNEL_DETACH, Request),
        untyped(method::MUX_MACHINE_TUNNEL_REKEY, Request),
        // Agent byte channels (`server/channels.rs`).
        untyped(method::MUX_CHANNEL_LISTEN, Request),
        untyped(method::MUX_CHANNEL_UNLISTEN, Request),
        untyped(method::MUX_CHANNEL_OPEN, Request),
        untyped(method::MUX_CHANNEL_SEND, ClientNotification),
        untyped(method::MUX_CHANNEL_CLOSE, ClientNotification),
        untyped(method::MUX_CHANNEL_CONNECT, ClientNotification),
        untyped(method::MUX_CHANNEL_OPENED, Notification),
        untyped(method::MUX_CHANNEL_DATA, Notification),
        untyped(method::MUX_CHANNEL_CLOSED, Notification),
        untyped(method::MUX_PAIR_REDEEM, Request),
        untyped(method::MUX_VAULT_PULL, Request),
        untyped(method::MUX_VAULT_FORGET, Request),
        untyped(method::MUX_VAULT_STATUS, Request),
        untyped(method::MUX_TURN_ATTESTATION, Request),
        // Notifications.
        notification::<events::SessionEvent>(method::MUX_EVENT),
        notification::<events::ChunkDelta>(method::MUX_CHUNK),
        notification::<MessageEvent>(method::MUX_MESSAGE),
        notification::<SessionChanged>(method::MUX_SESSION_CHANGED),
        notification::<SessionPatch>(method::MUX_SESSION_PATCH),
        notification::<PeerRowsChanged>(method::MUX_PEER_ROWS_CHANGED),
        notification::<PermissionPending>(method::MUX_PERMISSION_PENDING),
        notification::<presence::PresenceNote>(method::MUX_PRESENCE),
        notification::<presence::RoomNote>(method::MUX_ROOM),
        notification::<peer_state::PeerStateChanged>(method::MUX_PEER_STATE_CHANGED),
        untyped(method::MUX_HARNESSES_CHANGED, Notification),
        untyped(method::MUX_ACCOUNTS_CHANGED, Notification),
        untyped(method::MUX_CONNECTIONS_CHANGED, Notification),
        untyped(method::MUX_CONTROL, Notification),
        untyped(method::MUX_HARNESS_INVENTORY, Notification),
        untyped(method::MUX_START_MODE_CHANGED, Notification),
        untyped(method::MUX_FILL, Notification),
        untyped(method::MUX_PROMPT_ACCEPTED, Notification),
        untyped(method::MUX_PROMPT_HELD, Notification),
        untyped(method::MUX_CANCEL_REFUSED, Notification),
        untyped(method::MUX_UNSENT, Notification),
        untyped("_acpmux/lagged", Notification),
        untyped(method::MUX_REWOUND, Notification),
        untyped(method::MUX_MACHINE_JOIN_PROGRESS, Notification),
        untyped(method::MUX_ADMISSION_WAITING, Notification),
        untyped(method::MUX_ADOPT_SHOWN, Notification),
        untyped(method::MUX_DISCONNECTED, ClientLocal),
        // The app relay checks the pinned route before forwarding a normal ACP start.
        // An older relay must refuse this intent instead of stripping inferenceMode.
        keyed::<params::SessionNewParams>("chat.inference.new", ClientLocal),
    ]
}

/// The registry as the IR document: `{version, methods[], types{}}`. Each
/// method's `params` and `result` is `{"$ref": "#/types/<Name>"}`, `true`
/// (not declared yet) or absent (a notification has no result).
#[cfg(any(test, feature = "protocol-ir"))]
pub fn ir() -> Value {
    let mut settings = SchemaSettings::draft2020_12();
    settings.definitions_path = "/types".into();
    let mut generator = settings.into_generator();
    let mut methods = Vec::new();
    for decl in registry() {
        let mut entry = Map::new();
        entry.insert("name".into(), json!(decl.name));
        entry.insert("kind".into(), json!(decl.kind.as_str()));
        if decl.acp {
            entry.insert("acp".into(), json!(true));
        }
        let typed = |schema: Option<SchemaFn>, generator: &mut SchemaGenerator| {
            schema.map_or(Value::Bool(true), |f| f(generator).to_value())
        };
        entry.insert("params".into(), typed(decl.params, &mut generator));
        if matches!(decl.kind, Kind::Request | Kind::ServerRequest) {
            entry.insert("result".into(), typed(decl.result, &mut generator));
        }
        methods.push(Value::Object(entry));
    }
    let types: BTreeMap<String, Value> = generator
        .definitions()
        .iter()
        .map(|(name, schema)| (name.clone(), schema.clone()))
        .collect();
    canonical(&json!({"version": IR_VERSION, "methods": methods, "types": types}))
}

/// The IR as committed: two-space JSON with a final newline.
#[cfg(any(test, feature = "protocol-ir"))]
pub fn ir_text() -> String {
    let mut text = serde_json::to_string_pretty(&ir()).unwrap_or_default();
    text.push('\n');
    text
}

/// A schemars transform: every property is required, `Option` ones too
/// (they stay nullable). For shapes whose nullable fields are always on
/// the wire, as `json!` wrote them.
#[cfg(any(test, feature = "protocol-ir"))]
pub fn require_all(schema: &mut schemars::Schema) {
    let Some(object) = schema.as_object_mut() else { return };
    let names: Vec<Value> = object
        .get("properties")
        .and_then(Value::as_object)
        .map(|properties| properties.keys().map(|name| Value::String(name.clone())).collect())
        .unwrap_or_default();
    object.insert("required".into(), Value::Array(names));
}

/// `value` with every object's keys sorted, so the IR does not depend on
/// serde_json's map order in this build.
#[cfg(any(test, feature = "protocol-ir"))]
fn canonical(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<&String, Value> =
                map.iter().map(|(key, value)| (key, canonical(value))).collect();
            Value::Object(sorted.into_iter().map(|(key, value)| (key.clone(), value)).collect())
        }
        Value::Array(items) => Value::Array(items.iter().map(canonical).collect()),
        other => other.clone(),
    }
}

/// Add `fields` under `_meta.acpmux` of an object, keeping any `_meta` the
/// agent sent.
pub(crate) fn merge_mux_meta(v: &mut Value, fields: Value) {
    let Some(obj) = v.as_object_mut() else { return };
    let meta = obj.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    let Some(meta) = meta.as_object_mut() else { return };
    let mux = meta.entry("acpmux").or_insert_with(|| json!({}));
    if !mux.is_object() {
        *mux = json!({});
    }
    // Moved, not cloned: `fields` is ours, and a clone of each value (a record's subagent events) was
    // 310 MB of a 1 GB chat's load-time churn (dhat, `annotate_live`), freed at once.
    if let (Some(dst), Value::Object(src)) = (mux.as_object_mut(), fields) {
        dst.extend(src);
    }
}
