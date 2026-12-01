import { KeptLayouts } from "./conversation/keptLayouts";
import type { AcpmuxRow } from "./model";
import type { DrawnHeights } from "./transcript/drawnHeight";

/// The layouts of the chats this page's transcripts showed (conversation/keptLayouts.ts). It lives
/// outside VirtualTranscript.tsx so that file exports only components and keeps Fast Refresh.
export const keptLayouts = new KeptLayouts<DrawnHeights, AcpmuxRow>();

/// A chat likely shown next, folded and shaped ahead while the page is idle (App.tsx `shapeAheadFrom`):
/// a transcript measures its rows in an idle slot, so its first show seeds its estimates from them as a
/// switch back does (conversation/keptLayouts.ts `offerAhead`).
export function layoutAhead(sessionId: string, rows: readonly AcpmuxRow[]): void {
  keptLayouts.offerAhead(sessionId, rows);
}
