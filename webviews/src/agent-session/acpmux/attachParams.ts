// The kinds a v1 attach asks for by name, and its plain params (direct.ts `sendAttach`). A chat whose
// rows come from the store asks its hold instead (rows/holdKinds.ts).
import type { AttachParams } from "./protocol/generated/types";

/// The mux record acpmux logs when a session's marks change (threadMinimap/bookmarks.ts); the pane
/// attaches with it. Here, so the page's first classic script builds the attach with no React
/// (chatSnapshot/earlyOpen.ts).
export const BOOKMARKS_KIND = "bookmarks";
/// The most bytes the attach that opens a chat reads (its `maxBytes`): large enough to land complete
/// recent turns on frame 1 while staying fast over loopback and remote links.
export const OPEN_PAGE_BYTES = 256 * 1024;
/// The slash commands are not transcript, so the pane asks for their updates by kind.
export const COMMANDS_KIND = "available_commands_update";
/// How much of the context window the session has used; not transcript, so attach asks for it by kind.
export const USAGE_KIND = "usage_update";
/// The agent's own change of a config option (a reasoning level, a model): the whole option list.
export const CONFIG_KIND = "config_option_update";
/// An agent's secret card and its answer (cx-ncc.42): not transcript, so attach asks for them by kind.
export const SECRET_KINDS = ["secret_request", "secret_decision"];
/// A sudo card and its answer (acpmux hub/elevation.rs): only this machine's own chats ask, so only
/// a local attach asks for them (a peer's attach stays at 8 kinds).
export const ELEVATION_KINDS = ["elevation_request", "elevation_decision"];
/// A no-prompt preset's approval card and its answer (acpmux hub/unattended_presets.rs): the chat
/// whose agent tried to start a chat on another machine gets them, on this machine's acpmux, so
/// only a local attach asks for them as for the sudo card.
export const PRESET_APPROVAL_KINDS = ["preset_approval_request", "preset_approval_decision"];
/// A queued prompt sent now (`queue_order` `next`) or edited (`queue_updated`): not transcript in
/// acpmux (`paging.rs`), so attach asks for them by kind, or the queue never hears either live.
/// `prompt_refused`: acpmux refused a prompt sent now at dispatch (hub/web_control.rs), after it left the
/// queue; it is not a transcript record, so the pane asks for it by name.
export const QUEUE_KINDS = ["queue_order", "queue_updated", "prompt_refused"];
/// acpmux's sub-session records (hub/subsessions.rs `RECORD_KIND`): a child started or ended, and
/// the chat's `limits` changing.
export const SUBSESSION_KIND = "subsession";

/// The keys a plain attach sends, and only those: the relay params contract
/// (test/agent-pane-relay-params-contract.test.ts) reads them off this type.
export type PlainAttach = Pick<
  AttachParams,
  "sessionId" | "waitLogs" | "settled" | "afterSeq" | "limit" | "maxBytes" | "kinds" | "eventStream" | "visible"
> & { attending: boolean; quietHidden: boolean };

/// The attach of a chat drawn by v1: its newest page, then its records live. With `afterSeq` (a
/// reconnect that holds the chat through that seq) the page is the records after it instead, oldest
/// first (acpmux requests.rs: `afterSeq` alone pages forward), so a reconnect reads only what it
/// missed rather than the newest 400 records again (cmuxterm-hq#14027).
const REMOTE_ATTACH_KINDS: readonly string[] = [
  "transcript",
  COMMANDS_KIND,
  USAGE_KIND,
  CONFIG_KIND,
  BOOKMARKS_KIND,
  ...SECRET_KINDS,
  // The chat's sub-session records: its running limit's `limits` changes (the eighth kind).
  SUBSESSION_KIND,
];

const LOCAL_ATTACH_KINDS: readonly string[] = [
  ...REMOTE_ATTACH_KINDS,
  ...QUEUE_KINDS,
  ...ELEVATION_KINDS,
  ...PRESET_APPROVAL_KINDS,
];

function containsSettled(value: unknown): boolean {
  if (typeof value !== "string") return false;
  const len = value.length;
  if (len < 7) return false;
  const limit = len - 7;
  for (let i = 0; i <= limit; i += 1) {
    if ((value.charCodeAt(i) | 32) !== 115) continue;
    if (
      (value.charCodeAt(i + 1) | 32) === 101 &&
      (value.charCodeAt(i + 2) | 32) === 116 &&
      (value.charCodeAt(i + 3) | 32) === 116 &&
      (value.charCodeAt(i + 4) | 32) === 108 &&
      (value.charCodeAt(i + 5) | 32) === 101 &&
      (value.charCodeAt(i + 6) | 32) === 100
    )
      return true;
  }
  return false;
}

export function plainAttach(
  sessionId: string,
  options: {
    settled: boolean;
    visible: boolean;
    attending?: boolean;
    local: boolean;
    maxBytes: number;
    /// The most records the page holds (400 when unset, every attach's count before the first page).
    limit?: number;
    afterSeq?: number;
  },
): PlainAttach {
  const forward = options.afterSeq !== undefined && options.afterSeq > 0;
  // The visible page must not wait for the daemon's restart-time full-log restoration. The
  // attach page can read the newest records directly; queue/status restoration continues in
  // the daemon and arrives on the attached event stream (Leo: the window must be well under 1 s).
  // The chat's settled view first (cmuxterm-hq#9655): acpmux keys it on these page bounds, which
  // stay the same on every open of the pane; it carries the queue a restarted acpmux has not read.
  // A forward page asks no settled view: that view answers the chat's newest records, not the
  // ones after the cursor.
  // The most opening a chat downloads, however large its tool output (a remote session's open).
  // At most 8 kinds: a remote cmux-tui before cx-kpd0v refuses more. Session offers come with
  // "transcript" (acpmux paging.rs, since offers exist). The queue's live kinds go only to a
  // local acpmux, which takes any number; a remote chat's queue follows its session changes.
  // On screen (`visible`) apart from the reader's hand on it (`attending`, attention.ts): acpmux keeps
  // unread by both, and leaves the agent's stream out while the page is not on screen at all
  // (`quietHidden`, CMUX-571); the view that shows it again sends one `_acpmux/lagged`, and the page
  // reads what it missed from its cursor (direct.ts `resyncAfterLag`).
  const params: PlainAttach = {
    sessionId,
    waitLogs: false,
    limit: options.limit ?? 400,
    maxBytes: options.maxBytes,
    kinds: (options.local ? LOCAL_ATTACH_KINDS : REMOTE_ATTACH_KINDS).slice(),
    eventStream: true,
    visible: options.visible,
    attending: options.attending ?? true,
    quietHidden: true,
  };
  if (forward) params.afterSeq = options.afterSeq;
  else if (options.settled) params.settled = true;
  return params;
}

/// The capability id an acpmux that keeps each chat's settled view names (cmuxterm-hq#9655 stage 1):
/// written at every turn end, it answers `_acpmux/attach { settled: true }` first, with the records
/// logged after it, its queue and its fork points, even before a restarted acpmux read the chat's log.
export const SETTLED_ATTACH_CAPABILITY = "settled-attach-v1";

/// The daemon's capability for the row store's hold (acpmux capabilities.rs `HOLD_ATTACH`): a chat
/// that may draw from the store asks the app's switch before its attach (rows/chatSource.ts).
export const HOLD_ATTACH_CAPABILITY = "attach-hold-v1";

/// Whether an attach failed over its settled view (`settled: true`, `settled-attach-v1`): its error
/// names `settled` (its message, code or reason). Any other failure (the session gone, the socket
/// closed) fails a plain attach too.
export function settledAttachFailed(error: unknown): boolean {
  const failure = error as { message?: unknown; code?: unknown; reason?: unknown } | undefined;
  if (!failure) return false;
  // A host whose params rule does not take `settled` refuses the attach as malformed (#42185).
  if (failure.code === "transport.intent_invalid") return true;
  return containsSettled(failure.message) || containsSettled(failure.code) || containsSettled(failure.reason);
}

/// Whether a reconnect's forward attach (`afterSeq`) failed because the host or acpmux did not take the
/// key: a params rule that refuses it as malformed (`transport.intent_invalid`, the app's relay before Leo's
/// 2026-11-22 report), or an error that names it. The pane then asks the newest page, as before #47119.
export function forwardAttachRefused(error: unknown): boolean {
  const failure = error as { message?: unknown; code?: unknown; reason?: unknown } | undefined;
  if (!failure) return false;
  if (failure.code === "transport.intent_invalid") return true;
  return (
    (typeof failure.message === "string" && failure.message.includes("afterSeq")) ||
    (typeof failure.code === "string" && failure.code.includes("afterSeq")) ||
    (typeof failure.reason === "string" && failure.reason.includes("afterSeq"))
  );
}

/// The chat's detail an attach reply carries, naming the machine it runs on. A reply acpmux forwarded
/// from a peer names that peer at its top level only (`server/peer_forward.rs`): its `session` is the
/// peer daemon's own detail, with no `peer`, so the detail alone read as this Mac's chat and Session
/// Info named this Mac for a peer's chat (Leo, 2026-11-07: "hmm is the session info not accurately
/// describing machine provenance?").
export function attachedDetail(result: unknown): Record<string, any> {
  const reply = result as { session?: unknown; peer?: unknown } | undefined;
  const detail = reply?.session && typeof reply.session === "object" ? (reply.session as Record<string, any>) : {};
  return typeof reply?.peer === "string" && reply.peer && !(typeof detail.peer === "string" && detail.peer)
    ? { ...detail, peer: reply.peer }
    : detail;
}
