import { KeptLayouts } from "./conversation/keptLayouts";
import type { AcpmuxRow } from "./model";
import type { DrawnHeights } from "./transcript/drawnHeight";
import type { ScrollAnchor } from "./transcript/scrollAnchors";

/// The layouts of the chats this page's transcripts showed (conversation/keptLayouts.ts). It lives
/// outside VirtualTranscript.tsx so that file exports only components and keeps Fast Refresh.
export const keptLayouts = new KeptLayouts<DrawnHeights, AcpmuxRow>();

/// Where each chat's reader rests now (VirtualTranscript's `seenAnchor`; null at the latest row), for the
/// chat's render seed at the quit (chatSnapshot/dataSeed.ts). One map write per settled pass, no page read.
const places = new Map<string, ScrollAnchor | null>();
export function notePlace(sessionId: string | undefined, place: ScrollAnchor | null | undefined): void {
  if (sessionId && place !== undefined) places.set(sessionId, place);
}
export function placeOf(sessionId: string | undefined): ScrollAnchor | null | undefined {
  return sessionId ? places.get(sessionId) : undefined;
}

/// A chat likely shown next, folded and shaped ahead while the page is idle (App.tsx `shapeAheadFrom`):
/// a transcript measures its rows in an idle slot, so its first show seeds its estimates from them as a
/// switch back does (conversation/keptLayouts.ts `offerAhead`).
/// `live`: the running turn's rows (turns.ts `warmLiveTurn`), measured after `rows`, each not among them
/// already as the same object: a row of both seeds by its live height, which the switch draws.
export function layoutAhead(sessionId: string, rows: readonly AcpmuxRow[], live: readonly AcpmuxRow[] = []): void {
  if (live.length === 0) return keptLayouts.offerAhead(sessionId, rows);
  const drawn = new Set(rows);
  keptLayouts.offerAhead(sessionId, [...rows, ...live.filter((row) => !drawn.has(row))]);
}
