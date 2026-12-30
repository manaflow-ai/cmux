import { readStatusItem, type StatusItem } from "./composerStatusModel";

/// acpmux's whole machine link state (`_acpmux/peer_state_changed` and `_acpmux/peers` `link`,
/// acpmux `protocol/peer_state.rs` `MachineLink`). acpmux owns it: the pane only reads it and draws it
/// (peerLink.ts), with no clock of its own. An older daemon sends no `link`; its `state` word (one of
/// the first six) stands in.
export type AcpmuxLink =
  | "connected"
  | "connecting"
  | "reconnecting"
  | "restarting"
  | "degraded"
  | "offline"
  | "authFailed"
  | "updateRequired"
  | "paused"
  /// Not dialed on purpose: unused since the daemon started, or closed after going unused
  /// (acpmux `peer_demand.rs`). Using the machine connects it.
  | "idle";

/// Why a link is down (`cause`): this Mac's network, the team hub, the machine, or a refused token.
export type LinkCause = "localNetwork" | "hubDown" | "peerDown" | "auth";

/// Why the route last went down (`downReason`, acpmux `DialFail`): typed by acpmux from the dial's
/// error, kept while the link is up again so a row can say why it moved.
export type LinkDownReason = "timeout" | "refused" | "auth" | "pathChanged" | "unreachable";

/// Why a down link will not come back on its own (`reason`, acpmux `protocol/peer_state.rs`
/// `OfflineReason`, its kebab-case wire word): acpmux reports it whatever `link` says, so a Cloud
/// machine stopped on purpose can say so while its link still reads `reconnecting`.
export type LinkOfflineReason =
  | "credential-unavailable"
  | "machine-stopped"
  | "login-needed"
  | "restart-budget-exceeded"
  | "disk-full";

/// The carrier of the open link (`carrier`).
export type LinkCarrier = "direct" | "ssh" | "hub" | "cloud";

/// One peer's link as acpmux said it.
export type PeerLinkDetail = {
  link: AcpmuxLink;
  carrier?: LinkCarrier;
  cause?: LinkCause;
  downReason?: LinkDownReason;
  reason?: LinkOfflineReason;
  /// When `link` took its value, ms since the epoch.
  since?: number;
  /// When acpmux dials again on its own, ms since the epoch.
  nextRetryAt?: number;
  /// The composer status dot's item for this link (`status`), absent while the link is up or paused
  /// and from an older acpmux (composerStatusModel.ts).
  status?: StatusItem;
};

export const ACPMUX_LINKS: ReadonlySet<string> = new Set<AcpmuxLink>([
  "connected",
  "connecting",
  "reconnecting",
  "restarting",
  "degraded",
  "offline",
  "authFailed",
  "updateRequired",
  "paused",
  "idle",
]);

function asAcpmuxLink(word: unknown): AcpmuxLink | undefined {
  switch (word) {
    case "connected":
    case "connecting":
    case "reconnecting":
    case "restarting":
    case "degraded":
    case "offline":
    case "authFailed":
    case "updateRequired":
    case "paused":
    case "idle":
      return word;
    default:
      return undefined;
  }
}

function asCarrier(value: unknown): LinkCarrier | undefined {
  switch (value) {
    case "direct":
    case "ssh":
    case "hub":
    case "cloud":
      return value;
    default:
      return undefined;
  }
}

function asCause(value: unknown): LinkCause | undefined {
  switch (value) {
    case "localNetwork":
    case "hubDown":
    case "peerDown":
    case "auth":
      return value;
    default:
      return undefined;
  }
}

function asDownReason(value: unknown): LinkDownReason | undefined {
  switch (value) {
    case "timeout":
    case "refused":
    case "auth":
    case "pathChanged":
    case "unreachable":
      return value;
    default:
      return undefined;
  }
}

function asOfflineReason(value: unknown): LinkOfflineReason | undefined {
  switch (value) {
    case "credential-unavailable":
    case "machine-stopped":
    case "login-needed":
    case "restart-budget-exceeded":
    case "disk-full":
      return value;
    default:
      return undefined;
  }
}

/// A note's or a peer row's link (`link`, else its `state` word from an older daemon), or undefined
/// when it names none acpmux sends.
export function readPeerLinkDetail(value: unknown): PeerLinkDetail | undefined {
  if (!value || typeof value !== "object") return undefined;
  const raw = value as Record<string, unknown>;
  const word = asAcpmuxLink(raw.link) ?? asAcpmuxLink(raw.state);
  if (word === undefined) return undefined;
  const detail: PeerLinkDetail = { link: word };
  if (raw.carrier !== undefined) {
    const carrier = asCarrier(raw.carrier);
    if (carrier !== undefined) detail.carrier = carrier;
  }
  if (raw.cause !== undefined) {
    const cause = asCause(raw.cause);
    if (cause !== undefined) detail.cause = cause;
  }
  if (raw.downReason !== undefined) {
    const downReason = asDownReason(raw.downReason);
    if (downReason !== undefined) detail.downReason = downReason;
  }
  if (raw.reason !== undefined) {
    const reason = asOfflineReason(raw.reason);
    if (reason !== undefined) detail.reason = reason;
  }
  const since = raw.since;
  if (typeof since === "number" && Number.isFinite(since)) detail.since = since;
  const nextRetryAt = raw.nextRetryAt;
  if (typeof nextRetryAt === "number" && Number.isFinite(nextRetryAt)) detail.nextRetryAt = nextRetryAt;
  if (raw.status !== undefined && raw.status !== null) {
    const status = readStatusItem(raw.status);
    if (status !== undefined) detail.status = status;
  }
  return detail;
}
