import type { StatusItem } from "./composerStatusModel";
import { readPeerLinkDetail, type PeerLinkDetail } from "./linkState";
import type { PeerLinkState } from "./protocol/generated/types";

/// Every state acpmux sends (peer_link.rs `PeerState::as_str`). Notes carry the protocol's
/// `PeerLinkState`; `_acpmux/peers` also says `restarting` during a restart and `idle` when the
/// peer will dial on use. Keep both in the authoritative snapshot for the machine picker.
type LinkState = PeerLinkState | "restarting" | "idle";

function asLinkState(value: unknown): LinkState | undefined {
  switch (value) {
    case "connecting":
    case "connected":
    case "degraded":
    case "reconnecting":
    case "restarting":
    case "offline":
    case "idle":
      return value;
    default:
      return undefined;
  }
}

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

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : undefined;
}

/// Configured default target machine (`defaultMachine`) from `_acpmux/peers` or `_acpmux/status`.
/// Omitted, `null`, empty/whitespace, or non-string values read as `null`.
export function parseDefaultMachine(value: unknown): string | null {
  const rec = asRecord(value);
  if (!rec) return null;
  const raw = rec.defaultMachine;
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

function same(a: Link | undefined, b: Link): boolean {
  if (a === undefined) return false;
  if (a === b) return true;
  if (a.state !== b.state || a.lastSeen !== b.lastSeen || a.error !== b.error) return false;
  const ad = a.detail;
  const bd = b.detail;
  if (ad === bd) return true;
  return (
    ad?.link === bd?.link &&
    ad?.carrier === bd?.carrier &&
    ad?.cause === bd?.cause &&
    ad?.downReason === bd?.downReason &&
    ad?.reason === bd?.reason &&
    ad?.nextRetryAt === bd?.nextRetryAt &&
    sameStatus(ad?.status, bd?.status)
  );
}

function matchesSimpleDetail(detail: PeerLinkDetail, raw: Record<string, unknown>): boolean {
  if (detail.status !== undefined) return false;
  const linkWord = raw.link !== undefined ? raw.link : raw.state;
  if (detail.link !== linkWord) return false;
  if (detail.carrier !== raw.carrier) return false;
  if (detail.cause !== raw.cause) return false;
  if (detail.downReason !== raw.downReason) return false;
  if (detail.reason !== raw.reason) return false;
  const nextRetryAt = raw.nextRetryAt;
  const parsedRetry = typeof nextRetryAt === "number" && Number.isFinite(nextRetryAt) ? nextRetryAt : undefined;
  return detail.nextRetryAt === parsedRetry;
}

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
    const meta = asRecord(asRecord(initialized)?._meta);
    const acpmux = asRecord(meta?.acpmux);
    this.supported =
      acpmux !== undefined &&
      acpmux.origin === "local" &&
      Array.isArray(acpmux.features) &&
      acpmux.features.includes("peerStateEvents");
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
    if (!this.supported) return false;
    const note = asRecord(value);
    if (!note) return false;
    const peer = note.peer;
    if (typeof peer !== "string" || !peer) return false;
    const at = note.at;
    if (typeof at !== "number" || !Number.isFinite(at)) return false;
    const state = asLinkState(note.state);
    if (state === undefined) return false;
    const existing = this.links.get(peer);
    if (existing !== undefined) {
      const prev = existing.link;
      const rawLastSeen = note.lastSeen;
      const lastSeen = typeof rawLastSeen === "number" && Number.isFinite(rawLastSeen) ? rawLastSeen : undefined;
      const rawError = note.error;
      const error = typeof rawError === "string" ? rawError : undefined;
      if (prev.state === state && prev.lastSeen === lastSeen && prev.error === error) {
        const hasLink = note.link !== undefined || "link" in note;
        if (!hasLink && prev.detail === undefined) {
          // Even a repeated note fences an in-flight stale read, without redrawing identical content.
          existing.revision = ++this.clock;
          return false;
        }
        if (
          hasLink &&
          prev.detail !== undefined &&
          (note.status === undefined || note.status === null) &&
          matchesSimpleDetail(prev.detail, note)
        ) {
          // Even a repeated note fences an in-flight stale read, without redrawing identical content.
          existing.revision = ++this.clock;
          return false;
        }
      }
      const link: Link = {
        state,
        connected: state === "connected",
        // A full observation clears old nullable values when overlaid on an older status read.
        lastSeen,
        error,
        // Only a daemon that sends `link` has a whole state to draw; an older one's `state` says it.
        detail: note.link !== undefined || "link" in note ? readPeerLinkDetail(note) : undefined,
      };
      const unchanged = same(prev, link);
      // Even a repeated note fences an in-flight stale read, without redrawing identical content.
      if (!unchanged) existing.link = link;
      existing.revision = ++this.clock;
      return !unchanged;
    }
    const link = observationWithState(note, state);
    // Even a repeated note fences an in-flight stale read, without redrawing identical content.
    this.links.set(peer, { link, revision: ++this.clock });
    return true;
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
    if (!this.supported || start !== this.latestRead || start < this.statusLanded) return false;
    const rec = asRecord(value);
    const peers = rec?.peers;
    if (!Array.isArray(peers)) return false;
    if (start > this.snapshotLanded) {
      const links = this.links;
      for (let i = 0; i < peers.length; i += 1) {
        const peer = asRecord(peers[i]);
        if (!peer) continue;
        const name = peer.name;
        if (typeof name !== "string" || !name) continue;
        const existing = links.get(name);
        if (existing !== undefined) {
          if (existing.revision > start) continue;
          const link = observation(peer);
          if (link) {
            existing.link = link;
            existing.revision = start;
          }
        } else {
          const link = observation(peer);
          if (link) links.set(name, { link, revision: start });
        }
      }
      for (const [name, entry] of links) if (entry.revision < start) links.delete(name);
    } else {
      const next = new Map<string, VersionedLink>();
      for (let i = 0; i < peers.length; i += 1) {
        const peer = asRecord(peers[i]);
        if (!peer) continue;
        const name = peer.name;
        if (typeof name !== "string" || !name) continue;
        const link = observation(peer);
        if (link) next.set(name, { link, revision: start });
      }
      for (const [name, entry] of this.links) if (entry.revision > start) next.set(name, entry);
      this.links = next;
    }
    this.snapshotLanded = start;
    this.authoritative = true;
    this.defaultMachine = parseDefaultMachine(rec);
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
    if (this.links.size > 0) {
      for (const [name, entry] of this.links) if (entry.revision < start) this.links.delete(name);
    }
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

function observationWithState(value: Record<string, unknown>, state: LinkState): Link {
  const lastSeen = value.lastSeen;
  const error = value.error;
  return {
    state,
    connected: state === "connected",
    // A full observation clears old nullable values when overlaid on an older status read.
    lastSeen: typeof lastSeen === "number" && Number.isFinite(lastSeen) ? lastSeen : undefined,
    error: typeof error === "string" ? error : undefined,
    // Only a daemon that sends `link` has a whole state to draw; an older one's `state` says it.
    detail: value.link !== undefined || "link" in value ? readPeerLinkDetail(value) : undefined,
  };
}

function observation(value: Record<string, unknown>): Link | undefined {
  const state = asLinkState(value.state);
  return state === undefined ? undefined : observationWithState(value, state);
}
