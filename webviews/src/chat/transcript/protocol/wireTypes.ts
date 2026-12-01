// The acpmux wire shapes the chat UI still reads, frozen from the last acpmux protocol codegen
// (cmux-tui/crates/acpmux/spec/acpmux-protocol.json through the removed webviews/scripts/acpmux-protocol-codegen.ts).
// TODO(engine): replace with the cmux engine's own contracts when the chat UI reads the engine (lane E).

export type AllowanceExpiry = "session_stop_or_daemon_restart";

export interface AttachParams {
  /** Page forward from here (oldest first) when `beforeSeq` is absent. */
  afterSeq?: (number | null);
  /**
   * False attaches showing the chat to a person who is away (`_acpmux/view` `attending`): it
   * sees nothing, so a reconnect while they are away keeps the chat's unread; default true.
   */
  attending?: (boolean | null);
  /** The newest `limit` records before this one. */
  beforeSeq?: (number | null);
  /**
   * Send every matching record as `_acpmux/event`; else the agent's
   * updates arrive as ACP `session/update` and acpmux's own as
   * `_acpmux/event`.
   */
  eventStream?: (boolean | null);
  /**
   * The hold of a chat whose rows come from the row store (`attach-hold-v1`,
   * `server/requests.rs` `hold_attach_filter`): no page and no log read, only the exact
   * page-state `kinds` streamed live; needs `eventStream: true`.
   */
  hold?: (boolean | null);
  kinds?: (EventKinds | null);
  /** Default 2000. */
  limit?: (number | null);
  maxBytes?: (number | null);
  /**
   * True from a client that never draws the breakdown (the phone): the reply's `session`
   * leaves `timeBreakdown` out whatever its version (`server/requests/time_breakdown_gate.rs`).
   */
  omitTimeBreakdown?: (boolean | null);
  /**
   * True: the client draws nothing of the chat while it is hidden (`visible: false`), so the
   * agent's `session/update` stream is left out until `_acpmux/view` shows it, which then sends
   * one `_acpmux/lagged` naming the chat (`server/view.rs`); default false.
   */
  quietHidden?: (boolean | null);
  sessionId: string;
  /**
   * Answer from the chat's settled view first (`settled-attach-v1`,
   * `server/requests/settled_attach.rs`): a read, falling back to a plain page.
   */
  settled?: (boolean | null);
  /**
   * The `timeBreakdownVersion` of the breakdown copy this client holds (from an earlier
   * attach): while the chat's copy is the same, the reply's `session` leaves `timeBreakdown`
   * out (`server/requests/time_breakdown_gate.rs`). Absent, or another version: sent whole.
   */
  timeBreakdownVersion?: (string | null);
  /** False attaches without showing the chat (`hub/seen.rs`); default true. */
  visible?: (boolean | null);
  /** Wait for restart-time log restoration before answering; false serves the page immediately. */
  waitLogs?: (boolean | null);
}

export type ChatAllowance = {
  active: boolean;
  expires: AllowanceExpiry;
} & Record<string, unknown>;

export type CoverageLabel = "acp_requests_only";

/**
 * Which records a page or an event stream carries: one kind, or any of
 * several. Absent or null: every record.
 */
export type EventKinds = (string | string[]);

/** What a footer fact is about. */
export type FactKind = ("machine" | "folder" | "branch" | "harness" | "model" | "context" | "subagents" | "queued" | "turn");

/** acpmux never claims host isolation. */
export type Isolation = "unverified";

export type PermissionBatching = {
  maxItems: number;
  maxPendingGroups: number;
  maxReceipts: number;
  windowMs: number;
} & Record<string, unknown>;

export type PermissionChatRevokeReceipt = {
  /** Always false. */
  active: boolean;
} & Record<string, unknown>;

export type PermissionCoverage = {
  detail: string;
  isolation: Isolation;
  label: CoverageLabel;
} & Record<string, unknown>;

export type PermissionDecision = "allow_once" | "allow_chat" | "deny";

/** A batch of permission requests from one turn, decided together. */
export type PermissionGroup = {
  /** The decision taken, once one was. */
  decision: (PermissionDecision | null);
  /**
   * What a respond may choose: all three, or `deny` alone when a pending
   * item has no single allow-once option.
   */
  decisions: PermissionDecision[];
  groupId: string;
  items: PermissionGroupItem[];
  revision: number;
  sessionId: string;
  state: PermissionGroupState;
  turnId: (string | null);
} & Record<string, unknown>;

export type PermissionGroupItem = {
  /**
   * A shell call's command as the agent wrote it, without the line acpmux put before a
   * subagent's command to name its caller (`bg_hook::without_subagent_mark`).
   */
  command?: (string | null);
  permissionId: string;
  /** The agent's `session/request_permission` params. */
  request: Record<string, unknown>;
  state: PermissionItemState;
  /**
   * What the call does, in the agent's plain words (a shell call's `description`), for the
   * row in place of the command (Leo 2026-11-23: "i also dont know why you asked me this").
   */
  summary?: (string | null);
} & Record<string, unknown>;

export type PermissionGroupList = {
  /**
   * Set when this reader's group allows would be refused, with the
   * refusal's reason (`permission.person_required`: only the person
   * allows a group, and a peer's link never is one). A deny still counts.
   */
  allowRefused?: (string | null);
  batching: PermissionBatching;
  chatAllowance: ChatAllowance;
  coverage: PermissionCoverage;
  groups: PermissionGroup[];
  /**
   * Set (true) beside `allowRefused` when this daemon still counts a group's
   * one-time allow signed by an enrolled Mac for every pending member
   * (`_meta.acpmux.approverDecisions`, `hub/mac_approvers.rs`).
   */
  macAllowOnce?: (boolean | null);
} & Record<string, unknown>;

export type PermissionGroupReceipt = {
  group: PermissionGroup;
  /** An earlier respond with the same key and body answered this. */
  replayed: boolean;
} & Record<string, unknown>;

export type PermissionGroupState = "collecting" | "pending" | "resolved" | "cancelled";

export type PermissionItemState = "pending" | "resolved" | "cancelled";

/**
 * Why a turn is retried (`hub::turn_errors::resume_cause`): the provider or the gateway had no
 * capacity (HTTP 503 or 529, overloaded, no account free), the account hit its usage or rate
 * limit (`rate_limit`, HTTP 429: the chat holds every turn until the reset, `hub/rate_hold.rs`),
 * the connection dropped, the agent process died mid-turn, the chat outgrew its model's
 * context window (`context`: it is compacted, then continued at once), or the machine's disk
 * was full (`disk`: it goes on once space is free again).
 */
export type RetryReason = "capacity" | "rate_limit" | "transport" | "agent_exited" | "context" | "disk";

/**
 * An automatic retry of a failed turn that waits (`hub/auto_resume.rs`): attempt `attempt`
 * of `of`, at `nextAt` (epoch ms). It sends the prompt `promptId~resume-<attempt>` in the same
 * session, for the cut turn `turnId`.
 */
export type RetrySummary = {
  attempt: number;
  nextAt: number;
  of: number;
  promptId: string;
  reason: RetryReason;
  turnId: string;
} & Record<string, unknown>;

/** One record of a session's log (`server::event_value`). */
export type SessionEvent = {
  /** Unix ms. */
  at: number;
  /**
   * `in` (agent to acpmux), `out` (acpmux to agent), `mux` (acpmux's own)
   * or `peer`.
   */
  dir: string;
  /**
   * The JSON-RPC method, the `sessionUpdate` value, or an acpmux kind such
   * as `status`.
   */
  kind: string;
  /** The raw JSON-RPC message, or acpmux's payload. */
  msg: unknown;
  seq: number;
  sessionId: string;
} & Record<string, unknown>;

/** The one thing a person does about an item. */
export type StatusAction = ("reconnect" | "resumeQueue" | "signIn" | "update");

/** What an item is about. One words-key prefix each ([`StatusKind::words_prefix`]). */
export type StatusKind = ("machineLink" | "rateLimited" | "stuck" | "queuePaused" | "harnessSandbox" | "agentService" | "restoringSessions" | "sendsHeld");

/** How much an item matters; ordered, `problem` worst. */
export type StatusLevel = ("info" | "attention" | "problem");
