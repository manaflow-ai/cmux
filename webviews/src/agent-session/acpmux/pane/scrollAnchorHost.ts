import { holdWebSwap } from "../../../pages/shared/webSwap";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { callNative } from "../callNative";
import { hasNativeHost } from "../native";
import { type ScrollAnchor } from "../VirtualTranscript";
import { anchorSeq } from "../transcript/scrollAnchors";

const NOOP = () => {};
const RETURN_NULL = () => null;
const EMPTY_ROWS: readonly { id: string; seq?: number }[] = [];

const validSeq = (seq: unknown): number | undefined =>
  typeof seq === "number" && Number.isSafeInteger(seq) && seq > 0 ? seq : undefined;

/// Where chat `sessionId` rests, kept by its tab so a relaunch reopens it there (cx-6bgzj): the host
/// knows the pane's tab and keeps the place under it (AgentPaneScrollAnchors.swift).
export const postScrollAnchor = (sessionId: string, anchor: ScrollAnchor | null) => {
  const seq = anchor ? validSeq(anchor.seq) : undefined;
  const place: AnchorWrite["place"] =
    seq !== undefined
      ? { sessionId, rowId: anchor!.rowId, offset: anchor!.offset, seq }
      : { sessionId, rowId: anchor?.rowId ?? null, offset: anchor?.offset ?? 0 };
  const write = anchorWrites.get(sessionId) ?? {
    sent: 0,
    kept: 0,
    inFlight: 0,
    failed: false,
    place,
  };
  write.place = place;
  anchorWrites.set(sessionId, write);
  sendScrollAnchor(write);
};
type AnchorWrite = {
  /// The newest place sent and the newest one the host answered for (`kept` behind `sent`: not kept yet).
  sent: number;
  kept: number;
  inFlight: number;
  /// The newest write was refused: the next ask sends it again.
  failed: boolean;
  place: { sessionId: string; rowId: string | null; offset: number; seq?: number };
};
/** Most settled scroll-anchor write records retained in O(1) LRU order; unsaved or in-flight writes are never evicted or rescanned. */
export const MAX_SCROLL_ANCHOR_WRITES = 128;

/// Per chat, so one chat's write never stands in for another's.
const anchorWrites = new Map<string, AnchorWrite>();
/// Only settled (acknowledged, non-in-flight) session ids in LRU order (oldest first) so pruning is O(1).
const settledAnchorWrites = new Set<string>();

function markAnchorSettled(sessionId: string): void {
  settledAnchorWrites.delete(sessionId);
  settledAnchorWrites.add(sessionId);
  while (settledAnchorWrites.size > MAX_SCROLL_ANCHOR_WRITES) {
    const oldest = settledAnchorWrites.values().next().value!;
    settledAnchorWrites.delete(oldest);
    anchorWrites.delete(oldest);
  }
}

export function scrollAnchorWritesStats(): { entries: number; settled: number } {
  return { entries: anchorWrites.size, settled: settledAnchorWrites.size };
}

export function resetScrollAnchorWritesForTest(): void {
  anchorWrites.clear();
  settledAnchorWrites.clear();
}

const sendScrollAnchor = (write: AnchorWrite) => {
  const sessionId = write.place.sessionId;
  settledAnchorWrites.delete(sessionId);
  const n = ++write.sent;
  write.failed = false;
  write.inFlight += 1;
  void callNative("chat.scrollAnchor", write.place)
    .then(
      () => {
        if (n === write.sent) write.kept = n;
      },
      () => {
        if (n === write.sent) write.failed = true;
      },
    )
    .finally(() => {
      write.inFlight -= 1;
      if (write.inFlight === 0 && write.kept >= write.sent && anchorWrites.get(sessionId) === write) {
        markAnchorSettled(sessionId);
      }
    });
};
// WEB-SWAP: a web update's reload reopens the chat at the kept place, so it waits for the newest
// one to be kept. A refused one goes again on the next ask (pages/shared/webSwap.ts).
holdWebSwap(() => {
  let reason: string | null = null;
  for (const write of anchorWrites.values()) {
    if (write.kept >= write.sent) continue;
    if (write.failed && write.inFlight === 0) sendScrollAnchor(write);
    reason = "transcript.place-unsaved";
  }
  return reason;
});
/// `anchor` with the record its row was made by (`seq`), as the shown chat's client knows it: a reopen
/// reads the page around that record before it draws (direct.ts `openAround`).
/// A row the client draws itself (a turn's "Worked for" line, a divider) has no record of its own: the
/// nearest row above it in the drawn `rows` that has one stands in, else the nearest below, so its
/// turn's page is still the one read.
export const withRecord = (
  anchor: ScrollAnchor | null,
  client: { rowSeq(id: string): number | undefined } | undefined,
  rows: readonly { id: string; seq?: number }[] = EMPTY_ROWS,
): ScrollAnchor | null => {
  if (!anchor || !client) return anchor;
  let seq = client.rowSeq(anchor.rowId);
  if (seq === undefined) {
    let at = -1;
    for (let i = 0; i < rows.length; i += 1) {
      if (rows[i]!.id === anchor.rowId) {
        at = i;
        break;
      }
    }
    if (at >= 0) {
      // ends: each walk stops at the list's end or at the first row with a record
      for (let i = at; i >= 0 && seq === undefined; i -= 1) {
        const row = rows[i]!;
        seq = client.rowSeq(row.id) ?? anchorSeq(row.seq).seq;
      }
      for (let i = at + 1; i < rows.length && seq === undefined; i += 1) {
        const row = rows[i]!;
        seq = client.rowSeq(row.id) ?? anchorSeq(row.seq).seq;
      }
    }
  }
  const cleanSeq = validSeq(seq);
  return cleanSeq !== undefined ? { ...anchor, seq: cleanSeq } : { ...anchor };
};

/// A host that does not answer `chat.scrollAnchor.get` (the gallery, an older app) never holds up the chat.
const SCROLL_ANCHOR_READ_MS = 250;

/// Where chat `sessionId` rested when it was last shown; undefined when nothing is kept.
const fetchScrollAnchor = async (sessionId: string): Promise<(ScrollAnchor & { sessionId: string }) | undefined> => {
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = NOOP;
  const late = new Promise<null>((resolve) => {
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      resolve(null);
    };
    const arm = (now = Date.now(), initial = false) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, SCROLL_ANCHOR_READ_MS - Math.max(0, now - start));
      if (remaining === 0 && !initial) {
        finish();
        return;
      }
      // timeout: bound chat.scrollAnchor.get wait while visible (hibernates while hidden).
      timer = setTimeout(() => {
        timer = undefined;
        if (!done && !isPageHidden()) finish();
      }, remaining);
    };
    arm(start, true);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
  });
  let anchor: { rowId?: unknown; offset?: unknown; seq?: unknown } | null;
  try {
    anchor = await Promise.race([
      callNative<{ rowId?: unknown; offset?: unknown; seq?: unknown } | null>("chat.scrollAnchor.get", {
        sessionId,
      }).catch(RETURN_NULL),
      late,
    ]);
  } finally {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  }
  if (typeof anchor?.rowId !== "string" || typeof anchor.offset !== "number") return undefined;
  const seq = validSeq(anchor.seq);
  return seq !== undefined
    ? { sessionId, rowId: anchor.rowId, offset: anchor.offset, seq }
    : { sessionId, rowId: anchor.rowId, offset: anchor.offset };
};

/// The place a fresh handshake carries (AgentPaneHandshake.swift `place`): where the reader left the
/// chat in this tab, or null when the host keeps none (the chat opens at its latest message).
/// Undefined when the handshake carries no usable one (an older app, a host with no place store):
/// the page asks.
export function carriedPlace(place: unknown): ScrollAnchor | null | undefined {
  if (typeof place !== "object" || place === null) return undefined;
  const anchor = (place as { scrollAnchor?: unknown }).scrollAnchor;
  if (anchor === undefined || anchor === null) return null;
  const { rowId, offset, seq } = anchor as { rowId?: unknown; offset?: unknown; seq?: unknown };
  if (typeof rowId !== "string" || !rowId || typeof offset !== "number" || !Number.isFinite(offset)) return undefined;
  const cleanSeq = validSeq(seq);
  return cleanSeq !== undefined ? { rowId, offset, seq: cleanSeq } : { rowId, offset };
}

/// Where a fresh page opens chat `sessionId`: the place its handshake carries, with no host round
/// trip, else the host's answer. The read is a round trip raced against `SCROLL_ANCHOR_READ_MS`,
/// and the page's client connects only after it, so a carried place starts the connect at once.
const openingAnchor = async (
  sessionId: string,
  place: unknown,
): Promise<(ScrollAnchor & { sessionId: string }) | undefined> => {
  const carried = carriedPlace(place);
  if (carried === undefined) return fetchScrollAnchor(sessionId);
  return carried ? { sessionId, ...carried } : undefined;
};

/// Where the reader left chat `sessionId`, read before an in-page switch draws it (`chat.select`), so the
/// transcript opens there from its first frame; undefined, synchronously, when nothing can answer (no
/// app: the gallery, a test page), so such a switch draws in its own turn as before.
const placeBeforeSwitch = (sessionId: string) =>
  window.cmuxAcpmuxActions?.["chat.scrollAnchor.get"] || hasNativeHost() ? fetchScrollAnchor(sessionId) : undefined;

export { fetchScrollAnchor, openingAnchor, placeBeforeSwitch };
