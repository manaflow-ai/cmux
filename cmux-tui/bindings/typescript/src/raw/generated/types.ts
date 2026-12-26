/* This file is generated. Do not edit by hand. */
/* cmux-tui mux protocol 12; the IR SHA-256 is SDK_IR_SHA256 in metadata.ts. */


/** JSON accepted by the wire codec. bigint is serialized as an exact JSON integer. */
export type JsonValue = null | boolean | number | bigint | string | JsonValue[] | { [key: string]: JsonValue };
export type JsonObject = { [key: string]: JsonValue };

export type ActivitySnapshot = {
  "attached_clients": number;
  "echo_at_ms"?: (bigint) | null;
  "echo_input_at_ms"?: (bigint) | null;
  "last_agent_action_at_ms": (bigint) | null;
  "last_person_attach_at_ms"?: (bigint) | null;
  "last_user_input_at_ms": (bigint) | null;
  "live_agents": number;
};

export type ActivitySubscribeResult = {
  "activity": ActivitySnapshot;
};

export type AgentPresenceActivity = "thinking" | "editing" | "reading" | "running" | "browsing" | "computer_use" | "waiting";

export type AgentRecord = {
  /** Adapter identity (`claude`, `codex`, ...) when a hook claimed the terminal; null for socket-only reports. */
  "agent"?: (string) | null;
  /** The harness's own session id that the agent's hooks reported (`claude`, `codex` session ids), checked to `[A-Za-z0-9._:-]` and at most 256 bytes; null when no hook reported one or it isn't portable (a session-less adapter's local token). Hook reports keep `session` for a human label, so clients find a terminal's agent session by this. */
  "agent_session_id"?: (string) | null;
  /** The terminal agent's last prompt (at most 200 characters), kept in daemon memory only: never journaled or persisted; null when none since the agent started or the daemon restarted. */
  "last_prompt"?: (string) | null;
  "session": (string) | null;
  /** When the agent entered `state` (Unix ms). A report that keeps the state keeps it; after a daemon restart it is the last report's time. Absent from older senders: use `updated_at_ms`. */
  "since_ms"?: bigint;
  "source": AgentSource;
  "state": AgentState;
  /** What the person sees: `working`, `blocked`, `done` (the agent finished a turn and no client has shown its tab since; `state` is `idle` then), `idle` or `unknown`; null for an ended session (`state` `done`). Reading never clears `done`; a frontend's tab acknowledgement does. Absent from older daemons: use `state`. */
  "status"?: (AgentState) | null;
  "surface": Id;
  /** The terminal's public id (`term_…`). The record's `surface` is the terminal's first tab placement; a client finds every tab that shows the terminal by this id, whatever surface a restore or a reopen gave the tab. */
  "terminal_id"?: string;
  "updated_at_ms": bigint;
};

export type AgentReportSource = "socket" | "hook";

export type AgentSessionSource = {
  /** The agent kind the chat was started with. */
  "harness"?: (string) | null;
  /** install: and the stable install id of the machine whose acpmux runs the session, or chief: and the 8 lowercase hex digit id of the Chief home whose own acpmux runs it. */
  "host": string;
  /** Display name of the host machine: 1 to 255 bytes, no control characters. */
  "host_name"?: (string) | null;
  /** The acpmux session id; null for a new chat until bind-conversation-tab-session. */
  "session"?: (string) | null;
};

export type AgentSource = "plugin" | "detected" | "socket" | "hook";

export type AgentState = "working" | "blocked" | "idle" | "done" | "unknown";

export type AppliedPane = {
  "pane": Id;
  "surface": Id;
};

export type ApplyLayoutResult = {
  "panes": Array<AppliedPane>;
  "screen": Id;
};

export type AttachedViewOutcomeResult = {
  "outcome": ViewAttachmentOutcome;
};

export type AttachedViewResizeResult = {
  "accepted": boolean;
  "outcome": ViewAttachmentOutcome;
  "participant"?: string;
  "reservation_id": (bigint) | null;
};

export type Base64 = string;

export type Bookmark = {
  "browser_profile_id": string;
  "created_ms": bigint;
  "favicon_key"?: string;
  /** Folders only, capability bookmark-icon-v1: one emoji, an SF Symbol name, image:sha256-{hex} or svg:sha256-{hex}. */
  "icon"?: string;
  /** `bm_` and 32 lowercase hex digits. */
  "id": string;
  /** Dense 0-based position among the node's siblings. */
  "index": bigint;
  /** Known values: url, folder. Other values are future kinds. */
  "kind": string;
  "last_used_ms"?: bigint;
  /** `bar`, `other`, or a folder's id. */
  "parent": string;
  /** Folders only. */
  "source_key"?: string;
  "title": string;
  /** url nodes. */
  "url"?: string;
  [key: string]: unknown;
};

export type BookmarkChangeResult = {
  "bookmark": Bookmark;
  "changed": boolean;
  "replayed": boolean;
  [key: string]: unknown;
};

export type BookmarkImportNode = {
  /** A folder's nodes. */
  "children"?: Array<BookmarkImportNode>;
  /** Defaults to now. */
  "created_ms"?: bigint;
  /** url or folder. */
  "kind": string;
  "title": string;
  /** Required for a url node; refused for a folder. */
  "url"?: string;
};

export type BrowserFrame = {
  "data": Base64;
  "height": number;
  "seq": bigint;
  "width": number;
};

export type BrowserHostProviderResult = {
  "host_pid": number;
  "listener_pid": number;
  "secret": string;
  "socket": string;
};

export type BrowserProviderAuthentication = "none" | "bearer";

export type BrowserProviderHosting = "daemon" | "native";

export type BrowserProviderSnapshot = {
  "authentication"?: BrowserProviderAuthentication;
  "available": boolean;
  "clients"?: bigint;
  "endpoint"?: string;
  "hosting"?: BrowserProviderHosting;
  "provider_id"?: string;
  "revision": bigint;
  "targets": Array<BrowserProviderTarget>;
};

export type BrowserProviderTarget = {
  "tab_id": string;
  "target_id": string;
};

export type BrowserProviderUnregisterResult = {
  "removed": boolean;
};

export type CellPixelFailure = {
  "error": string;
  "surface": Id;
};

export type CellPixelResize = {
  "cols": number;
  "reservation_id": bigint;
  "rows": number;
  "surface": Id;
};

export type CellPixelSurface = {
  "height_px": number;
  "surface": Id;
  "width_px": number;
};

export type ChiefWorkAgent = {
  "id": string;
  "name": string;
  "startedAt": (bigint) | null;
  "state": "working" | "waiting" | "idle" | "failed";
  "task": (string) | null;
  "updatedAt": (bigint) | null;
};

export type ChiefWorkTask = {
  "command": string;
  "detail": (string) | null;
  "endedAt": (bigint) | null;
  "id": string;
  "sessionId": string;
  "startedAt": (bigint) | null;
  "status": "running" | "done" | "failed" | "cancelled" | "unknown";
  "title": string;
};

export type ClientInfo = {
  "attached": Array<Id>;
  /** The capabilities this connection declared in set-client-info that the daemon recognized, sorted (for example agent-cli-hybrid-v1). Absent from daemons older than this field. */
  "capabilities"?: Array<string>;
  "client": bigint;
  "connected_seconds": bigint;
  "kind": (string) | null;
  "name": (string) | null;
  "self": boolean;
  "sizes": Array<ClientSize>;
  "transport": ClientTransport;
};

export type ClientSize = {
  "cols": (number) | null;
  "rows": (number) | null;
  "size_participating": boolean;
  "surface": Id;
};

export type ClientTransport = "local" | "unix" | "ws";

export type CloseReason = "session_end";

export type CloseSizingPolicy = {
  /** Equalize the surviving same-axis split chain of each closed pane when the screen is unzoomed after removal. */
  "even"?: boolean;
  /** Rescale surviving scrolling columns equally across the viewport when they fit before the close. */
  "fit_columns"?: boolean;
};

export type CloseTerminalResult = {
  "already_closed": boolean;
  "closed": true;
  "generation": string;
  "registry_id": string;
  "surface": (Id) | null;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "terminal_revision": bigint;
};

export type CloudConversationPresenceParticipant = {
  "participant": string;
  "viewing": boolean;
};

export type ColorHex = string;

export type ColumnDock = {
  /** `pinned-dock-v1`: a pinned column takes more tabs; omitted when false. */
  "allow_tabs"?: boolean;
  /** left or right (`dock-columns-v1`), top or bottom (also `edge-docks-v1`). */
  "edge": ColumnDockEdge;
  /** `docked` takes its width out of the scrolling area; `overlay` floats above the scrolling columns. */
  "mode": ColumnDockMode;
  /** `permanent-dock-v1`: the column stays docked on `edge` for every client; omitted when false. */
  "permanent"?: boolean;
  /** `pinned-dock-v1`: a pinned column (the Home dock); omitted when false. */
  "pinned"?: boolean;
  /** `dock-column-role-v1`: what the column is for; omitted when unset. */
  "role"?: ColumnDockRole;
  [key: string]: unknown;
};

export type ColumnDockEdge = "left" | "right" | "top" | "bottom";

export type ColumnDockMode = "docked" | "overlay";

export type ColumnDockRole = "agent_chat";

export type ColumnMoveDirection = "left" | "right";

export type ColumnPin = {
  "edge": string;
  "mode": string;
  "role"?: (string) | null;
};

export type ColumnSide = "left" | "right";

export type ConversationChange = {
  /** kind conversation. */
  "conversation"?: ConversationSummary;
  /** Known values: message and message-updated (message), read-cursor (participant, seq), conversation (conversation). A change of another kind keeps its fields in the additional properties. */
  "kind": string;
  /** kind message or message-updated. */
  "message"?: ConversationMessage;
  /** kind read-cursor. */
  "participant"?: string;
  /** kind read-cursor. */
  "seq"?: bigint;
  [key: string]: unknown;
};

export type ConversationImportMessage = {
  "author": string;
  "client_msg_id": string;
  "created_at": string;
  "id"?: (string) | null;
  "parts": Array<ConversationPart>;
};

export type ConversationMessage = {
  "answers"?: Array<string>;
  "answers_pending"?: Array<string>;
  "author": string;
  "client_msg_id": string;
  "conversation": string;
  "created_at": string;
  "edited_at"?: string;
  "id": string;
  "parts": Array<ConversationPart>;
  "reactions": Array<ConversationReaction>;
  "reply_to"?: ConversationPartRef;
  "retracted_at"?: string;
  "seq": bigint;
  "thread"?: ConversationThreadState;
  "thread_root"?: string;
};

export type ConversationPart = {
  /** type work. */
  "host"?: string;
  /** type work: the reply preview (a string). type attachment (local-attachments-v1): an image's preview object {hash, mime_type, byte_count}. */
  "preview"?: JsonValue;
  /** type text. */
  "runs"?: Array<ConversationTextRun>;
  /** type work. */
  "session"?: string;
  /** type work. Known values: running, done, failed, waiting. */
  "status"?: string;
  /** type text. */
  "text"?: string;
  /** Known values: text (text, runs), work (session, host, status, preview) and, with local-attachments-v1, attachment (hash, name, mime_type, byte_count, width, height, duration_ms, poster, preview) and link_preview (url, title, site, image; see spec/commands.md). A part of another type keeps its fields in the additional properties. */
  "type": string;
  [key: string]: unknown;
};

export type ConversationPartRef = {
  "message_id": string;
  "part_index": number;
};

export type ConversationParticipant = {
  "acp_session"?: string;
  /** Known values: mux, agent. Other values are future classes. */
  "agent_class"?: string;
  "display_name": string;
  "id": string;
  /** Known values: human, agent. Other values are future kinds. */
  "kind": string;
};

export type ConversationReaction = {
  "at": string;
  "author": string;
  "kind": ConversationReactionKind;
  "part_index": number;
};

export type ConversationReactionKind = {
  "emoji"?: string;
  /** Known values: love, like, dislike, laugh, emphasize, question. */
  "tapback"?: string;
  [key: string]: unknown;
};

export type ConversationSearchHit = {
  "author": string;
  "conversation": string;
  "created_at": string;
  "message_id": string;
  "seq": bigint;
  "snippet": string;
  "title": string;
};

export type ConversationSummary = {
  "created_at": string;
  "id": string;
  "last_message"?: ConversationMessage;
  "last_seq": bigint;
  "marked_unread"?: boolean;
  "owner": string;
  "participants": Array<ConversationParticipant>;
  "pin_position"?: bigint;
  "pinned"?: boolean;
  "read_cursors": Record<string, bigint>;
  "rev": bigint;
  "title": string;
  "updated_at": string;
};

export type ConversationTabRecord = {
  /** Agent session source (agent-session-tabs-v1); exclusive with the other sources. */
  "agent_session"?: AgentSessionSource;
  /** Conversation source: a conv_ id, with owner. */
  "conversation"?: string;
  /** Conversation source: local or cloud. */
  "owner"?: string;
  /** Page source (page-tabs-v1): the id of one of the app's own pages; exclusive with the other sources. */
  "page"?: string;
  /** What the page shows (page-tab-route-v1): a viewer's file or folder or a page's sub-view, 1 to 4096 bytes without control characters; only with page. */
  "route"?: string;
};

export type ConversationTabSplit = {
  /** The split the new split wraps whole, as split-around-v1 on split: pane must be that split's last pane and direction right or down. */
  "around"?: (Id) | null;
  /** The side of pane the new pane takes: right, down, left or up. */
  "direction": string;
  /** Caller-minted public id of the new pane (pane_ and 32 hex digits), as split-client-keys-v1; refused when it exists or ever existed. */
  "pane_id"?: (string) | null;
  /** Atomic split sizing policy applied in the same layout commit (even or halve). */
  "sizing"?: (SplitSizingPolicy) | null;
  /** Caller-minted public id of the new split (split_ and 32 hex digits), as split-client-split-id-v1; refused when it exists or ever existed. */
  "split_id"?: (string) | null;
};

export type ConversationTextRun = {
  "length": number;
  "link"?: string;
  "mention"?: string;
  "start": number;
};

export type ConversationThreadResolution = {
  "at": string;
  "by": string;
  "seq": bigint;
};

export type ConversationThreadState = {
  "owner"?: string;
  "resolved"?: ConversationThreadResolution;
  "title"?: string;
};

export type ConversationThreadStatus = "open" | "resolved";

export type ConversationThreadSummary = {
  "authors": Array<string>;
  "last_reply_at": (string) | null;
  "last_reply_seq": (bigint) | null;
  "owner"?: string;
  "reply_count": bigint;
  "resolved_at"?: string;
  "resolved_by"?: string;
  "root": string;
  "status"?: ConversationThreadStatus;
  "title"?: string;
};

export type CopyResult = {
  "mode": "screen" | "selection" | "scrollback";
  "text": string;
};

export type CursorStyle = "block" | "underline" | "bar";

export type DeadPane = {
  "dead": true;
  "id": Id;
};

export type DeclarativeLayout = ({ "type": "leaf" } & {
  "command"?: (Array<string>) | null;
  "cwd"?: (string) | null;
  "type": "leaf";
}) | ({ "type": "split" } & {
  "a": DeclarativeLayout;
  "b": DeclarativeLayout;
  "dir": SplitDirection;
  "ratio": number;
  "type": "split";
}) | ({ "type": "stack" } & {
  "expanded": Id;
  "panes": Array<Id>;
  "type": "stack";
});

/** Opaque JSON: A uint64 client id or a shared-sizing participant id string. */
export type DetachClientTarget = JsonValue;

export type DetachReason = "network" | "disconnected-by" | "host-shutdown" | "superseded";

export type EmptyResult = {
};

export type ExportLayoutResult = {
  "layout": Layout;
  "panes": Array<ExportedPane>;
};

export type ExportedPane = {
  "pane": Id;
  "surfaces": Array<Id>;
};

export type FloatingPane = {
  /** The height, 0 to 1. */
  "h": number;
  /** floating-panes-v1: the pane, still a leaf of the screen's layout; x, y, w and h are its frame as fractions of the screen's pane area. */
  "pane": Id;
  /** The width, 0 to 1. */
  "w": number;
  /** The left edge, 0 to 1. */
  "x": number;
  /** The top edge, 0 to 1. */
  "y": number;
};

export type FocusDirectionResult = {
  "pane": Id;
};

export type FrontendFocusTarget = "pane" | "machine_rail" | "workspace_rail" | "tabs_rail" | "projection_rail";

export type FrontendJournalEvent = ({ "kind": "focus" } & {
  "content_id"?: (string) | null;
  "event_id": string;
  "frontend_projection_id": string;
  "generation": string;
  "kind": "focus";
  "pane_id"?: (string) | null;
  "screen_id"?: (string) | null;
  "tab_id"?: (string) | null;
  "target": FrontendFocusTarget;
  "workspace_id"?: (string) | null;
}) | ({ "kind": "resize" } & {
  "cell_height": number;
  "cell_width": number;
  "cols": number;
  "event_id": string;
  "frontend_projection_id": string;
  "generation": string;
  "kind": "resize";
  "rows": number;
}) | ({ "kind": "viewport" } & {
  "event_id": string;
  "frontend_projection_id": string;
  "generation": string;
  "kind": "viewport";
  "offset": bigint;
  "screen_id"?: (string) | null;
  "settled": boolean;
  "target": bigint;
});

export type FrontendProjection = {
  "frontend": string;
  "projection": (JsonValue) | null;
  "projection_revision": bigint;
  "replayed"?: boolean;
  "schema_version": number;
  "scope": string;
  "subject_key": string;
};

export type GetCellPixelsResult = {
  "height_px": number;
  "surfaces": Array<CellPixelSurface>;
  "width_px": number;
};

export type GetHostSizePolicyResult = {
  "mac_participants": Array<string>;
  "policy": HostSizePolicy;
};

export type GetSizeStateResult = {
  "self_participant": (string) | null;
  "state": SizeState;
};

export type GuestUrlAcknowledgeResult = {
  "accepted": boolean;
};

export type GuestUrlClaimResult = {
  "claimed": boolean;
};

export type GuestUrlOpenResult = {
  "opened": boolean;
};

export type GuestUrlSubscribeResult = {
  "url_open_ready": boolean;
};

export type HistorySearchHit = {
  "at_ms": bigint;
  "highlights": Array<HistorySearchRange>;
  "key": string;
  "kind": string;
  "position": (bigint) | null;
  "snippet": string;
  "target": string;
  "title": string;
};

export type HistorySearchRange = {
  "end": number;
  "start": number;
};

export type HomeChiefState = "working" | "waiting" | "idle";

export type HomeInboxKind = "chief" | "direct" | "channel" | "group";

export type HomeInboxRow = {
  "activity_at": string;
  "chief"?: string;
  "chief_state"?: HomeChiefState;
  "id": string;
  "index"?: bigint;
  "kind": HomeInboxKind;
  "last_author"?: string;
  "marked_unread": boolean;
  "muted": boolean;
  "name": string;
  "owner": string;
  "pin_position"?: bigint;
  "pinned": boolean;
  "preview"?: string;
  "unread": bigint;
};

export type HostSizeMode = "smallest" | "mac" | "latest" | "priority";

export type HostSizePolicy = {
  "mode": HostSizeMode;
  "order": Array<string>;
};

export type HostSizePolicyRequest = {
  "mode": HostSizeMode;
  "order"?: (Array<string>) | null;
};

export type Id = bigint;

export type IdMapping = {
  "id": Id;
  "kind": "workspace" | "screen" | "pane" | "surface";
  "short_id": string;
};

export type IdentifyRestore = {
  "done": (bigint) | null;
  "elapsed_ms": bigint;
  "last_advance_ms": bigint;
  "phase": string;
  "total": (bigint) | null;
};

export type IdentifyResult = {
  "api_revision"?: (number) | null;
  "api_version"?: (string) | null;
  "app": "cmux-tui";
  "build_commit"?: (string) | null;
  "build_id"?: (string) | null;
  "build_time"?: (bigint) | null;
  "capabilities"?: Array<string>;
  "cli_path"?: (string) | null;
  "crate_version"?: (string) | null;
  "daemon_handoff": 1;
  "generation": string;
  "ghostty_commit"?: (string) | null;
  "install"?: (string) | null;
  "launch_snapshot_path"?: (string) | null;
  "lifecycle_ready"?: boolean;
  "machine_capabilities"?: Array<string>;
  "machine_device"?: string;
  "machine_id"?: string;
  "machine_name"?: string;
  "machine_platform"?: MachinePlatform;
  "machine_symbol"?: string;
  "min_api_revision"?: (number) | null;
  "min_api_version"?: (string) | null;
  "pid": number;
  "protocol": number;
  "registry_id": string;
  "restore"?: IdentifyRestore;
  "screen_device_id"?: (string) | null;
  "session": string;
  "session_id"?: string;
  "terminal_revision": bigint;
  "update_command"?: (string) | null;
  "version": string;
  "workspace_revision": bigint;
};

export type IdsResult = {
  "ids": Array<IdMapping>;
};

export type KittyGraphicsState = {
  "alternate_next_image_id": number;
  "alternate_replay_next_image_id": number;
  "image_bytes": bigint;
  "images": bigint;
  "inflight_bytes": bigint;
  "placements": bigint;
  "primary_next_image_id": number;
  "primary_replay_next_image_id": number;
  "replay_cursor_offset": number;
};

export type KittyImageAlias = {
  "image_id": number;
  "image_number": number;
};

export type Layout = ({ "type": "leaf" } & {
  "pane": Id;
  "type": "leaf";
}) | ({ "type": "split" } & {
  "a": Layout;
  "b": Layout;
  "dir": SplitDirection;
  "ratio": number;
  /** Stable for the lifetime of this split node. */
  "split"?: Id;
  /** The split's public id (split_ and 32 hex digits): stable across daemon restarts, and the caller-minted split_id of the split request that made it. */
  "split_id"?: string;
  "type": "split";
}) | ({ "type": "stack" } & {
  "expanded": Id;
  "panes": Array<Id>;
  "type": "stack";
});

export type LayoutColumnNode = {
  /** dock-columns-v1: the viewport edge the column is pinned to. */
  "dock"?: ColumnDock;
  "id": Id;
  "layout": Layout;
  /** rows-v1: only for a column with two or more rows. */
  "rows"?: Array<LayoutRowNode>;
  "width": number;
};

export type LayoutRowNode = {
  "height": bigint;
  "id": Id;
  "layout": Layout;
};

export type LayoutSizePaneWidth = {
  "pane": Id;
  "width": number;
};

export type LayoutSizeSplitRatio = {
  "ratio": number;
  "split": Id;
};

export type LayoutSizeValue = (LayoutSizeSplitRatio) | (LayoutSizePaneWidth);

export type LayoutUndoConfirmationRequired = {
  "closes_panes": Array<Id>;
  "confirmation_required": true;
  "revision": bigint;
  "screen": Id;
  "undone": false;
};

export type LayoutUndoResult = (LayoutUndoUndone) | (LayoutUndoConfirmationRequired);

export type LayoutUndoUndone = {
  "confirmation_required"?: false;
  "revision": bigint;
  "screen": Id;
  "undone": true;
};

export type ListAgentsResult = {
  "agents": Array<AgentRecord>;
};

export type ListPersonalKnown = {
  "personal_revision"?: (bigint) | null;
  "registry_id"?: (string) | null;
};

export type ListTerminalsResult = {
  "generation": string;
  "registry_id": string;
  "terminal_revision": bigint;
  "terminals": Array<TerminalRecord>;
};

export type ListWorkspacesHave = {
  "digests": string;
  "ids": Array<Id>;
};

export type ListWorkspacesKnown = {
  "generation"?: (string) | null;
  "pane_revision"?: (bigint) | null;
  "registry_id"?: (string) | null;
  "terminal_revision"?: (bigint) | null;
  "tree_revision"?: (string) | null;
  "workspace_revision"?: (bigint) | null;
};

export type ListWorkspacesSince = {
  "epoch": string;
  "seq": bigint;
};

/** Opaque JSON: true to take a snapshot on the first page, false for none, or the snapshot id string the first page named. */
export type ListWorkspacesSnapshot = JsonValue;

export type LivePane = {
  "active_tab": bigint;
  "focused_at"?: bigint;
  "id": Id;
  "name": (string) | null;
  /** The pane's public id. */
  "resource_id"?: (string) | null;
  "short_id"?: string;
  /** The pane's tab group runs. */
  "tab_groups"?: Array<TabGroupRun>;
  "tabs": Array<Tab>;
};

export type MachineListeningTcpResult = {
  "stdout": string;
};

export type MachinePlatform = {
  "arch": string;
  "os": string;
};

export type MachineUsage = {
  "api_equivalent_usd": number;
  "as_of": (string) | null;
  "period_days": number;
  "total_tokens": bigint;
  "vm_id": string;
};

export type MachineUsageResult = {
  "usage": (MachineUsage) | null;
};

export type MintTerminalRendererResult = {
  "endpoint": string;
  "incarnation": string;
  "protocol_version": number;
  "rights": number;
  "supports_viewer_size_priority"?: boolean;
  "terminal_id": string;
  "token": string;
  "ttl_ms": bigint;
};

export type MoveTerminalResult = {
  "changed": boolean;
  "generation": string;
  "lifecycle": TerminalLifecycle;
  "pane": (Id) | null;
  "pane_id"?: string;
  "registry_id": string;
  "replayed": boolean;
  "screen": (Id) | null;
  "screen_id"?: string;
  "surface": (Id) | null;
  "tab_id"?: string;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "terminal_resource_id"?: string;
  "terminal_revision": bigint;
  "workspace": (Id) | null;
  "workspace_id"?: string;
  "workspace_key": string;
};

export type NameSource = "user" | "auto";

export type NewRowResult = {
  "pane": Id;
  "pane_id"?: string;
  "screen_id"?: string;
  "surface": Id;
  "tab_id"?: string;
  "terminal_id"?: (string) | null;
  "terminal_incarnation"?: (string) | null;
  "terminal_resource_id"?: string;
  "transaction"?: string;
  "workspace_id"?: string;
};

export type NoteSizeActivityResult = {
  "changed": boolean;
  "participant": string;
};

export type NotificationLevel = "info" | "warning" | "error";

export type NotificationMarker = {
  "level": NotificationLevel;
  "notification": Id;
  "source"?: NotificationSource;
  "unread": boolean;
};

export type NotificationSource = "cli" | "terminal" | "agent" | "daemon";

export type NotifyResult = {
  "notification": Id;
};

export type Pane = (LivePane) | (DeadPane);

export type PaneDirection = "left" | "right" | "up" | "down";

export type PaneKind = "pty" | "browser";

export type PaneNeighborResult = {
  "pane": (Id) | null;
};

/** Opaque JSON: A pane named by its numeric id or its public pane_ id. */
export type PaneRef = JsonValue;

export type PaneSurfaceResult = {
  "pane_id"?: (string) | null;
  "replayed"?: (boolean) | null;
  "screen_id"?: string;
  "surface": Id;
  "tab_id"?: (string) | null;
  "terminal_id"?: (string) | null;
  "terminal_incarnation"?: (string) | null;
  "terminal_resource_id"?: string;
  "workspace_id"?: string;
};

export type PhoneLinkOfferResult = {
  "offered": boolean;
};

export type PingResult = {
  "build_commit"?: (string) | null;
  "ghostty_commit"?: (string) | null;
  "ok": true;
  "protocol": number;
  "version": string;
};

export type ProcessInfoResult = {
  "command": (string) | null;
  "cwd": (string) | null;
  /** Working directory of the process group that owns the PTY, read at request time. Null when the lookup fails; absent from daemons that predate the field. Clients treat absence as null. */
  "foreground_cwd"?: (string) | null;
  /** Executable path or name of the PTY foreground process-group leader, read at request time. Null when the lookup fails; absent from daemons that predate the field. Clients treat absence as null. */
  "foreground_executable"?: (string) | null;
  "pid": (number) | null;
};

export type ProgramResumeRecord = {
  "accepted_at_ms": bigint;
  "argv": Array<string>;
  "cwd": (string) | null;
  "cwd_from_key": boolean;
  "exited_at_ms": (bigint) | null;
  "owner_pid": number;
  "state": string;
  "terminal_id": string;
};

export type ProgramResumeRecordsResult = {
  "records": Array<ProgramResumeRecord>;
};

export type ProgramStatusState = "working" | "blocked" | "error" | "done";

export type ProviderWorkspaceMutationResult = {
  "key": string;
  "workspace": Id;
  "workspace_revision": bigint;
};

export type ReadScreenResult = {
  "text": string;
};

export type ReadScrollbackResult = {
  "epoch": bigint;
  "rows": Array<RenderRow>;
  "start": number;
  "total": number;
};

export type ReattachViewResult = {
  "participant": string;
  "state": SizeState;
};

export type ReleaseWorkspaceNamesResult = {
  /** Workspace names this call handed back to the automatic namer. */
  "released": bigint;
  /** User-owned names left pinned: a row renamed between the read and its release. */
  "still_pinned": bigint;
};

export type RemoteHostAppPermissions = {
  "accessibility"?: (boolean) | null;
  "screen_recording"?: (boolean) | null;
};

export type RemoteHostAppResult = {
  "host_pid": number;
  "secret": string;
  "socket": string;
};

export type RenderCursor = {
  "blink": boolean;
  "color": (ColorHex) | null;
  "style": CursorStyle;
  "visible": boolean;
  "x": number;
  "y": number;
};

export type RenderGraphicFormat = "rgb" | "rgba";

export type RenderGraphicImage = {
  "data": Base64;
  "format": RenderGraphicFormat;
  "generation": bigint;
  "height": number;
  "id": number;
  "width": number;
};

export type RenderGraphicPlacement = {
  "anchor_col"?: number;
  "anchor_row"?: number;
  "columns": number;
  "grid_cols": number;
  "grid_rows": number;
  "image_id": number;
  "ordinal": number;
  "pixel_height": number;
  "pixel_width": number;
  "placement_id": number;
  "rows": number;
  "source_height": number;
  "source_width": number;
  "source_x": number;
  "source_y": number;
  "viewport_col": number;
  "viewport_row": number;
  "viewport_visible": boolean;
  "x_offset": number;
  "y_offset": number;
  "z": number;
};

export type RenderGraphics = {
  "generation": bigint;
  "images"?: Array<RenderGraphicImage>;
  "placements": Array<RenderGraphicPlacement>;
  "removed_image_ids"?: Array<number>;
};

export type RenderGraphicsDelta = {
  "generation": bigint;
  "images"?: Array<RenderGraphicImage>;
  "placements"?: Array<RenderGraphicPlacement>;
  "removed_image_ids"?: Array<number>;
};

export type RenderRow = {
  "row": number;
  "runs": Array<RenderRun>;
};

export type RenderRun = {
  "attrs": number;
  "bg": (ColorHex) | null;
  "fg": (ColorHex) | null;
  "text": string;
  "underline"?: RenderUnderline;
  "width_hint"?: number;
};

export type RenderUnderline = "single" | "double" | "curly" | "dotted" | "dashed";

export type ReportAgentResult = {
  "session": (string) | null;
  "source": AgentReportSource;
  "state": AgentState;
  "surface": Id;
};

export type ResizeSurfaceResult = {
  "accepted": boolean;
  "reservation_id": (bigint) | null;
};

export type ResolveTerminalResult = {
  "exit": (TerminalExit) | null;
  "generation": string;
  "launch_spec": JsonValue;
  "lifecycle": TerminalLifecycle;
  "pane_id"?: string;
  "registry_id": string;
  "screen_id"?: string;
  "surface": (Id) | null;
  "tab_id"?: string;
  "tabs"?: Array<string>;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "terminal_resource_id"?: string;
  "terminal_revision": bigint;
  "workspace_id"?: string;
  "workspace_key": string;
};

export type ResourceSelectors = {
  "agent"?: (string) | null;
  "browser"?: (string) | null;
  "client"?: (string) | null;
  "frontend_projection"?: (string) | null;
  "machine"?: (string) | null;
  "notification"?: (string) | null;
  "pairing_request"?: (string) | null;
  "pane"?: (string) | null;
  "screen"?: (string) | null;
  "session"?: (string) | null;
  "sidebar_view"?: (string) | null;
  "split"?: (string) | null;
  "stream"?: (string) | null;
  "tab"?: (string) | null;
  "terminal"?: (string) | null;
  "workspace"?: (string) | null;
};

export type RowHeight = {
  "height": bigint;
  "row": Id;
};

export type RowMarkerPoint = {
  "col": number;
  "row_marker": bigint;
};

export type RunResult = {
  "already_exited": boolean;
  "exit": (TerminalExit) | null;
  "lifecycle": TerminalLifecycle;
  "pane": (Id) | null;
  "pane_id"?: string;
  "screen": (Id) | null;
  "screen_id"?: string;
  "surface": (Id) | null;
  "tab_id"?: string;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "terminal_resource_id"?: string;
  "terminal_revision": bigint;
  "workspace": (Id) | null;
  "workspace_id"?: string;
};

export type SavedTabGroupMember = {
  /** kind terminal. */
  "cwd"?: (string) | null;
  /** kind browser. Known values: webkit, cef. */
  "engine"?: (string) | null;
  /** Known values: terminal (terminal_id, cwd, title) and browser (url, engine, profile_id, title). A member of another kind keeps its fields in the additional properties. */
  "kind": string;
  /** kind browser. */
  "profile_id"?: (string) | null;
  /** kind terminal. */
  "terminal_id"?: (string) | null;
  "title"?: (string) | null;
  /** kind browser. */
  "url"?: string;
  [key: string]: unknown;
};

export type SavedTabGroupRecord = {
  /** Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors. */
  "color": string;
  "id": string;
  "members": Array<SavedTabGroupMember>;
  "name": string;
  /** The room whose bar shows the saved group (`default` for groups saved by these commands). */
  "room": string;
  "updated_at_ms": bigint;
  [key: string]: unknown;
};

export type Screen = {
  "active": boolean;
  "active_pane": Id;
  /** The screen color. */
  "color"?: (string) | null;
  /** The screen's layout columns. */
  "columns"?: Array<LayoutColumnNode>;
  /** floating-panes-v1: panes above the tiled layout, back to front. */
  "floating"?: Array<FloatingPane>;
  /** The screen group the screen is in. */
  "group"?: (string) | null;
  /** split-divider-visibility-v1: splits whose divider is hidden. */
  "hidden_dividers"?: Array<Id>;
  /** The screen icon. */
  "icon"?: (string) | null;
  "id": Id;
  "layout": Layout;
  /** Monotonic layout revision incremented on structural or ratio changes to this screen. */
  "layout_revision"?: bigint;
  "name": (string) | null;
  "panes": Array<Pane>;
  /** The screen is pinned. */
  "pinned"?: boolean;
  /** quick-terminal-v1: the screen's quick terminal. */
  "quick_terminal"?: JsonValue;
  /** The screen's public id. */
  "resource_id"?: (string) | null;
  "short_id"?: string;
  /** The viewport width the split widths are relative to. */
  "viewport_base_width"?: number;
  /** Viewport widths of splits. */
  "viewport_splits"?: Array<ViewportSplitWidth>;
  "zoomed_pane": (Id) | null;
};

export type ScreenGroupRun = {
  "collapsed": boolean;
  "color": string;
  "count": bigint;
  "icon"?: (string) | null;
  "id": string;
  "name": string;
  "saved_id": (string) | null;
  "screens": Array<Id>;
  /** The index of the run's first screen. */
  "start": bigint;
};

export type SelectionPane = {
  "active_tab": bigint;
  "focused_at": bigint;
  "id": Id;
};

export type SelectionScreen = {
  "active": boolean;
  "active_pane": Id;
  "id": Id;
  "panes": Array<SelectionPane>;
};

export type SendExpectAgent = {
  "session"?: (string) | null;
};

export type ServerStatsCommandConnections = {
  "accepted": bigint;
  "kind": string;
  "refused": bigint;
};

export type ServerStatsCommandRow = {
  "count": bigint;
  "hist": Array<bigint>;
  "kind": string;
  "max_ns": bigint;
  "name": string;
  "total_ns": bigint;
};

export type ServerStatsCommands = {
  "connections": Array<ServerStatsCommandConnections>;
  "hist_bounds_ns": Array<bigint>;
  "name_limit": bigint;
  "names": bigint;
  "rows": Array<ServerStatsCommandRow>;
};

export type ServerStatsConnections = {
  "accepted": bigint;
  "active": bigint;
  "limit": bigint;
  "peak": bigint;
  "refused": bigint;
};

export type ServerStatsDisk = {
  "checkpoints"?: (ServerStatsDiskCheckpoints) | null;
  "error": (string) | null;
  "files": Array<ServerStatsDiskFile>;
  "files_truncated": boolean;
  "files_unlisted": bigint;
  "freelist_pages": bigint;
  "journal": (ServerStatsDiskJournal) | null;
  "page_count": bigint;
  "page_size": bigint;
  "registry_bytes": bigint;
  "segments": (ServerStatsDiskSegments) | null;
  "shm_bytes": bigint;
  "wal_bytes": bigint;
};

export type ServerStatsDiskCheckpoints = {
  "budget_bytes": bigint;
  "bytes": bigint;
  "checkpoints": bigint;
  "largest_bytes": bigint;
  "over_budget": boolean;
};

export type ServerStatsDiskFile = {
  "bytes": bigint;
  "files": bigint;
  "name": string;
};

export type ServerStatsDiskJournal = {
  "estimated_live_bytes": bigint;
  "first_sequence": bigint;
  "head_sequence": bigint;
  "kinds": Array<ServerStatsDiskJournalKind>;
  "live_rows": bigint;
  "sample_bytes": bigint;
  "sample_rows": bigint;
  "sample_span_ms": bigint;
};

export type ServerStatsDiskJournalKind = {
  "budget_bytes_per_day": bigint;
  "bytes_per_day": (bigint) | null;
  "kind": string;
  "over_budget": boolean;
  "sample_bytes": bigint;
  "sample_rows": bigint;
};

export type ServerStatsDiskSegmentCodec = {
  "codec": string;
  "compressed_bytes": bigint;
  "records": bigint;
  "segments": bigint;
  "uncompressed_bytes": bigint;
};

export type ServerStatsDiskSegmentKind = {
  "kind": string;
  "segments": bigint;
};

export type ServerStatsDiskSegments = {
  "by_codec": Array<ServerStatsDiskSegmentCodec>;
  "compressed_bytes": bigint;
  "kinds": Array<ServerStatsDiskSegmentKind>;
  "records": bigint;
  "segments": bigint;
  "uncompressed_bytes": bigint;
};

export type ServerStatsHistogram = {
  "count": bigint;
  "max": bigint;
  "mean": bigint;
  "p50": bigint;
  "p90": bigint;
  "p99": bigint;
};

export type ServerStatsHookQueue = {
  "queued_events": bigint;
  "reset_dropped_events": bigint;
  "undeliverable_events": bigint;
};

export type ServerStatsJournalFollower = {
  "client": bigint;
  "connected_ms": bigint;
  "keeps_hook_rows": boolean;
  "keeps_report_rows": boolean;
  "kinds": Array<string>;
  "left_ms": (bigint) | null;
  "max_sensitivity": (string) | null;
  "remote": boolean;
  "stream_id": string;
};

export type ServerStatsJournalFollowers = {
  "followers": Array<ServerStatsJournalFollower>;
  "grace_ms": bigint;
  "hook_rows_kept": boolean;
  "journal_hook_keeps_rows": (boolean) | null;
  "keep_all_ms": bigint;
  "report_rows_kept": boolean;
};

export type ServerStatsJournalWriter = {
  "batch_size": ServerStatsHistogram;
  "batches": bigint;
  "commit_failures": bigint;
  "commit_lock_wait_us": ServerStatsHistogram;
  "commit_us": ServerStatsHistogram;
  "deadline_expiries": bigint;
  "durable_events": bigint;
  "durable_queued": bigint;
  "phase": ServerStatsWriterPhase;
  "phase_for_us": bigint;
  "receipt_wait_us": ServerStatsHistogram;
  "terminal_events": bigint;
  "terminal_queued": bigint;
};

export type ServerStatsLockDetail = {
  "by_hold_p99": Array<ServerStatsLockSiteDetail>;
  "by_hold_total": Array<ServerStatsLockSiteDetail>;
  "contended_acquisitions": bigint;
  "hold_us": ServerStatsHistogram;
  "holder": (ServerStatsLockHolder) | null;
  "last_stall": (ServerStatsLockStall) | null;
  "sites": bigint;
  "stalls": bigint;
  "wait_us": ServerStatsHistogram;
};

export type ServerStatsLockHolder = {
  "held_for_us": bigint;
  "site": string;
};

export type ServerStatsLockSite = {
  "acquisitions": bigint;
  "hold_max_us": bigint;
  "hold_total_us": bigint;
  "site": string;
};

export type ServerStatsLockSiteDetail = {
  "acquisitions": bigint;
  "hold_max_us": bigint;
  "hold_p99_us": bigint;
  "hold_total_us": bigint;
  "site": string;
  "wait_max_us": bigint;
  "wait_p99_us": bigint;
  "wait_total_us": bigint;
};

export type ServerStatsLockStall = {
  "blocker": (string) | null;
  "waited_us": bigint;
  "waiter": string;
};

export type ServerStatsLocks = {
  "registry": ServerStatsLockDetail;
  "state": ServerStatsLockDetail;
};

export type ServerStatsRegistryLock = {
  "contended_acquisitions": bigint;
  "hold_us": ServerStatsHistogram;
  "holder": (ServerStatsLockHolder) | null;
  "last_stall": (ServerStatsLockStall) | null;
  "stalls": bigint;
  "top_sites": Array<ServerStatsLockSite>;
  "wait_us": ServerStatsHistogram;
};

export type ServerStatsResourceProjection = {
  "commit_apply_us": ServerStatsHistogram;
  "commit_journal_us": ServerStatsHistogram;
  "commit_prune_us": ServerStatsHistogram;
  "commit_us": ServerStatsHistogram;
  "commits": bigint;
  "crosscheck_mismatches": bigint;
  "crosschecks": bigint;
  "diff_us": ServerStatsHistogram;
  "full_projections": bigint;
  "index_us": ServerStatsHistogram;
  "journaled_changes": ServerStatsHistogram;
  "projected_changes": ServerStatsHistogram;
  "projections": bigint;
  "read_us": ServerStatsHistogram;
  "scope_fallbacks": bigint;
  "scoped_projections": bigint;
  "written_changes": ServerStatsHistogram;
};

export type ServerStatsResult = {
  "commands"?: ServerStatsCommands;
  "connections": ServerStatsConnections;
  "disk"?: ServerStatsDisk;
  "hook_queue"?: ServerStatsHookQueue;
  "journal_followers"?: ServerStatsJournalFollowers;
  "journal_writer": (ServerStatsJournalWriter) | null;
  "locks"?: ServerStatsLocks;
  "registry_lock": ServerStatsRegistryLock;
  "resource_projection"?: ServerStatsResourceProjection;
  "schema": number;
  "uptime_ms": bigint;
  "write_path"?: ServerStatsWritePath;
};

export type ServerStatsWritePath = {
  "effect_intent_batches": bigint;
  "effect_intent_failures": bigint;
  "effect_intents": bigint;
  "registry_wal_file_bytes"?: bigint;
  "registry_wal_file_high_water_bytes"?: bigint;
  "registry_wal_frame_bytes"?: bigint;
  "request_effect_commits": bigint;
  "wal_commits"?: bigint;
  "wal_synced_commits"?: bigint;
  "writer_registry_locks": bigint;
};

export type ServerStatsWriterPhase = "idle" | "waiting_lock" | "committing";

export type SetCellPixelsResult = {
  "failures": Array<CellPixelFailure>;
  "resizes": Array<CellPixelResize>;
};

export type SetClientInfoResult = {
  "api_revision"?: number;
  "api_version"?: string;
};

export type SetHostSizePolicyResult = {
  "policy": HostSizePolicy;
};

export type SetSizeCountsResult = {
  "changed"?: boolean;
  "outcome": ViewAttachmentOutcome;
  "participant"?: string;
};

export type SetSizePolicyResult = {
  "state"?: SizeState;
};

export type SetTerminalIdlePolicyResult = {
  "idle_close_seconds": (bigint) | null;
  "terminal_id": string;
};

export type SetTerminalKeepResult = {
  "keep": boolean;
  "terminal_id": string;
  "terminal_resource_id"?: (string) | null;
};

export type SetTerminalTailPinResult = {
  "pinned": boolean;
  "terminal": string;
};

export type ShownProgramStatus = {
  "progress": (number) | null;
  "state": ProgramStatusState;
};

export type ShutdownDaemonResult = {
  "accepted": true;
  "ended_terminals"?: (bigint) | null;
  "generation": string;
  "pid": number;
};

export type SidebarPluginResult = {
  "error": (string) | null;
  "retry_after_ms": (bigint) | null;
  "surface": (Id) | null;
};

export type Size = {
  "cols": number;
  "rows": number;
};

export type SizeDetachActor = {
  "device_name"?: (string) | null;
  "display_name"?: (string) | null;
  "user_id"?: (string) | null;
};

export type SizeDeviceKind = "mac" | "iphone" | "ipad" | "tui" | "browser" | "linux" | "windows" | "unknown";

export type SizeMode = "latest" | "smallest" | "largest" | "priority" | "fixed";

export type SizeParticipant = {
  "counts": boolean;
  "counts_override": (boolean) | null;
  "device_id": (string) | null;
  "device_kind": SizeDeviceKind;
  "device_name": (string) | null;
  "display_name": (string) | null;
  "id": string;
  "priority_key": string;
  "user_id": (string) | null;
  "via": (string) | null;
  "viewport": (Size) | null;
};

export type SizePolicy = {
  "fixed"?: (Size) | null;
  "mode"?: SizeMode;
  "priority"?: Array<string>;
};

export type SizeReason = "latest" | "smallest" | "largest" | "priority" | "fixed" | "held" | "priority-fallback";

export type SizeState = {
  "cols": number;
  "generation": bigint;
  "owners": Array<string>;
  "participants": Array<SizeParticipant>;
  "policy": SizePolicy;
  "reason": SizeReason;
  "rows": number;
};

export type SizingIdentity = {
  "device_id"?: (string) | null;
  "device_kind"?: (string) | null;
  "device_name"?: (string) | null;
  "display_name"?: (string) | null;
  "user_id"?: (string) | null;
};

export type SnapshotRequestHave = {
  "generation"?: (bigint) | null;
  "offset"?: (bigint) | null;
  "snapshot_version"?: (number) | null;
};

export type SnapshotRequestResult = {
  "reason"?: (string) | null;
  "request_id"?: (string) | null;
  "retry_after_ms"?: (bigint) | null;
  "status": "accepted" | "collapsed" | "snapshot_throttled";
  "surface": Id;
};

export type SplitDirection = "right" | "down";

export type SplitRespawn = {
  "cwd"?: (string) | null;
  "engine"?: (string) | null;
  "env"?: (Record<string, string>) | null;
  "kind": string;
  "profile_id"?: (string) | null;
  "shell_args"?: (Array<string>) | null;
  "terminal_id"?: (string) | null;
  "url"?: (string) | null;
};

export type SplitSizingPolicy = "even" | "halve";

export type SurfaceResult = {
  "pane_id"?: (string) | null;
  "screen_id"?: string;
  "surface": Id;
  "tab_id"?: (string) | null;
  "terminal_id"?: (string) | null;
  "terminal_incarnation"?: (string) | null;
  "terminal_resource_id"?: string;
  /** The transaction of a new-tab request, when it sent one. */
  "transaction"?: string;
  "workspace_id"?: string;
};

export type Tab = {
  /** app-screens-v1: the app (and route) an app tab shows. */
  "app"?: JsonValue;
  /** tab-attention-v1: an agent needs the person in this tab. */
  "attention"?: (TabAttention) | null;
  /** A frontend browser's engine. */
  "browser_engine"?: (string) | null;
  "browser_error"?: (string) | null;
  "browser_frames_stalled"?: (boolean) | null;
  /** The frontend that owns the browser. */
  "browser_owner"?: (string) | null;
  /** A frontend browser's profile. */
  "browser_profile_id"?: (string) | null;
  /** Who renders a browser tab. */
  "browser_renderer"?: ("daemon" | "frontend") | null;
  "browser_source": ("external" | "launched") | null;
  "browser_status"?: ("starting" | "live" | "failed") | null;
  /** The public id of what the tab shows. */
  "content_resource_id"?: (string) | null;
  /** What a conversation tab shows. */
  "conversation"?: (ConversationTabRecord) | null;
  /** The terminal's working directory. */
  "cwd"?: (string) | null;
  "dead": boolean;
  /** terminal-state-v1: why a dead terminal ended. */
  "end"?: (JsonValue) | null;
  /** A frontend browser's favicon. */
  "favicon_url"?: (string) | null;
  /** The git branch of cwd. */
  "git_branch"?: (string) | null;
  /** cwd's checkout has a detached HEAD. */
  "git_detached"?: boolean;
  /** The tab group the tab is in. */
  "group"?: (string) | null;
  /** The record version of a terminal its host has but cannot adopt. */
  "host_record_version"?: (bigint) | null;
  "kind": "pty" | "browser" | "conversation" | "remote-terminal";
  "name": (string) | null;
  "notification"?: (NotificationMarker) | null;
  /** The tab is pinned. */
  "pinned"?: boolean;
  /** A pinned browser tab's home URL. */
  "pinned_url"?: (string) | null;
  "program_status"?: (ShownProgramStatus) | null;
  /** How the tab relaunches after a restart. */
  "relaunch"?: (JsonValue) | null;
  /** A remote terminal tab's record. */
  "remote"?: JsonValue;
  "short_id"?: string;
  "size": (Size) | null;
  "supports_clear_history_key_fallback"?: boolean;
  "surface": Id;
  /** The tab's public id. */
  "tab_resource_id"?: (string) | null;
  /** Why a terminal will end with something other than its shell although terminal hosts are on: `breakaway_denied` (Windows: the host runs inside the daemon's kill-on-close Job Object and ends when that job closes) or `host_start_failed` (no host; the daemon runs the terminal and it ends with the daemon). Null otherwise and for browser tabs. A string, not an enum: clients read an unknown value as a notice for another reason. */
  "terminal_host_fallback"?: (string) | null;
  "terminal_id"?: (string) | null;
  "terminal_incarnation"?: (string) | null;
  "terminal_resource_id"?: (string) | null;
  /** running, reconnecting, failed or exited, for a terminal tab. */
  "terminal_state"?: (string) | null;
  "title": string;
  "title_activity"?: (string) | null;
  "title_text"?: string;
  /** A browser tab's URL. */
  "url"?: (string) | null;
};

export type TabAttention = {
  /** When it was marked, in Unix milliseconds. */
  "at_ms": bigint;
  /** Why the tab needs the person. */
  "reason": string;
};

export type TabGroupEndedTerminal = {
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  [key: string]: unknown;
};

export type TabGroupOutcome = {
  /** Null when the command left no group. */
  "group": (TabGroupRecord) | null;
  "pane": (Id) | null;
  /** Members in strip order. */
  "surfaces": Array<Id>;
  /** The workspace of the group's pane. */
  "workspace": (Id) | null;
  [key: string]: unknown;
};

export type TabGroupRecord = {
  "collapsed": boolean;
  /** Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors. */
  "color": string;
  "id": string;
  /** May be empty: the group shows only its color. */
  "name": string;
  /** The linked saved group. */
  "saved_id": (string) | null;
  [key: string]: unknown;
};

export type TabGroupRun = {
  "collapsed": boolean;
  /** Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors. */
  "color": string;
  "count": bigint;
  /** tab-group-icon-v1: the group's icon string. */
  "icon"?: (string) | null;
  "id": string;
  "name": string;
  "pane"?: Id;
  "saved_id": (string) | null;
  /** Strip index of the first member. */
  "start": bigint;
  "surfaces": Array<Id>;
  [key: string]: unknown;
};

export type TabPlace = {
  /** Right after this tab of pane. */
  "after"?: (Id) | null;
  /** Right after the tab of an earlier create request of this connection for pane: the transaction of that request (1 to 128 printable ASCII). That tab does not have to be there yet. */
  "after_creation"?: (string) | null;
  /** Right before this tab of pane. */
  "before"?: (Id) | null;
  /** true: the tab joins the tab group of the tab that after, after_creation or before names. Refused with start. */
  "joins"?: (boolean) | null;
  /** true: the first tab after the pinned tabs. */
  "start"?: (boolean) | null;
};

/** Opaque JSON: A tab named by its numeric surface id or its public tab_ id. */
export type TabRef = JsonValue;

export type TerminalClipboardHost = {
  "kind": TerminalClipboardHostKind;
  "name"?: string;
};

export type TerminalClipboardHostKind = "local" | "remote" | "cloud";

export type TerminalClipboardLocation = "standard" | "selection" | "primary";

export type TerminalClipboardReplyResult = {
  "accepted": boolean;
  "granted": boolean;
};

export type TerminalClipboardSubscribeResult = {
  "clipboard_read_ready": boolean;
};

export type TerminalColorOverrides = {
  "bg": (ColorHex) | null;
  "cursor": (ColorHex) | null;
  "fg": (ColorHex) | null;
};

export type TerminalColors = {
  "bg": (ColorHex) | null;
  "cursor"?: (ColorHex) | null;
  "cursor_blink"?: (boolean) | null;
  "cursor_style"?: (CursorStyle) | null;
  "fg": (ColorHex) | null;
  "overrides"?: TerminalColorOverrides;
  "palette"?: Record<string, ColorHex>;
  "selection_bg": (ColorHex) | null;
  "selection_fg": (ColorHex) | null;
};

export type TerminalCommandContext = {
  "command": (string) | null;
  "cwd": (string) | null;
  "exit_code": (number) | null;
  "output": string;
  "text": string;
  "truncated": boolean;
};

export type TerminalCommandContextIntent = "context" | "fix";

export type TerminalCommandContextResult = {
  "context": (TerminalCommandContext) | null;
};

export type TerminalCommandDeleteResult = {
  "deleted": bigint;
};

export type TerminalCommandHistoryResult = {
  "enabled": boolean;
  "retention_days": number;
};

export type TerminalCommandList = {
  "commands": Array<TerminalCommandRecord>;
  "deletions": string;
  "registry_id": string;
  "retention_days": number;
  "truncated": boolean;
};

export type TerminalCommandRecord = {
  "command": (string) | null;
  "cwd": (string) | null;
  "duration_ms": string;
  "exit_code": (number) | null;
  "id": string;
  "started_at_ms": string;
  "terminal_id": string;
};

export type TerminalEventsResult = {
  "events": Array<TerminalRegistryEvent>;
  "generation": string;
  "registry_id": string;
  "terminal_revision": bigint;
};

export type TerminalExit = {
  "exited_at_ms": bigint;
  "outcome": TerminalExitOutcome;
};

export type TerminalExitOutcome = ({ "kind": "exit" } & {
  "code": number;
  "kind": "exit";
}) | ({ "kind": "signal" } & {
  "core_dumped": boolean;
  "kind": "signal";
  "signal": number;
}) | ({ "kind": "unknown" } & {
  "kind": "unknown";
  "reason": string;
});

export type TerminalHistoryPage = {
  "data": string;
  "marker": bigint;
  "rows": number;
};

export type TerminalHistoryPagesResult = {
  "done": boolean;
  "marker_epoch": bigint;
  "next_before"?: (bigint) | null;
  "pages": Array<TerminalHistoryPage>;
  "snapshot_version": number;
  "surface": Id;
};

export type TerminalKey = "unidentified" | "backquote" | "backslash" | "bracket-left" | "bracket-right" | "comma" | "digit0" | "digit1" | "digit2" | "digit3" | "digit4" | "digit5" | "digit6" | "digit7" | "digit8" | "digit9" | "equal" | "a" | "b" | "c" | "d" | "e" | "f" | "g" | "h" | "i" | "j" | "k" | "l" | "m" | "n" | "o" | "p" | "q" | "r" | "s" | "t" | "u" | "v" | "w" | "x" | "y" | "z" | "minus" | "period" | "quote" | "semicolon" | "slash" | "backspace" | "enter" | "space" | "tab" | "delete" | "end" | "home" | "insert" | "page-down" | "page-up" | "arrow-down" | "arrow-left" | "arrow-right" | "arrow-up" | "numpad0" | "numpad1" | "numpad2" | "numpad3" | "numpad4" | "numpad5" | "numpad6" | "numpad7" | "numpad8" | "numpad9" | "numpad-add" | "numpad-backspace" | "numpad-comma" | "numpad-decimal" | "numpad-divide" | "numpad-enter" | "numpad-equal" | "numpad-multiply" | "numpad-subtract" | "numpad-up" | "numpad-down" | "numpad-right" | "numpad-left" | "numpad-begin" | "numpad-home" | "numpad-end" | "numpad-insert" | "numpad-delete" | "numpad-page-up" | "numpad-page-down" | "escape" | "f1" | "f2" | "f3" | "f4" | "f5" | "f6" | "f7" | "f8" | "f9" | "f10" | "f11" | "f12" | "f13" | "f14" | "f15" | "f16" | "f17" | "f18" | "f19" | "f20";

export type TerminalKeyAction = "press" | "release" | "repeat";

export type TerminalKeyInput = {
  "action"?: (TerminalKeyAction) | null;
  "base_layout_codepoint"?: (string) | null;
  "composing"?: boolean;
  "consumed_mods": TerminalModifiers;
  "key": TerminalKey;
  "macos_option_as_alt": boolean;
  "mods": TerminalModifiers;
  "shifted_codepoint"?: (string) | null;
  "unshifted_codepoint"?: (string) | null;
  "utf8": string;
};

export type TerminalLastCommand = {
  "command": string;
  "ended_at_ms": string;
  "exit_code": (number) | null;
  "started_at_ms": string;
};

export type TerminalLastCommandResult = {
  "last_command": (TerminalLastCommand) | null;
  "terminal_id": string;
};

export type TerminalLifecycle = "launching" | "adopting" | "running" | "exited" | "tombstoned";

export type TerminalModifiers = {
  "alt": boolean;
  "caps_lock": boolean;
  "control": boolean;
  "num_lock": boolean;
  "shift": boolean;
  "super": boolean;
};

export type TerminalPlacement = {
  "already_exited": boolean;
  "exit": (TerminalExit) | null;
  "generation": string;
  "key": string;
  "lifecycle": TerminalLifecycle;
  "pane": (Id) | null;
  "pane_id"?: string;
  "registry_id": string;
  "replayed": boolean;
  "screen": (Id) | null;
  "screen_id"?: string;
  "surface": (Id) | null;
  "tab_id"?: string;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "terminal_resource_id"?: string;
  "terminal_revision": bigint;
  "workspace": (Id) | null;
  "workspace_id"?: string;
};

export type TerminalPortsListener = {
  /** The loopback address that accepted the daemon's connect: 127.0.0.1 or ::1. */
  "bound": string;
  /** The host as the terminal printed it: localhost, 127.0.0.1, 0.0.0.0, [::1], ... */
  "host": string;
  "port": number;
  /** The printed URL, or http://HOST:PORT/ when the text had no scheme. */
  "url": string;
};

export type TerminalPortsResult = {
  /** Ports the text names that refused the connect. */
  "closed": Array<number>;
  "listeners": Array<TerminalPortsListener>;
  "surface": Id;
};

export type TerminalReadRangeResult = {
  "surface": Id;
  "text": string;
  "truncated": boolean;
};

export type TerminalRecord = {
  "exit": (TerminalExit) | null;
  "launch_spec": JsonValue;
  "lifecycle": TerminalLifecycle;
  "terminal_id": string;
  "terminal_incarnation": (string) | null;
  "workspace_key": string;
};

export type TerminalRegistryEvent = {
  "kind": string;
  "mutation_id": string;
  "origin": string;
  "result": JsonValue;
  "terminal_id": string;
  "terminal_revision": bigint;
  "workspace_key": string;
};

export type TerminalResourceHost = {
  "cpu_ns": bigint;
  "memory_bytes": bigint;
  "pid": number;
};

export type TerminalResourceProcess = {
  "cpu_ns": bigint;
  "memory_bytes": bigint;
  "name": string;
  "pid": number;
  "ppid": number;
};

export type TerminalResources = {
  "host": (TerminalResourceHost) | null;
  "pid": (number) | null;
  "processes": Array<TerminalResourceProcess>;
  "surface": Id;
  "terminal_id": (string) | null;
  "truncated": boolean;
};

export type TerminalResourcesResult = {
  "missing": Array<Id>;
  "sampled_at_ns": bigint;
  "terminals": Array<TerminalResources>;
};

export type TerminalResumeCommandResult = {
  "command": (string) | null;
  "terminal_id": string;
};

export type Tree = {
  "changed"?: Array<Workspace>;
  "delta"?: boolean;
  "epoch"?: string;
  "generation"?: string;
  /** The sidebar workspace groups. */
  "groups"?: Array<WorkspaceGroup>;
  "held"?: boolean;
  /** How many lines the connection had written when the tree was read: a later line may carry a change the tree lacks. */
  "lines_written_before_read"?: bigint;
  "next"?: bigint;
  "order"?: Array<Id>;
  "page_tree_revision"?: string;
  "pane_revision"?: bigint;
  "registry_id"?: string;
  "removed"?: Array<Id>;
  "renumbered"?: Array<Array<Id>>;
  "renumbered_h"?: string;
  "seq"?: bigint;
  "since_stale"?: boolean;
  "snapshot"?: string;
  "snapshot_expired"?: boolean;
  "terminal_revision"?: bigint;
  "too_large"?: boolean;
  "total"?: bigint;
  "tree_revision"?: string;
  "unchanged"?: boolean;
  "workspace_revision"?: bigint;
  "workspaces": Array<Workspace>;
};

export type ViewAttachmentOutcome = "applied" | "passive" | "superseded";

export type ViewportPaneWidthResult = {
  "width": number;
};

export type ViewportSplitWidth = {
  "split": Id;
  "width": number;
};

export type VtStateResult = {
  "cols": number;
  "data": Base64;
  "kitty_graphics_state"?: KittyGraphicsState;
  "kitty_image_aliases"?: Array<KittyImageAlias>;
  "rows": number;
};

export type WaitForResult = {
  "elapsed_ms": bigint;
  "matched": true;
  "text": string;
};

export type Workspace = {
  "active": boolean;
  /** The app an app workspace shows. */
  "app"?: (string) | null;
  /** The workspace color. */
  "color"?: (string) | null;
  /** The sidebar group the workspace is in. */
  "group"?: (string) | null;
  /** The row's digest, for a connection that declared list-workspaces-row-digest-v1: sent back in have. */
  "h"?: string;
  /** The workspace icon. */
  "icon"?: (string) | null;
  "id": Id;
  /** workspace-keep-awake-v1: the freeing timer never ends this workspace's shells. */
  "keep_awake"?: boolean;
  "key"?: string;
  /** What the workspace is. */
  "kind"?: "normal" | "home" | "app";
  /** workspace-label-v1: the name the workspace's sidebar row shows, as the frontend drawing it published it (set-workspace-label). In memory only. */
  "label"?: (string) | null;
  /** The person marked the workspace unread. */
  "marked_unread"?: boolean;
  "name": string;
  "name_revision"?: string;
  "name_source"?: NameSource;
  /** The workspace is pinned. */
  "pinned"?: boolean;
  /** workspace-recovered-v1: every tab is a recovered terminal. */
  "recovered"?: boolean;
  /** The workspace's public id. */
  "resource_id"?: (string) | null;
  /** Whether the workspace runs, on servers that can put a workspace to sleep. Absent means unknown. */
  "run_state"?: "running" | "asleep" | "waking" | "failed";
  /** The workspace's screen group runs. */
  "screen_groups"?: Array<ScreenGroupRun>;
  "screens": Array<Screen>;
  "short_id"?: string;
  /** The workspace title. */
  "title"?: (string) | null;
  /** Tabs with an unread notification. */
  "unread_count"?: bigint;
};

export type WorkspaceFirstTab = ({ "kind": "browser" } & {
  "activate"?: boolean;
  "cols"?: (number) | null;
  "engine": string;
  "favicon_url"?: (string) | null;
  "idempotency_key"?: (string) | null;
  "kind": "browser";
  "owner"?: (string) | null;
  "profile_id"?: (string) | null;
  "rows"?: (number) | null;
  "title"?: (string) | null;
  "url": string;
});

export type WorkspaceGroup = {
  "collapsed": boolean;
  "color": (string) | null;
  "id": string;
  "index": bigint;
  "name": string;
};

export type WorkspaceMutationResult = {
  "changed"?: boolean;
  /** close-workspace with end_terminals and report_closed_ids: the closed.list groups the close stored, oldest first; closed.reopen of each restores exactly what it closed. */
  "closed_ids"?: Array<string>;
  /** create-workspace with first_tab (workspace-first-tab-v1): the new-frontend-browser-tab reply for the workspace's first tab. */
  "first_tab"?: JsonValue;
  "generation": string;
  "index": bigint;
  "key": string;
  "registry_id": string;
  "replayed": boolean;
  "workspace": Id;
  "workspace_revision": bigint;
};

export type ZoomPaneResult = {
  "pane": Id;
  "zoomed": boolean;
  "zoomed_pane": (Id) | null;
};
