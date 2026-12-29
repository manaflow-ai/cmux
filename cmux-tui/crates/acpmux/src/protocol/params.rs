//! The params of the methods that take a fixed set of keys and no serde type: each a closed
//! object of the keys its handler reads, every value open (`true`). The Swift pane's own list
//! (`AcpmuxPaneMethods+Params.swift` `knownParams`) is checked against these
//! (`scripts/ci/check-swift-acpmux-protocol.py`), so a key the app sends that acpmux never reads
//! fails CI. Every request also takes `_meta` ([`RequestMeta`]): the local app's token and the
//! person's key ride on any of them (`server/local_app.rs`, `hub/person.rs`).

#[cfg(any(test, feature = "protocol-ir"))]
use std::borrow::Cow;

#[cfg(any(test, feature = "protocol-ir"))]
use schemars::generate::SchemaGenerator;
#[cfg(any(test, feature = "protocol-ir"))]
use schemars::{JsonSchema, Schema};
#[cfg(any(test, feature = "protocol-ir"))]
use serde_json::{Map, Value, json};

/// A closed object of `keys` plus `_meta`, each value any JSON.
#[cfg(any(test, feature = "protocol-ir"))]
fn closed(generator: &mut SchemaGenerator, keys: &[&str]) -> Schema {
    let mut properties: Map<String, Value> =
        keys.iter().map(|key| ((*key).to_owned(), Value::Bool(true))).collect();
    properties.insert("_meta".into(), generator.subschema_for::<RequestMeta>().to_value());
    Schema::try_from(
        json!({"type": "object", "properties": properties, "additionalProperties": false}),
    )
    .unwrap_or_default()
}

macro_rules! keyed {
    ($($(#[$doc:meta])* $name:ident: [$($key:literal),* $(,)?];)*) => {$(
        $(#[$doc])*
        pub struct $name;

        #[cfg(any(test, feature = "protocol-ir"))]
        impl JsonSchema for $name {
            fn schema_name() -> Cow<'static, str> {
                stringify!($name).into()
            }

            fn json_schema(generator: &mut SchemaGenerator) -> Schema {
                closed(generator, &[$($key),*])
            }
        }
    )*};
}

/// A request's `_meta`: open to other vendors' keys, with acpmux's own under `acpmux`.
pub struct RequestMeta;

#[cfg(any(test, feature = "protocol-ir"))]
impl JsonSchema for RequestMeta {
    fn schema_name() -> Cow<'static, str> {
        "RequestMeta".into()
    }

    fn json_schema(generator: &mut SchemaGenerator) -> Schema {
        let acpmux = generator.subschema_for::<AcpmuxRequestMeta>().to_value();
        Schema::try_from(json!({"type": "object", "properties": {"acpmux": acpmux}}))
            .unwrap_or_default()
    }
}

/// Every key acpmux reads from a request's `params._meta.acpmux`, on any method. Not here: the
/// keys of a reply's or a notification's `_meta.acpmux` (`features`, `ownerCloud`), and a content
/// block's own (`upload`, `uploadPath`, `context: true` on a block).
pub struct AcpmuxRequestMeta;

#[cfg(any(test, feature = "protocol-ir"))]
impl JsonSchema for AcpmuxRequestMeta {
    fn schema_name() -> Cow<'static, str> {
        "AcpmuxRequestMeta".into()
    }

    fn json_schema(_: &mut SchemaGenerator) -> Schema {
        let properties: Map<String, Value> =
            ACPMUX_REQUEST_META.iter().map(|key| ((*key).to_owned(), Value::Bool(true))).collect();
        Schema::try_from(
            json!({"type": "object", "properties": properties, "additionalProperties": false}),
        )
        .unwrap_or_default()
    }
}

/// The pane relay ships before the daemon that can honor this field. Reserve its wire gate
/// without adding it to either side's handshake. Move it to PEER_FEATURES with the handler.
pub const RESERVED_INFERENCE: crate::peer::PeerFeature =
    crate::peer::PeerFeature { id: "inferenceMode", gates: &["field:_meta.acpmux#inferenceMode"] };

/// Refuse a pinned operation before a fork rewrite, local launch or peer forward can lose its
/// privacy choice. Older clients send no such field and continue on their existing path.
pub(crate) fn check_reserved_route(params: &Value) -> Result<(), crate::rpc::RpcError> {
    let meta = params.get("_meta").and_then(|m| m.get("acpmux"));
    if meta.and_then(|m| m.get(RESERVED_INFERENCE.id)).is_some() {
        return Err(crate::rpc::RpcError::invalid_params(
            "This host cannot use that inference mode.",
        ));
    }
    Ok(())
}

/// [`AcpmuxRequestMeta`]'s keys.
pub const ACPMUX_REQUEST_META: &[&str] = &[
    "abi",
    // The ABI hello's oldest revision (`abi_hello.rs`, `protocol/range.rs`).
    "abiMin",
    "adopt",
    "agentSessionId",
    "answeredBy",
    "approverDecision",
    "approverDecisions",
    "argv",
    "author",
    "autoPlace",
    "beforePromptId",
    "build",
    "callerKind",
    "callerProtocol",
    "callerSession",
    "cancelToken",
    "chunkDeltas",
    "class",
    "cliHost",
    "cloudRegistryId",
    "compression",
    "context",
    "createKey",
    "createdBy",
    "cwd",
    "decisionNonce",
    "disallowedTools",
    "dispatchSource",
    "effort",
    "env",
    "ephemeral",
    "features",
    "forceAdmit",
    "forwardProjection",
    "fromAgent",
    "fromHarness",
    "fromSessionId",
    "githubBroker",
    "harness",
    "harnessFrom",
    "host",
    "ifNameTaken",
    RESERVED_INFERENCE.id,
    "inlineParts",
    "interrupt",
    "linkWaitMs",
    "localAppToken",
    // A peer link's own machine name (`caller_stats.rs` `PEER_MACHINE_FIELD`).
    "machine",
    "mcpServers",
    "messageId",
    "messageSender",
    "mode",
    "model",
    "name",
    "notice",
    "observer",
    "parent",
    "peer",
    "peerHops",
    "peerRowBatches",
    "personDecision",
    "personKey",
    "personStop",
    "personVerified",
    "placeRedirect",
    "placedBy",
    "policy",
    "pr",
    "preset",
    "promptFileText",
    "promptId",
    "promptSuggestion",
    "provenance",
    "reportTo",
    "requestId",
    "requireAsking",
    "requireFullAccess",
    "resend",
    "restricted",
    "roles",
    "route",
    "routeId",
    "senderHarness",
    "senderHarnessChecked",
    "senderToken",
    "sessionChangedDelta",
    "sessionCreatedAt",
    "spawnToolCallId",
    "startLater",
    "steer",
    "steerNow",
    "steerOnly",
    "supersede",
    "surface",
    "tags",
    "teamMessage",
    "throughSeq",
    "throwaway",
    "topic",
    "via",
    "vmBoundary",
    "waitForLink",
    "waitStart",
    "workflowAllowedTools",
    "workspaceId",
    "worktree",
];

keyed! {
    /// `_acpmux/account/sign_in`.
    AccountSignInParams: ["account", "family", "name", "sessionId"];
    /// `_acpmux/account/sign_in.finish`.
    AccountSignInFinishParams: ["loginId", "code", "sessionId"];
    /// `_acpmux/account/sign_in.cancel`.
    AccountSignInCancelParams: ["loginId", "sessionId"];
    /// `_acpmux/account/switch` and `_acpmux/account/remove`.
    AccountIdParams: ["account"];
    /// `_acpmux/agent_hold`.
    AgentHoldParams: ["sessionId", "held"];
    /// `_acpmux/agent_login/api_key`.
    AgentLoginApiKeyParams: ["agent", "key", "sessionId"];
    /// `_acpmux/agent_login/cancel`.
    AgentLoginCancelParams: ["loginId", "sessionId"];
    /// `_acpmux/agent_login/finish`.
    AgentLoginFinishParams: ["loginId", "code", "sessionId", "recoverySession"];
    /// `_acpmux/agent_login/start`.
    AgentLoginStartParams: ["agent", "sessionId", "reuseExisting", "recoverySession"];
    /// `_acpmux/agent_pair_resume`.
    AgentPairResumeParams: ["sessionId", "peerSessionId"];
    /// `_acpmux/app_reply`.
    AppReplyParams: ["sessionId", "to", "replyTo", "threadId", "text", "replyId"];
    /// `_acpmux/archive`.
    ArchiveParams: ["sessionId", "archived", "opId"];
    /// `_acpmux/undelete`.
    UndeleteParams: ["sessionId"];
    /// `_acpmux/attachment`.
    AttachmentParams: ["sessionId", "id"];
    /// `_acpmux/turn_shots`.
    TurnShotsParams: ["sessionId", "turnId"];
    /// `_acpmux/turn_frames`.
    TurnFramesParams: ["sessionId", "turnId", "index", "sinceSeq", "look"];
    /// `_acpmux/customize_run`.
    CustomizeRunParams: ["run"];
    /// `_acpmux/bookmark_get`.
    BookmarkGetParams: ["sessionId"];
    /// `_acpmux/bookmark_set`.
    BookmarkSetParams: ["sessionId", "seq", "bookmarked"];
    /// `_acpmux/memory_resolve`.
    MemoryResolveParams: ["sessionId", "offerId", "file", "accept", "dismiss"];
    /// `_acpmux/agent_home`.
    AgentHomeParams: ["sessionId"];
    /// `_acpmux/agent_home_resolve`.
    AgentHomeResolveParams: ["sessionId", "accept", "drop"];
    PullRequestActionParams: ["sessionId", "url", "headSha", "action"];
    /// `_acpmux/btw`.
    BtwParams: ["sessionId", "question", "model", "inline", "targetHarness"];
    /// `_acpmux/chat/route.set`.
    ChatRouteSetParams: ["sessionId", "routeId", "when"];
    /// `_acpmux/draft_get`.
    DraftGetParams: ["sessionId", "attachments"];
    /// `_acpmux/draft_set`.
    DraftSetParams: ["sessionId", "text", "attachments"];
    /// `_acpmux/forum/rules`.
    ForumRulesParams: [];
    /// `_acpmux/handoff_discard`.
    HandoffDiscardParams: ["handoffId"];
    /// `_acpmux/handoff_draft`.
    HandoffDraftParams: ["handoffId", "revision", "draftKey", "capsule", "checkpoint"];
    /// `_acpmux/handoff_get`.
    HandoffGetParams: ["sessionId", "handoffId"];
    /// `_acpmux/handoff_prepare`.
    HandoffPrepareParams: ["sessionId", "harness", "handoffKey", "memoryRefs"];
    /// `_acpmux/handoff_start`.
    HandoffStartParams: ["handoffId", "revision", "promptId", "capsule", "checkpoint"];
    /// `_acpmux/harness_enable`.
    HarnessEnableParams: ["folder", "id"];
    /// `_acpmux/harness_disable`.
    HarnessDisableParams: ["folder", "id"];
    /// `_acpmux/harness/health`.
    HarnessHealthParams: ["refresh", "rescan", "checkLatest", "autoUpdate", "view"];
    /// `_acpmux/harnesses`.
    HarnessesParams: ["cwd"];
    /// `_acpmux/inbox_thread`.
    InboxThreadParams: ["sessionId", "threadId", "markRead"];
    /// `initialize`.
    InitializeParams: ["protocolVersion", "clientCapabilities", "clientInfo"];
    /// `_acpmux/kill`.
    KillParams: [
        "sessionId", "purge", "grace", "cancelFork", "cancelToken", "ifIdle", "expectRevision",
    ];
    /// `_acpmux/mcp/reconnect`.
    McpReconnectParams: ["sessionId", "server"];
    /// `_acpmux/models`.
    ModelsParams: ["refresh", "probe", "localOnly"];
    /// `_acpmux/move_targets`.
    MoveTargetsParams: ["source", "sourceKind"];
    /// `_acpmux/native_history`.
    NativeHistoryParams: ["sessionId", "before", "mark"];
    /// `_acpmux/offer_respond`.
    OfferRespondParams: ["sessionId", "offerId", "outcome", "childSessionId"];
    /// `_acpmux/peer_reconnect`.
    PeerReconnectParams: ["name", "wait", "force"];
    /// `_acpmux/peer_snapshot`.
    PeerSnapshotParams: ["sessionId", "host", "limit", "maxBytes"];
    /// `_acpmux/peers`.
    PeersParams: [];
    /// `_acpmux/prewarm`.
    PrewarmParams: [
        "harness", "cwd", "release", "model", "workspaceId", "credentials", "reserveHome", "wait",
        "shapes", "claudeTeamRoute", "claudeMachineLogin",
    ];
    /// `_acpmux/process/kill`.
    ProcessKillParams: ["sessionId", "processId", "signal"];
    /// `_acpmux/process/list`.
    ProcessListParams: [
        "sessionId", "cursor", "limit", "recent", "endedWithin", "calls", "order", "state",
        "summary",
    ];
    /// `_acpmux/process/tail`.
    ProcessTailParams: ["sessionId", "processId", "fromByte", "maxBytes"];
    /// `_acpmux/prompts_delete`.
    PromptsDeleteParams: ["name"];
    /// `_acpmux/prompts_list`.
    PromptsListParams: [];
    /// `_acpmux/prompts_save`.
    PromptsSaveParams: ["name", "text"];
    /// `_acpmux/queue_approve`.
    QueueApproveParams: ["sessionId", "promptId", "turnId", "revision"];
    /// `_acpmux/queue_decline`.
    QueueDeclineParams: ["sessionId", "promptId"];
    /// `_acpmux/queue_edit`.
    QueueEditParams: ["sessionId", "promptId", "op", "text", "images", "index"];
    /// `_acpmux/queue_get`.
    QueueGetParams: ["sessionId", "promptId"];
    /// `_acpmux/queue_remove`.
    QueueRemoveParams: ["sessionId", "promptId"];
    /// `_acpmux/resolve`.
    ResolveParams: ["query", "sessionId", "exactSessionId"];
    /// `_acpmux/route/list`.
    RouteListParams: ["sessionId"];
    /// `_acpmux/secret_submit`.
    SecretSubmitParams: ["sessionId", "secretId", "value", "keepAs"];
    /// `session/cancel`.
    SessionCancelParams: ["sessionId"];
    /// `session/new`.
    SessionNewParams: ["cwd", "mcpServers", "additionalDirectories"];
    /// `session/prompt`.
    SessionPromptParams: ["sessionId", "prompt", "steer"];
    /// `session/set_config_option`.
    SessionSetConfigOptionParams: ["sessionId", "configId", "value"];
    /// `session/set_mode`.
    SessionSetModeParams: ["sessionId", "modeId"];
    /// `session/set_model`.
    SessionSetModelParams: ["sessionId", "modelId"];
    /// `_acpmux/set_tools`.
    SetToolsParams: ["sessionId", "id", "enabled"];
    /// `_acpmux/side`.
    SideParams: ["sessionId", "chat"];
    /// `_acpmux/stash_drop`.
    StashDropParams: ["chat", "id"];
    /// `_acpmux/stash_get`.
    StashGetParams: ["chat", "id"];
    /// `_acpmux/stash_list`.
    StashListParams: ["chat"];
    /// `_acpmux/stash_move`.
    StashMoveParams: ["chat", "to"];
    /// `_acpmux/stash_push`.
    StashPushParams: ["chat", "text", "attachments", "replaces"];
    /// `_acpmux/start_mode`.
    StartModeParams: ["harness", "preset", "cwd"];
    /// `_acpmux/status`.
    StatusParams: [];
    /// `_acpmux/subagent_stop`.
    SubagentStopParams: ["sessionId", "subagentSessionId"];
    /// `_acpmux/subagent_transcript`.
    SubagentTranscriptParams: ["sessionId", "runId", "agentId", "toolUseId", "before", "after", "limit"];
    /// `_acpmux/subagents`.
    SubagentListParams: ["sessionId", "ended"];
    /// `_acpmux/subsession/limits`.
    SubsessionLimitsParams: ["sessionId", "maxRunning", "workspaceId"];
    /// `acp.trust.get`.
    TrustGetParams: ["cwd", "sessionId", "peer"];
    /// `acp.trust.set`. `homeConfirmed`: the person chose the home folder as the chat's folder
    /// (`server/remote_guard/home_rule.rs`).
    TrustSetParams: ["cwd", "level", "sessionId", "peer", "homeConfirmed"];
    /// `_acpmux/warm`.
    WarmParams: ["sessionIds", "limit"];
    /// `_acpmux/watch_take_over`.
    WatchTakeOverParams: ["sessionId", "ifLive", "waitWhileLive", "endsTerminal", "endsOwner", "stopsWork"];
    /// `_acpmux/release_to_watch`.
    ReleaseToWatchParams: ["sessionId"];
}
