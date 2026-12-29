import type { StatusItem } from "./composerStatusModel";
import { readPeerLinkDetail, type PeerLinkDetail } from "./.wave60b_base_linkState";
import type { PeerLinkState } from "./protocol/generated/types";

/// Every state acpmux sends (peer_link.rs `PeerState::as_str`). Notes carry the protocol's
/// `PeerLinkState`; `_acpmux/peers` also says `restarting` during a restart and `idle` when the
/// peer will dial on use. Keep both in the authoritative snapshot for the machine picker.
type LinkState = PeerLinkState | "restarting" | "idle";
const STATES = new Set<unknown>([
  "connecting",
  "connected",
  "degraded",
  "reconnecting",
  "restarting",
  "offline",
  "idle",
]);
/// `detail`: acpmux's whole link state (`link`, `carrier`, `cause`, `downReason`, `since`, `nextRetryAt`, `status`), what the pane
/// draws (linkState.ts); `state` stays the older word every other reader compares.
type Link = {
  state: LinkState;
  connected: boolean;
  lastSeen: number | undefined;
  error: string | undefined;
  detail: PeerLinkDetail | undefined;
};
type VersionedLink = { link: Link; revision: number };
const object = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};

/// Configured default target machine (`defaultMachine`) from `_acpmux/peers` or `_acpmux/status`.
/// Omitted, `null`, empty/whitespace, or non-string values read as `null`.
export function parseDefaultMachine(value: unknown): string | null {
  const raw = object(value).defaultMachine;
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : null;
}
/// The link's dot item (`status`), field by field: a new one redraws the dot.
const sameStatus = (a: StatusItem | undefined, b: StatusItem | undefined) =>
  a === b ||
  (a !== undefined &&
    b !== undefined &&
    a.kind === b.kind &&
    a.level === b.level &&
    a.words === b.words &&
    a.subject === b.subject &&
    a.since === b.since &&
    a.until === b.until &&
    a.showAt === b.showAt &&
    a.action === b.action);
const same = (a: Link | undefined, b: Link) =>
  a?.state === b.state &&
  a.lastSeen === b.lastSeen &&
  a.error === b.error &&
  a.detail?.link === b.detail?.link &&
  a.detail?.carrier === b.detail?.carrier &&
  a.detail?.cause === b.detail?.cause &&
  a.detail?.downReason === b.detail?.downReason &&
  a.detail?.reason === b.detail?.reason &&
  a.detail?.nextRetryAt === b.detail?.nextRetryAt &&
  sameStatus(a.detail?.status, b.detail?.status);

/// One local/app connection's snapshot and pushed state. The daemon names both proven origins
/// `local`; a peer daemon's connection never hears this host's peer inventory (#26860).
export class PeerStateEvents {
  supported = false;
  authoritative = false;
  defaultMachine: string | null = null;
  /// One clock for notes and for the start of every read, status and snapshot alike: an entry keeps
  /// the tick it was written at, and a read that lands is ordered against the others by the tick it
  /// started at, so neither kind of read brings back or erases what a newer one said.
  private clock = 0;
  /// The newest snapshot read started; only that one may land.
  private latestRead = 0;
  /// The start of the newest status read and of the newest snapshot that landed.
  private statusLanded = 0;
  private snapshotLanded = 0;
  private links = new Map<string, VersionedLink>();

  configure(initialized: unknown): void {
    const acpmux = object(object(object(initialized)._meta).acpmux);
    this.supported =
      acpmux.origin === "local" && Array.isArray(acpmux.features) && acpmux.features.includes("peerStateEvents");
    this.authoritative = false;
    this.defaultMachine = null;
    this.links.clear();
    // The clock never goes back, so no read from before reads as one from this connection.
    this.latestRead = 0;
    this.statusLanded = this.clock;
    this.snapshotLanded = this.clock;
  }

  /// Whether anything here overlays a status read.
  get observed(): boolean {
    return this.authoritative || this.links.size > 0;
  }

  changed(value: unknown): boolean {
    const note = object(value);
    const link = observation(note);
    if (
      !this.supported ||
      typeof note.peer !== "string" ||
      !note.peer ||
      !link ||
      typeof note.at !== "number" ||
      !Number.isFinite(note.at)
    )
      return false;
    const previous = this.links.get(note.peer)?.link;
    // Even a repeated note fences an in-flight stale read, without redrawing identical content.
    this.links.set(note.peer, { link, revision: ++this.clock });
    return !same(previous, link);
  }

  /// A `_acpmux/peers` read starts: its tick, which `snapshot` takes when it lands.
  readStarted(): number {
    this.latestRead = ++this.clock;
    return this.latestRead;
  }

  /// A `_acpmux/status` read starts: its tick, which `statusRead` takes when it lands.
  statusStarted(): number {
    return ++this.clock;
  }

  /// The snapshot read started at `start` landed. A newer snapshot read, or a status read that
  /// started later and already landed, says more than it does: it is dropped. Entries written after
  /// it started (a note, a newer status read's) stay.
  snapshot(value: unknown, start = this.latestRead): boolean {
    const peers = object(value).peers;
    if (!this.supported || start !== this.latestRead || start < this.statusLanded || !Array.isArray(peers))
      return false;
    const next = new Map<string, VersionedLink>();
    for (const value of peers) {
      const peer = object(value);
      const link = observation(peer);
      if (typeof peer.name === "string" && peer.name && link) next.set(peer.name, { link, revision: start });
    }
    for (const [name, entry] of this.links) if (entry.revision > start) next.set(name, entry);
    this.links = next;
    this.snapshotLanded = start;
    this.authoritative = true;
    this.defaultMachine = parseDefaultMachine(value);
    return true;
  }

  /// The status read started at `start` landed. One older than a status read that already landed
  /// (or than this connection) says nothing new: false, and the caller drops it whole. Otherwise it
  /// is newer than every entry written before it started, so those are dropped and the status read
  /// speaks for them. A failed restart goes restarting -> reconnecting, both `reconnecting` on the
  /// wire, so the daemon sends no note and only a status read says so. A snapshot that started after
  /// it stays the authority.
  statusRead(start: number, value?: unknown): boolean {
    if (start <= this.statusLanded) return false;
    this.statusLanded = start;
    for (const [name, entry] of this.links) if (entry.revision < start) this.links.delete(name);
    if (start > this.snapshotLanded) {
      this.authoritative = false;
      if (value !== undefined) this.defaultMachine = parseDefaultMachine(value);
    }
    return true;
  }

  *entries(): IterableIterator<[string, Link]> {
    for (const [name, entry] of this.links) yield [name, entry.link];
  }
}

function observation(value: Record<string, unknown>): Link | undefined {
  if (!STATES.has(value.state)) return undefined;
  return {
    state: value.state as LinkState,
    connected: value.state === "connected",
    // A full observation clears old nullable values when overlaid on an older status read.
    lastSeen: typeof value.lastSeen === "number" && Number.isFinite(value.lastSeen) ? value.lastSeen : undefined,
    error: typeof value.error === "string" ? value.error : undefined,
    // Only a daemon that sends `link` has a whole state to draw; an older one's `state` says it.
    detail: "link" in value ? readPeerLinkDetail(value) : undefined,
  };
}
