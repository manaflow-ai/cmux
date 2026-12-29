// A peer chat as the Mac's acpmux last saw it (`_acpmux/peer_snapshot`, acpmux
// hub/peer_snapshot.rs): a chat that runs on another machine (huge-blue, a Cloud VM) paints at once
// from it, as a kept tail (tailCache.ts), and stays, marked possibly stale, while that machine is
// paused or offline. Once the machine answers, its attach page continues the copy where they join
// (each seq once) and replaces it where they do not. The machine's own log stays the chat: this
// copy is never written back, never a reason to send, and a session the machine recreated
// (another `createdAt`) replaces it.
//
// Lawrence: "start new VMs from acp chat - decouple persistence of acp trajectories from the VM
// itself, in case the VM is resuming" (cmuxterm-hq#4381, "Persistence, pause and resume").
import type { EventRecord } from "./eventRecord";
import type { KeptTail } from "./tailCache";

/// The longest an open waits on the Mac's daemon for its copy. It answers from its own disk, so
/// this only keeps a daemon that does not answer (an older one has no such method) from holding a
/// chat up, as `HOST_TAIL_READ_MS` does for the app host's tail.
export const PEER_COPY_READ_MS = 400;

/// What the pane says about a chat drawn from the copy.
export type PeerCopyState = {
  /// The machine the chat runs on.
  peer: string;
  /// When the Mac last kept a record of it (ms), if it says.
  capturedAt?: number;
  /// The machine did not answer this page's attach: the rows are the copy, not the chat.
  offline: boolean;
};

export type PeerCopy = PeerCopyState & {
  sessionId: string;
  /// The session the copy is of (its `createdAt`); an attach naming another one replaces it.
  generation?: number;
  /// The copy's newest seq: what an attach of it continues from.
  lastSeq: number;
  /// An attach of it is out (the open's, or one after its machine came back): no other starts.
  attaching?: boolean;
  /// The rows are the ones the machine's own attach drew before it went down, kept as they are
  /// (direct.ts `keepPeerCopy`), not a copy read from the Mac: the machine's next page continues
  /// them from `lastSeq` as a reconnect does, the records in between read, never dropped.
  own?: boolean;
};

/// Whether a copy of generation `kept` (its `createdAt`) is of the session that names `current`:
/// when either is unknown, it cannot be told, so it is not.
export function sameGeneration(kept: unknown, current: unknown): boolean {
  return typeof kept === "number" && typeof current === "number" && kept === current;
}

/// The daemon's `_acpmux/peer_snapshot` reply as a tail the pane draws (`drawKeptTail`), and what
/// the pane keeps of it; undefined when it holds no record of the chat.
export function peerCopyTail(reply: unknown, sessionId: string): { tail: KeptTail; copy: PeerCopy } | undefined {
  if (!reply || typeof reply !== "object") return undefined;
  const r = reply as Record<string, unknown>;
  const peer = typeof r.peer === "string" ? r.peer : undefined;
  if (!peer) return undefined;
  const listed = r.events;
  if (!Array.isArray(listed) || listed.length === 0) return undefined;
  const listedLen = listed.length;
  const events: EventRecord[] = [];
  let lastSeq = typeof r.lastSeq === "number" ? r.lastSeq : 0;
  for (let i = 0; i < listedLen; i += 1) {
    const e = listed[i];
    if (
      typeof e === "object" &&
      e !== null &&
      typeof (e as EventRecord).seq === "number" &&
      typeof (e as EventRecord).kind === "string"
    ) {
      const record = e as EventRecord;
      events.push(record);
      const seq = record.seq;
      if (seq > lastSeq || seq !== seq) lastSeq = seq;
    }
  }
  if (events.length === 0) return undefined;
  const summary = typeof r.summary === "object" && r.summary !== null ? (r.summary as Record<string, any>) : undefined;
  const whole = r.hasMore === false && events.length === listedLen;
  const firstEvent = events[0]!;
  const tail: KeptTail = {
    events,
    summary: { ...summary, peer, createdAt: r.generation, stale: r.stale === true },
    turnOpener: whole ? undefined : snapshotTurnOpener(r.turnOpener, firstEvent, r.sessionId, sessionId),
    historyExhausted: whole,
    queue: [],
    configSeq: 0,
    // A copy that starts after the chat's first record cannot add up its usage.
    usageFromSeq: whole ? 0 : firstEvent.seq,
  };
  const copy: PeerCopy = {
    sessionId,
    peer,
    capturedAt: typeof r.capturedAt === "number" ? r.capturedAt : undefined,
    generation: typeof r.generation === "number" ? r.generation : undefined,
    lastSeq,
    offline: false,
  };
  tail.peerCopy = copy;
  return { tail, copy };
}

/// The prompt before this exact page, kept by the daemon with the snapshot. Old snapshots have
/// none. An opener is never a steer or a record of another session; it must precede the page.
function snapshotTurnOpener(
  value: unknown,
  first: EventRecord,
  replySessionId: unknown,
  sessionId: string,
): EventRecord | undefined {
  const opener = value as EventRecord | undefined;
  const pageSessionId = first.sessionId ?? (typeof replySessionId === "string" ? replySessionId : sessionId);
  if (
    !opener ||
    typeof opener !== "object" ||
    !Number.isSafeInteger(opener.seq) ||
    opener.seq <= 0 ||
    opener.seq >= first.seq ||
    opener.dir !== "mux" ||
    opener.kind !== "user_message" ||
    !opener.msg ||
    typeof opener.msg !== "object" ||
    Array.isArray(opener.msg) ||
    opener.msg.steer === true ||
    (opener.sessionId !== undefined && opener.sessionId !== pageSessionId) ||
    (first.dir === "mux" && first.kind === "user_message" && first.msg?.steer !== true)
  )
    return undefined;
  return { ...opener, sessionId: opener.sessionId ?? pageSessionId };
}

/// The attach failed because the chat's machine is down (acpmux `peer_unreachable`), not because
/// the chat is gone: what the pane drew of it can stay, marked as a copy.
export function peerDown(error: unknown): boolean {
  const reason = (error as { reason?: unknown } | undefined)?.reason;
  if (reason === "peer_unreachable") return true;
  const message = error instanceof Error ? error.message : "";
  return message.startsWith("peer_unreachable");
}

/// The machine's row says it answers again (a `session_changed` that is not last-known).
export function peerBack(summary: Record<string, any> | undefined): boolean {
  return !!summary && summary.stale !== true && summary.status !== "unreachable";
}
