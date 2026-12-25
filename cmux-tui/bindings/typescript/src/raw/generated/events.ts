/* This file is generated. Do not edit by hand. */
/* cmux-tui mux protocol 12; the IR SHA-256 is SDK_IR_SHA256 in metadata.ts. */


import type * as T from "./types.js";

/** Protocol v12; emission: emitted; streams: control. */
export type ActivityChangedEvent = { event: "activity-changed" } & {
  "activity": T.ActivitySnapshot;
};

/** Protocol v11; emission: emitted; streams: subscribe. */
export type AgentChangedEvent = { event: "agent-changed" } & {
  /** Adapter identity when the producer knows it; absent from protocol-11 event senders and null when no adapter was identified. */
  "agent"?: (string) | null;
  /** The harness's own session id that the agent's hooks reported (`claude`, `codex` session ids), checked to `[A-Za-z0-9._:-]` and at most 256 bytes; null when no hook reported one or it isn't portable (a session-less adapter's local token). Hook reports keep `session` for a human label, so clients find a terminal's agent session by this. */
  "agent_session_id"?: (string) | null;
  /** The terminal agent's last prompt (at most 200 characters), kept in daemon memory only: never journaled or persisted; null when none since the agent started or the daemon restarted. */
  "last_prompt"?: (string) | null;
  "session": (string) | null;
  /** When the agent entered `state` (Unix ms). A report that keeps the state keeps it; after a daemon restart it is the last report's time. Absent from older senders: use `updated_at_ms`. */
  "since_ms"?: bigint;
  "source": T.AgentSource;
  "state": T.AgentState;
  "surface": T.Id;
  /** The terminal's public id (`term_…`). The record's `surface` is the terminal's first tab placement; a client finds every tab that shows the terminal by this id, whatever surface a restore or a reopen gave the tab. */
  "terminal_id"?: string;
  "updated_at_ms": bigint;
};

/** Protocol v12; emission: emitted; streams: attach-byte. */
export type AgentCliFrameEvent = { event: "agent-cli-frame" } & {
  "base": (bigint) | null;
  "cols": number;
  "cursor_visible": boolean;
  "cursor_x": number;
  "cursor_y": number;
  "data": T.Base64;
  "frame": bigint;
  "rows": number;
  "stream": string;
  "surface": T.Id;
};

/** Protocol v12; emission: emitted; streams: attach-byte. */
export type AgentCliLeanEvent = { event: "agent-cli-lean" } & {
  "f": T.Base64;
  "surface": T.Id;
};

/** Protocol v12; emission: emitted; streams: control. */
export type AgentInventoryChangedEvent = { event: "agent-inventory-changed" } & {
  "machine": string;
  "revision": bigint;
  "watch_id": string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type AgentInventoryWatchEndedEvent = { event: "agent-inventory-watch-ended" } & {
  "machine": string;
  "reason": string;
  "watch_id": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type AgentPresenceChangedEvent = { event: "agent-presence-changed" } & {
  /** What the agent is doing now; null clears the surface's presence and every other field is then null. */
  "activity": (T.AgentPresenceActivity) | null;
  /** Adapter identity (claude, codex, ...). */
  "agent": (string) | null;
  /** The 1-based line the tool call targets, when the tool input names one. */
  "line": (bigint) | null;
  /** The file the tool call targets, when the tool input names one. */
  "path": (string) | null;
  /** The agent's portable session id, a stable identity for colour. */
  "session": (string) | null;
  "surface": T.Id;
  /** The native tool name of the current or last tool call. */
  "tool": (string) | null;
  /** When the hook observed the event; null on clear. */
  "updated_at_ms": (bigint) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type AgentSessionShareChangedEvent = { event: "agent-session-share-changed" } & {
  "session": string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type AppsCloudMachineEvent = { event: "apps-cloud-machine" } & {
  "kind": "record" | "live" | "lost";
  "machine": string;
  "record"?: T.JsonValue;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type BellEvent = { event: "bell" } & {
  "surface": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type BookmarksChangedEvent = { event: "bookmarks-changed" } & {
  "bookmarks_revision": bigint;
  "browser_profile_id": string;
};

/** Protocol v6; emission: emitted; streams: attach-browser. */
export type BrowserStateEvent = { event: "browser-state" } & {
  "cols": number;
  "error": (string) | null;
  /** The initial browser-state includes the latest frame when one exists; later state updates omit it. */
  "frame"?: (T.BrowserFrame) | null;
  "frames_stalled": boolean;
  "rows": number;
  "status": "starting" | "live" | "failed";
  "surface": T.Id;
  "title": string;
  "url": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ChiefChangedEvent = { event: "chief-changed" } & {
  "change": "created" | "updated" | "deleted";
  "chief": string;
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type ClientAttachedEvent = { event: "client-attached" } & {
  "client": bigint;
  "kind": (string) | null;
  "name": (string) | null;
  "transport": "unix" | "ws";
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type ClientChangedEvent = { event: "client-changed" } & {
  "client": bigint;
  "kind": (string) | null;
  "name": (string) | null;
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type ClientDetachedEvent = { event: "client-detached" } & {
  "client": bigint;
};

/** Protocol v12; emission: emitted; streams: control. */
export type ClientDisconnectedByEvent = { event: "client-disconnected-by" } & {
  "by"?: T.SizeDetachActor;
};

/** Protocol v9; emission: serialized-never-emitted; streams: subscribe. */
export type ClientListInvalidatedEvent = { event: "client-list-invalidated" } & {
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationChangedEvent = { event: "cloud-conversation-changed" } & {
  "account"?: string;
  "change": (T.JsonValue) | null;
  "conversation": string;
  "rev": bigint;
  "seq": bigint;
  "transaction": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationLiveEvent = { event: "cloud-conversation-live" } & {
  "account"?: string;
  "conversation": string;
  "frame": (T.JsonValue) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationPresenceEvent = { event: "cloud-conversation-presence" } & {
  "account"?: string;
  "conversation": string;
  "participants": Array<T.CloudConversationPresenceParticipant>;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationResyncedEvent = { event: "cloud-conversation-resynced" } & {
  "account"?: string;
  "conversation": string;
  "messages": (T.JsonValue) | null;
  "rev": bigint;
  "seq": bigint;
  "summary": (T.JsonValue) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationRunChangedEvent = { event: "cloud-conversation-run-changed" } & {
  "account"?: string;
  "conversation": string;
  "run": (T.JsonValue) | null;
  "steps": Array<T.JsonValue>;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudConversationTypingEvent = { event: "cloud-conversation-typing" } & {
  "account"?: string;
  "conversation": string;
  "on": boolean;
  "participant": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudHostReplicaNeededEvent = { event: "cloud-host-replica-needed" } & {
  "expires_at"?: (bigint) | null;
  "reason": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudInboxChangedEvent = { event: "cloud-inbox-changed" } & {
  "account"?: string;
  "entries": (T.JsonValue) | null;
  "seq": bigint;
  "transaction": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudInboxResetEvent = { event: "cloud-inbox-reset" } & {
  "account"?: string;
  "seq": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudMuxResyncedEvent = { event: "cloud-mux-resynced" } & {
  "account"?: string;
  "pending": (T.JsonValue) | null;
  "seq": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudMuxWakeEvent = { event: "cloud-mux-wake" } & {
  "account"?: string;
  "seq": bigint;
  "wakes": (T.JsonValue) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudSessionNeededEvent = { event: "cloud-session-needed" } & {
  "expires_at"?: (bigint) | null;
  "reason": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type CloudSubscriptionStateEvent = { event: "cloud-subscription-state" } & {
  "account"?: string;
  "conversation"?: (string) | null;
  "reason"?: (string) | null;
  "scope": string;
  "state": string;
};

/** Protocol v6; emission: emitted; streams: attach-byte. */
export type ColorsChangedEvent = { event: "colors-changed" } & {
  "bg": (T.ColorHex) | null;
  "cursor"?: (T.ColorHex) | null;
  "cursor_blink"?: (boolean) | null;
  "cursor_style"?: (T.CursorStyle) | null;
  "fg": (T.ColorHex) | null;
  "overrides"?: T.TerminalColorOverrides;
  "palette"?: Record<string, T.ColorHex>;
  "selection_bg": (T.ColorHex) | null;
  "selection_fg": (T.ColorHex) | null;
  "surface"?: T.Id;
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type ConfigReloadRequestedEvent = { event: "config-reload-requested" } & {
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationChangedEvent = { event: "conversation-changed" } & {
  "change": (T.JsonValue) | null;
  "conversation": string;
  "rev": bigint;
  "transaction": (string) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationDraftEvent = { event: "conversation-draft" } & {
  "conversation": string;
  "item": T.JsonValue;
  "participant": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationInboxChangedEvent = { event: "conversation-inbox-changed" } & {
  "conversation": string;
  "marked_unread": boolean;
  "participant": string;
  "pin_position"?: bigint;
  "pinned": boolean;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationLiveEvent = { event: "conversation-live" } & {
  "conversation": string;
  "frame": (T.JsonValue) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationRunChangedEvent = { event: "conversation-run-changed" } & {
  "conversation": string;
  "run": (T.JsonValue) | null;
  "steps": Array<T.JsonValue>;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationScheduledChangedEvent = { event: "conversation-scheduled-changed" } & {
  "conversation": string;
  "participant": string;
  "removed"?: T.JsonValue;
  "scheduled"?: T.JsonValue;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ConversationTypingEvent = { event: "conversation-typing" } & {
  "conversation": string;
  "on": boolean;
  "participant": string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type DaemonShutdownEvent = { event: "daemon-shutdown" } & {
  "restart"?: boolean;
};

/** Protocol v5; emission: emitted; streams: attach-byte, attach-render, attach-browser. */
export type DetachedEvent = { event: "detached" } & {
  "by"?: T.SizeDetachActor;
  "reason"?: T.DetachReason;
  "scope"?: string;
  "surface": T.Id;
  "view"?: string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type DeviceSetupStepEvent = { event: "device-setup-step" } & {
  "detail": string;
  "device": string;
  "fix": string;
  "state": string;
  "step": string;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type EmptyEvent = { event: "empty" } & {
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type FeedReportsChangedEvent = { event: "feed-reports-changed" } & {
  "revision": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type FeedViewChangedEvent = { event: "feed-view-changed" } & {
  "changed": Array<string>;
  "revision": bigint;
};

/** Protocol v6; emission: emitted; streams: attach-browser. */
export type FrameEvent = { event: "frame" } & {
  "data": T.Base64;
  "height": number;
  "seq": bigint;
  "surface": T.Id;
  "width": number;
};

/** Protocol v7; emission: emitted; streams: subscribe. */
export type FrontendProjectionChangedEvent = { event: "frontend-projection-changed" } & {
  "frontend": string;
  "mutation_id": string;
  "origin": string;
  "projection_revision": bigint;
  "scope": string;
  "subject_key": string;
};

/** Protocol v10; emission: emitted; streams: subscribe. */
export type GraphicsStatusEvent = { event: "graphics-status" } & {
  "attempts"?: number;
  "cell_height"?: number;
  "cell_width"?: number;
  "error"?: string;
  "kind": "kitty-image-budget-worker-start-failed" | "kitty-image-budget-update-failed" | "cell-pixel-update-retries-exhausted";
  "remaining"?: bigint;
  "retry_exhausted"?: boolean;
  "summary"?: string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type HistoryChangedEvent = { event: "history-changed" } & {
  "kinds": Array<string>;
  "revision": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type KeybindingsChangedEvent = { event: "keybindings-changed" } & {
  "origin": "user" | "cli" | "mcp" | "script" | "remote" | "app" | "file";
  "revision": bigint;
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type LayoutChangedEvent = { event: "layout-changed" } & {
  "active_pane"?: T.Id;
  "layout"?: T.Layout;
  /** Monotonic layout revision of the screen after this layout change. */
  "layout_revision"?: bigint;
  "screen": T.Id;
  "transaction"?: string;
  "workspace"?: T.Id;
  "zoomed_pane"?: (T.Id) | null;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type MachineUsageChangedEvent = { event: "machine-usage-changed" } & {
  "usage": (T.MachineUsage) | null;
};

/** Protocol v6; emission: emitted; streams: subscribe, attach-byte, attach-browser. */
export type NotificationEvent = { event: "notification" } & {
  "body": string;
  "desktop"?: boolean;
  "level": T.NotificationLevel;
  "notification": T.Id;
  "reply"?: boolean;
  "source"?: T.NotificationSource;
  "surface": (T.Id) | null;
  "title": string;
};

/** Protocol v5; emission: emitted; streams: attach-byte. */
export type OutputEvent = { event: "output" } & {
  "colors"?: T.TerminalColors;
  "data": T.Base64;
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe, attach-byte, attach-render, attach-browser. */
export type OverflowEvent = { event: "overflow" } & {
  "error": string;
  "scope"?: "surface";
  "surface"?: T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe. */
export type PairingRequestedEvent = { event: "pairing-requested" } & {
  "code": string;
  "expires_in": bigint;
  "peer": string;
  "request": bigint;
};

/** Protocol v7; emission: emitted; streams: subscribe. */
export type PairingResolvedEvent = { event: "pairing-resolved" } & {
  "request": bigint;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type PaneAddedEvent = { event: "pane-added" } & {
  "entity": T.Pane;
  "index": bigint;
  "pane": T.Id;
  "screen": T.Id;
  "workspace": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type PaneClosedEvent = { event: "pane-closed" } & {
  "entity": T.Pane;
  "index": bigint;
  "pane": T.Id;
  "screen": T.Id;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ParticipantAvatarChangedEvent = { event: "participant-avatar-changed" } & {
  "avatar": (T.JsonValue) | null;
  "participant": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type PersonalChangedEvent = { event: "personal-changed" } & {
  "personal_revision": bigint;
  "pins"?: T.JsonValue;
  "previous_revision"?: bigint;
  "workspaces"?: T.JsonValue;
};

/** Protocol v12; emission: emitted; streams: control. */
export type PhoneOpenLinkEvent = { event: "phone-open-link" } & {
  "terminal_id": string;
  "url": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ProgramStatusChangedEvent = { event: "program-status-changed" } & {
  "program_status": (T.ShownProgramStatus) | null;
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: attach-render. */
export type RenderDeltaEvent = { event: "render-delta" } & {
  "cursor": T.RenderCursor;
  "default_bg"?: T.ColorHex;
  "default_fg"?: T.ColorHex;
  "full": boolean;
  "graphics"?: T.RenderGraphicsDelta;
  "history_epoch"?: bigint;
  "rows": Array<T.RenderRow>;
  "scrollback_rows"?: number;
  "size"?: T.Size;
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: attach-render. */
export type RenderStateEvent = { event: "render-state" } & {
  "cursor": T.RenderCursor;
  "default_bg": T.ColorHex;
  "default_fg": T.ColorHex;
  "graphics"?: T.RenderGraphics;
  "history_epoch": bigint;
  "rows": Array<T.RenderRow>;
  "scrollback_rows": number;
  "size": T.Size;
  "surface": T.Id;
};

/** Protocol v6; emission: emitted; streams: attach-byte. */
export type ResizedEvent = { event: "resized" } & {
  "colors"?: T.TerminalColors;
  "cols": number;
  /** Protocol 6 compatibility field. */
  "data"?: T.Base64;
  "history_rows_omitted"?: bigint;
  "kitty_graphics_state"?: T.KittyGraphicsState;
  "kitty_image_aliases"?: Array<T.KittyImageAlias>;
  "replay"?: T.Base64;
  "rows": number;
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type ScreenAddedEvent = { event: "screen-added" } & {
  "entity": T.Screen;
  "index": bigint;
  "screen": T.Id;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe-deltas. */
export type ScreenChangedEvent = { event: "screen-changed" } & {
  "entity": T.Screen;
  "index"?: (bigint) | null;
  "screen": T.Id;
  /** The numeric transaction of the request that changed the screen (set-column-dock, set-row-heights, float-pane), as a decimal string, when it sent one. */
  "transaction"?: (string) | null;
  "workspace": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type ScreenClosedEvent = { event: "screen-closed" } & {
  "entity": T.Screen;
  "index": bigint;
  "screen": T.Id;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type ScreenDeviceChangedEvent = { event: "screen-device-changed" } & {
  /** The authenticated worker screen UUID, or null when the worker is unavailable. */
  "screen_device_id": (string) | null;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type ScreenRenamedEvent = { event: "screen-renamed" } & {
  "entity": T.Screen;
  "screen": T.Id;
  "workspace": T.Id;
};

/** Protocol v6; emission: emitted; streams: subscribe, attach-byte, attach-render, attach-browser. */
export type ScrollChangedEvent = { event: "scroll-changed" } & {
  "at_bottom": boolean;
  "offset": bigint;
  "surface": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe-deltas. */
export type SelectionChangedEvent = { event: "selection-changed" } & {
  "active": boolean;
  "active_workspace": (T.Id) | null;
  "screens": Array<T.SelectionScreen>;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type SettingsChangedEvent = { event: "settings-changed" } & {
  "keys": Array<string>;
  "origin": "user" | "cli" | "mcp" | "script" | "remote" | "app" | "file";
  "revision": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type SidebarDocChangedEvent = { event: "sidebar-doc-changed" } & {
  "changes": Array<T.JsonValue>;
  "previous_revision": string;
  "revision": string;
};

/** Protocol v12; emission: emitted; streams: subscribe, attach-byte, attach-render. */
export type SizeStateEvent = { event: "size-state" } & {
  "self_participant"?: string;
  "state": T.SizeState;
  "surface": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type StashChangedEvent = { event: "stash-changed" } & {
  "revision": bigint;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type StatusEvent = { event: "status" } & {
  "message": string;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type SurfaceExitedEvent = { event: "surface-exited" } & {
  "surface": T.Id;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type SurfaceOutputEvent = { event: "surface-output" } & {
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe. */
export type SurfaceResizeFailedEvent = { event: "surface-resize-failed" } & {
  "cols": number;
  "error": string;
  "reservation_id": (bigint) | null;
  "retry_after_ms": (bigint) | null;
  "rows": number;
  "surface": T.Id;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type SurfaceResizedEvent = { event: "surface-resized" } & {
  "cols": number;
  "reservation_id": (bigint) | null;
  "rows": number;
  "surface": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type TabAddedEvent = { event: "tab-added" } & {
  "entity": T.Tab;
  "index": bigint;
  "pane": T.Id;
  "screen": T.Id;
  "surface": T.Id;
  /** The transaction of the create request that made the tab, when it sent one (conversation-tab-transaction-v1, tab-create-place-v1). */
  "transaction"?: (string) | null;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: subscribe-deltas. */
export type TabChangedEvent = { event: "tab-changed" } & {
  "entity": T.Tab;
  "index"?: (bigint) | null;
  "pane": T.Id;
  "screen": T.Id;
  "surface": T.Id;
  "transaction"?: (string) | null;
  "workspace": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type TabClosedEvent = { event: "tab-closed" } & {
  "entity": T.Tab;
  "index": bigint;
  "pane": T.Id;
  "screen": T.Id;
  "surface": T.Id;
  "workspace": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type TabRenamedEvent = { event: "tab-renamed" } & {
  "entity": T.Tab;
  "pane": T.Id;
  "screen": T.Id;
  "surface": T.Id;
  "workspace": T.Id;
};

/** Protocol v12; emission: emitted; streams: control. */
export type TerminalClipboardReadEvent = { event: "terminal-clipboard-read" } & {
  "host": T.TerminalClipboardHost;
  "location": T.TerminalClipboardLocation;
  "request_id": string;
  "terminal_id": string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type TerminalClipboardReadCancelledEvent = { event: "terminal-clipboard-read-cancelled" } & {
  "request_id": string;
};

/** Protocol v12; emission: emitted; streams: control. */
export type TerminalInputUnclaimedEvent = { event: "terminal-input-unclaimed" } & {
  "bytes_base64": T.Base64;
  "reason": string;
  "terminal_id": string;
};

/** Protocol v12; emission: emitted; streams: subscribe. */
export type TerminalReapedEvent = { event: "terminal-reaped" } & {
  "grace_ms": bigint;
  "terminal": (string) | null;
  "terminal_id": string;
};

/** Protocol v9; emission: emitted; streams: subscribe. */
export type TerminalRegistryChangedEvent = { event: "terminal-registry-changed" } & {
  "generation": string;
  "refetch": "terminal-events-or-list-terminals";
  "registry_id": string;
  "terminal_revision": bigint;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type TitleChangedEvent = { event: "title-changed" } & {
  "activity"?: (string) | null;
  "surface": T.Id;
  "text"?: string;
  "title"?: string;
};

/** Protocol v5; emission: emitted; streams: subscribe. */
export type TreeChangedEvent = { event: "tree-changed" } & {
};

/** Protocol v12; emission: emitted; streams: control. */
export type UrlOpenEvent = { event: "url-open" } & {
  "request_id": string;
  "terminal_id": string;
  "url": string;
};

/** Protocol v5; emission: emitted; streams: attach-byte. */
export type VtStateEvent = { event: "vt-state" } & {
  "colors"?: T.TerminalColors;
  "cols": number;
  "data": T.Base64;
  "history_rows_omitted"?: bigint;
  "history_rows_skipped"?: bigint;
  "kitty_graphics_state"?: T.KittyGraphicsState;
  "kitty_image_aliases"?: Array<T.KittyImageAlias>;
  "rows": number;
  "surface": T.Id;
};

/** Protocol v6; emission: emitted; streams: subscribe. */
export type WindowTitleRequestedEvent = { event: "window-title-requested" } & {
  "title": string;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type WorkspaceAddedEvent = { event: "workspace-added" } & {
  "entity": T.Workspace;
  "generation": string;
  "index": bigint;
  "mutation_id"?: string;
  "origin"?: string;
  "registry_id": string;
  "workspace": T.Id;
  "workspace_revision": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe-deltas. */
export type WorkspaceChangedEvent = { event: "workspace-changed" } & {
  "entity": T.Workspace;
  "generation": string;
  "index"?: (bigint) | null;
  "mutation_id"?: string;
  "origin"?: string;
  "registry_id": string;
  "workspace": T.Id;
  "workspace_revision": bigint;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type WorkspaceClosedEvent = { event: "workspace-closed" } & {
  "entity": T.Workspace;
  "generation": string;
  "index": bigint;
  "mutation_id"?: string;
  "origin"?: string;
  "registry_id": string;
  "workspace": T.Id;
  "workspace_revision": bigint;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type WorkspaceMovedEvent = { event: "workspace-moved" } & {
  "entity": T.Workspace;
  "generation": string;
  "index": bigint;
  "mutation_id"?: string;
  "origin"?: string;
  "registry_id": string;
  "workspace": T.Id;
  "workspace_revision": bigint;
};

/** Protocol v12; emission: emitted; streams: subscribe-deltas. */
export type WorkspacePresentationChangedEvent = { event: "workspace-presentation-changed" } & {
  "entity": T.Workspace;
  "workspace": T.Id;
};

/** Protocol v7; emission: emitted; streams: subscribe-deltas. */
export type WorkspaceRenamedEvent = { event: "workspace-renamed" } & {
  "entity": T.Workspace;
  "generation": string;
  "mutation_id"?: string;
  "origin"?: string;
  "registry_id": string;
  "workspace": T.Id;
  "workspace_revision": bigint;
};

/** A forward-compatible event not known to this SDK version. */
export interface UnknownEvent {
  event: string;
  [key: string]: unknown;
}

/** Every event emitted by protocol v12. */
export type KnownCmuxEvent =
  | ActivityChangedEvent
  | AgentChangedEvent
  | AgentCliFrameEvent
  | AgentCliLeanEvent
  | AgentInventoryChangedEvent
  | AgentInventoryWatchEndedEvent
  | AgentPresenceChangedEvent
  | AgentSessionShareChangedEvent
  | AppsCloudMachineEvent
  | BellEvent
  | BookmarksChangedEvent
  | BrowserStateEvent
  | ChiefChangedEvent
  | ClientAttachedEvent
  | ClientChangedEvent
  | ClientDetachedEvent
  | ClientDisconnectedByEvent
  | CloudConversationChangedEvent
  | CloudConversationLiveEvent
  | CloudConversationPresenceEvent
  | CloudConversationResyncedEvent
  | CloudConversationRunChangedEvent
  | CloudConversationTypingEvent
  | CloudHostReplicaNeededEvent
  | CloudInboxChangedEvent
  | CloudInboxResetEvent
  | CloudMuxResyncedEvent
  | CloudMuxWakeEvent
  | CloudSessionNeededEvent
  | CloudSubscriptionStateEvent
  | ColorsChangedEvent
  | ConfigReloadRequestedEvent
  | ConversationChangedEvent
  | ConversationDraftEvent
  | ConversationInboxChangedEvent
  | ConversationLiveEvent
  | ConversationRunChangedEvent
  | ConversationScheduledChangedEvent
  | ConversationTypingEvent
  | DaemonShutdownEvent
  | DetachedEvent
  | DeviceSetupStepEvent
  | EmptyEvent
  | FeedReportsChangedEvent
  | FeedViewChangedEvent
  | FrameEvent
  | FrontendProjectionChangedEvent
  | GraphicsStatusEvent
  | HistoryChangedEvent
  | KeybindingsChangedEvent
  | LayoutChangedEvent
  | MachineUsageChangedEvent
  | NotificationEvent
  | OutputEvent
  | OverflowEvent
  | PairingRequestedEvent
  | PairingResolvedEvent
  | PaneAddedEvent
  | PaneClosedEvent
  | ParticipantAvatarChangedEvent
  | PersonalChangedEvent
  | PhoneOpenLinkEvent
  | ProgramStatusChangedEvent
  | RenderDeltaEvent
  | RenderStateEvent
  | ResizedEvent
  | ScreenAddedEvent
  | ScreenChangedEvent
  | ScreenClosedEvent
  | ScreenDeviceChangedEvent
  | ScreenRenamedEvent
  | ScrollChangedEvent
  | SelectionChangedEvent
  | SettingsChangedEvent
  | SidebarDocChangedEvent
  | SizeStateEvent
  | StashChangedEvent
  | StatusEvent
  | SurfaceExitedEvent
  | SurfaceOutputEvent
  | SurfaceResizeFailedEvent
  | SurfaceResizedEvent
  | TabAddedEvent
  | TabChangedEvent
  | TabClosedEvent
  | TabRenamedEvent
  | TerminalClipboardReadEvent
  | TerminalClipboardReadCancelledEvent
  | TerminalInputUnclaimedEvent
  | TerminalReapedEvent
  | TerminalRegistryChangedEvent
  | TitleChangedEvent
  | TreeChangedEvent
  | UrlOpenEvent
  | VtStateEvent
  | WindowTitleRequestedEvent
  | WorkspaceAddedEvent
  | WorkspaceChangedEvent
  | WorkspaceClosedEvent
  | WorkspaceMovedEvent
  | WorkspacePresentationChangedEvent
  | WorkspaceRenamedEvent;

/** Shapes serialized by runtime code but excluded from active event unions. */
export type SerializedButNotEmittedEvent =
  | ClientListInvalidatedEvent;

/** Known subscribe stream events. */
export type KnownSubscribeEvent =
  | AgentChangedEvent
  | AgentPresenceChangedEvent
  | AgentSessionShareChangedEvent
  | BellEvent
  | BookmarksChangedEvent
  | ChiefChangedEvent
  | ClientAttachedEvent
  | ClientChangedEvent
  | ClientDetachedEvent
  | CloudConversationChangedEvent
  | CloudConversationLiveEvent
  | CloudConversationPresenceEvent
  | CloudConversationResyncedEvent
  | CloudConversationRunChangedEvent
  | CloudConversationTypingEvent
  | CloudHostReplicaNeededEvent
  | CloudInboxChangedEvent
  | CloudInboxResetEvent
  | CloudMuxResyncedEvent
  | CloudMuxWakeEvent
  | CloudSessionNeededEvent
  | CloudSubscriptionStateEvent
  | ConfigReloadRequestedEvent
  | ConversationChangedEvent
  | ConversationDraftEvent
  | ConversationInboxChangedEvent
  | ConversationLiveEvent
  | ConversationRunChangedEvent
  | ConversationScheduledChangedEvent
  | ConversationTypingEvent
  | EmptyEvent
  | FeedReportsChangedEvent
  | FeedViewChangedEvent
  | FrontendProjectionChangedEvent
  | GraphicsStatusEvent
  | HistoryChangedEvent
  | KeybindingsChangedEvent
  | LayoutChangedEvent
  | MachineUsageChangedEvent
  | NotificationEvent
  | OverflowEvent
  | PairingRequestedEvent
  | PairingResolvedEvent
  | PaneAddedEvent
  | PaneClosedEvent
  | ParticipantAvatarChangedEvent
  | PersonalChangedEvent
  | ProgramStatusChangedEvent
  | ScreenAddedEvent
  | ScreenChangedEvent
  | ScreenClosedEvent
  | ScreenDeviceChangedEvent
  | ScreenRenamedEvent
  | ScrollChangedEvent
  | SelectionChangedEvent
  | SettingsChangedEvent
  | SidebarDocChangedEvent
  | SizeStateEvent
  | StashChangedEvent
  | StatusEvent
  | SurfaceExitedEvent
  | SurfaceOutputEvent
  | SurfaceResizeFailedEvent
  | SurfaceResizedEvent
  | TabAddedEvent
  | TabChangedEvent
  | TabClosedEvent
  | TabRenamedEvent
  | TerminalReapedEvent
  | TerminalRegistryChangedEvent
  | TitleChangedEvent
  | TreeChangedEvent
  | WindowTitleRequestedEvent
  | WorkspaceAddedEvent
  | WorkspaceChangedEvent
  | WorkspaceClosedEvent
  | WorkspaceMovedEvent
  | WorkspacePresentationChangedEvent
  | WorkspaceRenamedEvent;

/** Known delta-subscription events. */
export type TreeDeltaEvent =
  | PaneAddedEvent
  | PaneClosedEvent
  | ScreenAddedEvent
  | ScreenChangedEvent
  | ScreenClosedEvent
  | ScreenRenamedEvent
  | SelectionChangedEvent
  | TabAddedEvent
  | TabChangedEvent
  | TabClosedEvent
  | TabRenamedEvent
  | WorkspaceAddedEvent
  | WorkspaceChangedEvent
  | WorkspaceClosedEvent
  | WorkspaceMovedEvent
  | WorkspacePresentationChangedEvent
  | WorkspaceRenamedEvent;

/** Known events from any attach mode. */
export type KnownAttachEvent =
  | AgentCliFrameEvent
  | AgentCliLeanEvent
  | BrowserStateEvent
  | ColorsChangedEvent
  | DetachedEvent
  | FrameEvent
  | NotificationEvent
  | OutputEvent
  | OverflowEvent
  | RenderDeltaEvent
  | RenderStateEvent
  | ResizedEvent
  | ScrollChangedEvent
  | SizeStateEvent
  | VtStateEvent;

/** Known byte attach events. */
export type KnownByteAttachEvent =
  | AgentCliFrameEvent
  | AgentCliLeanEvent
  | ColorsChangedEvent
  | DetachedEvent
  | NotificationEvent
  | OutputEvent
  | OverflowEvent
  | ResizedEvent
  | ScrollChangedEvent
  | SizeStateEvent
  | VtStateEvent;

/** Known render attach events. */
export type KnownRenderAttachEvent =
  | DetachedEvent
  | OverflowEvent
  | RenderDeltaEvent
  | RenderStateEvent
  | ScrollChangedEvent
  | SizeStateEvent;

/** Known browser attach events. */
export type KnownBrowserAttachEvent =
  | BrowserStateEvent
  | DetachedEvent
  | FrameEvent
  | NotificationEvent
  | OverflowEvent
  | ScrollChangedEvent;

export type CmuxEvent = KnownCmuxEvent | UnknownEvent;
export type SubscribeEvent = KnownSubscribeEvent | UnknownEvent;
export type AttachEvent = KnownAttachEvent | UnknownEvent;
export type ByteAttachEvent = KnownByteAttachEvent | UnknownEvent;
export type RenderAttachEvent = KnownRenderAttachEvent | UnknownEvent;
export type BrowserAttachEvent = KnownBrowserAttachEvent | UnknownEvent;
