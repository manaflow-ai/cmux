// Why a tab's chat is not here (`missingSession`): the pane tells "deleted" from "its machine is
// not connected" from "its machine is still connecting", so a chat that is only loading never reads
// as gone (Leo 2026-10-21: "second pic is weird has "this chat isn't available"").
//
// A chat is called deleted only on evidence: its own machine (when the pane knows it) has listed its
// chats without it, or the pane saw it listed and it left the list while every machine was
// connected. While any machine is not connected the chat may be on it: acpmux sets a peer's
// `lastSeen` when its socket opens, before it has read that machine's chats, so neither `lastSeen`
// nor an open socket says acpmux holds its list. A chat never listed here while every machine is
// connected is not found: it may be deleted, or in an acpmux this tab is not routed to (a Chief
// home's own), so the pane does not say it was deleted. `_acpmux/status` says each peer's `state`, `lastSeen` and failed
// `attempts` (acpmux peer.rs `Peer::summary`); the app's relay passes those through
// (AcpmuxPaneMethods+ReplyShapes).

import type { PeerLinkDetail } from "./linkState";

/// One peer as `_acpmux/status` last said.
export type PeerStatus = {
  connected?: boolean;
  /// acpmux's link state: `connecting`, `connected`, `degraded`, `reconnecting`, `restarting` or
  /// `offline`.
  state?: string;
  /// When the peer last answered, in milliseconds since the epoch.
  lastSeen?: number;
  /// Failed attempts since the link was last ready.
  attempts?: number;
};

/** Terminal reasons returned by acpmux when opening a particular chat. */
export type ChatOpenRefusal =
  | "device.identity_required"
  | "device.required"
  | "device.unauthorized"
  | "device.revoked"
  | "no_session";

export function chatOpenRefusal(error: unknown): ChatOpenRefusal | undefined {
  const reason = (error as { reason?: unknown } | null)?.reason;
  if (
    reason === "device.identity_required" ||
    reason === "device.required" ||
    reason === "device.revoked" ||
    reason === "device.unauthorized" ||
    reason === "no_session"
  )
    return reason;
  return undefined;
}

/// What the pane shows in place of a chat the daemon does not list.
export type ChatUnavailable =
  | { reason: "paused"; machine?: string }
  | { reason: "machineDeleted"; machine?: string }
  /// Gone from the machine that listed it; `machine` when the pane knows which one.
  | { reason: "deleted"; machine?: string }
  /// Not listed here and never seen here, with every machine connected.
  | { reason: "notFound" }
  /// The tab named the chat as `HOST/NAME` (a sender chip), and `machine` is no machine this Mac's
  /// acpmux connects to: no chat of it opens here (Leo, 2026-11-07: a chip that "just
  /// fundamentally doesn't load" says so in its tab).
  | { reason: "unreached"; machine: string }
  /// The tab's id is no chat's id here, and more than one listed chat goes by it (their name or
  /// their harness's own session id): the pane cannot tell which one the tab meant, so it says the
  /// session no longer exists rather than wait for a machine forever (Leo, 2026-11-05).
  | { reason: "gone" }
  /// The chat's machine is still connecting: the chat may be there once it does (loading). The pane
  /// shows nothing for it.
  | { reason: "connecting"; machine?: string }
  /// The chat's machine is not connected; `machine` when the pane knows which one.
  | { reason: "offline"; machine?: string; lastSeen?: number; why?: OfflineWhy };

/// The concrete reason a chat's machine is down, as acpmux said it (linkState.ts `PeerLinkDetail`):
/// the state names it instead of a bare "Offline" (Leo, 2026-11-28: "surface concrete failure
/// reasons instead of a blank screen"). acpmux's `reason` (`OfflineReason`) first, then a refused
/// sign-in or an update the machine needs (`link`), then this Mac's own network (`cause`).
export type OfflineWhy =
  | "credentialUnavailable"
  | "machineStopped"
  | "loginNeeded"
  | "restartBudgetExceeded"
  | "diskFull"
  | "authFailed"
  | "updateRequired"
  | "localNetwork";

const OFFLINE_WHY: Record<NonNullable<PeerLinkDetail["reason"]>, OfflineWhy> = {
  "credential-unavailable": "credentialUnavailable",
  "machine-stopped": "machineStopped",
  "login-needed": "loginNeeded",
  "restart-budget-exceeded": "restartBudgetExceeded",
  "disk-full": "diskFull",
};

/// Why `detail`'s link is down, when acpmux said more than that it is.
export function offlineWhy(detail: PeerLinkDetail | undefined): OfflineWhy | undefined {
  if (!detail) return undefined;
  if (detail.reason) return OFFLINE_WHY[detail.reason];
  if (detail.link === "authFailed" || detail.link === "updateRequired") return detail.link;
  if (detail.cause === "localNetwork") return "localNetwork";
  return undefined;
}

/// How long a machine still in its first attempts counts as loading; after that it is offline. While
/// it loads the pane shows nothing (Leo, 2026-10-29: "Stop showing nonsense on load").
export const CONNECTING_GRACE_MS = 30_000;

/// Each peer's status from `_acpmux/status`; fields that are not the right JSON type are left out.
export function peerStatusFromStatus(status: unknown): Record<string, PeerStatus> {
  const peers = (status as { peers?: unknown } | undefined)?.peers;
  if (!Array.isArray(peers)) return {};
  const out: Record<string, PeerStatus> = {};
  for (const peer of peers) {
    const { name, connected, state, lastSeen, attempts } = (peer ?? {}) as Record<string, unknown>;
    if (typeof name !== "string" || !name) continue;
    const status: PeerStatus = {};
    if (typeof connected === "boolean") status.connected = connected;
    if (typeof state === "string" && state) status.state = state;
    if (typeof lastSeen === "number" && Number.isFinite(lastSeen) && lastSeen > 0) status.lastSeen = lastSeen;
    if (typeof attempts === "number" && Number.isFinite(attempts)) status.attempts = attempts;
    out[name] = status;
  }
  return out;
}

/// A peer whose chats acpmux has listed: its link is ready (`connected`). A socket that is open
/// but still in its handshake says `connected: true, state: "degraded"` before acpmux has read its
/// chats (acpmux peer.rs `serve`), so `connected` alone does not settle it; an older daemon that
/// says no `state` is read by `connected`.
function settled(status: PeerStatus): boolean {
  return status.state !== undefined ? status.state === "connected" : status.connected === true;
}

/// A peer still on its way up: acpmux's first attempt (`connecting`), a socket whose handshake has
/// not finished (`degraded`), a peer whose daemon announced its restart (`restarting`, peer_link.rs
/// `PeerState::Restarting`: acpmux reconnects at once), or a saved peer a restarted daemon has not
/// tried yet.
function stillConnecting(status: PeerStatus): boolean {
  if (settled(status)) return false;
  if (status.state === "connecting" || status.state === "degraded" || status.state === "restarting") return true;
  return status.state === "reconnecting" && (status.attempts ?? 0) === 0;
}

/**
 * Why the chat is not listed. `peer` is the machine the chat was last seen on (its summary's
 * peer), when the pane knows it. `waitedMs` is how long the pane has been without the chat:
 * a machine still connecting past `CONNECTING_GRACE_MS` is offline. `seenListed`: the pane saw the
 * chat listed and it left the list (`leftListWhileShown`), so with every machine connected it was
 * deleted; one never seen here is only not found. `ambiguousName`: the id is no chat's here but
 * names more than one listed chat, so the session no longer exists (`gone`) whatever the machines.
 */
export function chatUnavailable(input: {
  peer?: string;
  peers: Record<string, PeerStatus>;
  waitedMs: number;
  seenListed?: boolean;
  /// More than one listed chat goes by the tab's id (`chatNamedBy` in direct.ts).
  ambiguousName?: boolean;
  /// `peer` was read from the tab's id (`HOST/NAME`), not from a chat this Mac listed.
  peerNamed?: boolean;
  /// acpmux's resolver named no chat for the tab's id (direct.ts `resolveMissing`).
  resolvedNone?: boolean;
  /// Each peer's whole link as acpmux said it: an offline machine's concrete reason (`offlineWhy`).
  links?: Record<string, PeerLinkDetail>;
}): ChatUnavailable {
  const { peer, peers, waitedMs, seenListed = false, ambiguousName = false } = input;
  // The id names chats that are here, only not one of them: no machine coming back changes that.
  if (ambiguousName) return { reason: "gone" };
  const grace = waitedMs < CONNECTING_GRACE_MS;
  // A machine named only by the tab's id that acpmux has no connection to: once the resolver
  // answered (or the grace ran out), nothing will bring the chat here.
  if (peer !== undefined && input.peerNamed && peers[peer] === undefined && (input.resolvedNone || !grace))
    return { reason: "unreached", machine: peer };
  if (peer !== undefined) {
    // The chat's own machine: once acpmux has its chats, the chat is gone from it; one acpmux no
    // longer lists, or that is down, is not connected.
    const status = peers[peer];
    if (status && settled(status)) return { reason: "deleted", machine: peer };
    if (status && grace && stillConnecting(status)) return { reason: "connecting", machine: peer };
    const why = offlineWhy(input.links?.[peer]);
    const out: Extract<ChatUnavailable, { reason: "offline" }> = { reason: "offline", machine: peer };
    if (status?.lastSeen !== undefined) out.lastSeen = status.lastSeen;
    if (why) out.why = why;
    return out;
  }
  // The chat's machine is not known. A machine still connecting may list it once acpmux has its
  // chats (loading); past that, any machine not connected may hold it.
  let connectingCount = 0;
  let connectingMachine: string | undefined;
  let downCount = 0;
  let downMachine: string | undefined;
  let downStatus: PeerStatus | undefined;
  for (const machine in peers) {
    if (!Object.prototype.hasOwnProperty.call(peers, machine)) continue;
    const status = peers[machine]!;
    if (grace && stillConnecting(status)) {
      connectingCount += 1;
      if (connectingCount === 1) connectingMachine = machine;
    }
    if (!settled(status)) {
      downCount += 1;
      if (downCount === 1) {
        downMachine = machine;
        downStatus = status;
      }
    }
  }
  if (grace && connectingCount > 0) {
    return connectingCount === 1 ? { reason: "connecting", machine: connectingMachine } : { reason: "connecting" };
  }
  if (downCount === 1 && downMachine !== undefined && downStatus !== undefined) {
    const why = offlineWhy(input.links?.[downMachine]);
    const out: Extract<ChatUnavailable, { reason: "offline" }> = { reason: "offline", machine: downMachine };
    if (downStatus.lastSeen !== undefined) out.lastSeen = downStatus.lastSeen;
    if (why) out.why = why;
    return out;
  }
  if (downCount > 1) return { reason: "offline" };
  return seenListed ? { reason: "deleted" } : { reason: "notFound" };
}
