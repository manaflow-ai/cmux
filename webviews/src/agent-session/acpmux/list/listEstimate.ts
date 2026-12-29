// The anchored list's height estimate: `layoutConversation` (model.ts) with the caches it reads kept
// between renders. A class held in state, not refs, so a render reads and writes no ref.
//
// A chat shown again in the same page, or measured ahead while the page was idle, takes its rows'
// heights from the layout kept for it (conversation/keptLayouts.ts), by row id, version and text: its
// show measures only the rows that changed. A cold open takes them from the page's height cache by
// content (conversation/turnRenderCache.ts). Both stores are the shipped list's.

import {
  type AcpmuxRow,
  type ConversationLayout,
  type PreparedRow,
  type RowHeights,
  LayoutBuffers,
  layoutConversation,
} from "../model";
import { turnRenderCache } from "../conversation/turnRenderCache";
import { type NativeRegistry } from "../rows/rowProps";
import { gridScale } from "../transcriptGrid";
import { keptLayouts } from "../transcriptKeptLayouts";
import { rowKind } from "../virtualTranscriptModel";
import type { TranscriptView } from "../conversation/transcriptView";

/// What an estimate is made with besides the rows and their width: another one starts over.
export type EstimateSource = {
  registry: NativeRegistry;
  sessionId: string | undefined;
  look: unknown;
  attachments: unknown;
  /// The transcript view the rows open by (transcriptView.ts): model.ts estimates what each view opens.
  view?: TranscriptView;
};

/// Serializes `ResolvedTranscriptLook` (`{ look, tokens }`) deterministically with sorted token keys
/// and a safe fallback for any other value.
function serializeTranscriptLook(tl: unknown): string {
  if (!tl || typeof tl !== "object") return String(tl ?? "");
  const obj = tl as { look?: unknown; tokens?: unknown };
  if (typeof obj.look === "string") {
    const tokens = obj.tokens && typeof obj.tokens === "object" ? (obj.tokens as Record<string, unknown>) : undefined;
    let tokenPairs = "";
    if (tokens) {
      const keys = Object.keys(tokens);
      if (keys.length > 1) keys.sort();
      for (let i = 0; i < keys.length; i += 1) {
        const k = keys[i]!;
        if (i > 0) tokenPairs += ",";
        tokenPairs += `${k}=${String(tokens[k] ?? "")}`;
      }
    }
    return `${obj.look}{${tokenPairs}}`;
  }
  try {
    return JSON.stringify(tl) ?? "";
  } catch {
    return "";
  }
}

/// The look a height in the page's height cache was measured with: serializes layout-affecting
/// `ChatDisplay` fields instead of `String(look)` (`"[object Object]"`) so custom font/scale/look
/// settings never read stale row heights from another look.
export const heightLook = (source: Pick<EstimateSource, "look" | "attachments" | "view">) => {
  const look = source.look;
  let lookKey: string;
  if (look && typeof look === "object") {
    const d = look as Record<string, unknown>;
    lookKey = `${String(d.font ?? "")}|${String(d.uiFont ?? "")}|${String(d.uiFamily ?? "")}|${String(d.proseFamily ?? "")}|${String(d.fontSize ?? "")}|${String(d.lineHeight ?? "")}|${String(d.codeFamily ?? "")}|${String(d.codeScale ?? "")}|${String(d.minimal ?? "")}|${String(d.replyFont ?? "")}|${String(d.replyFontSize ?? "")}|${String(d.promptFont ?? "")}|${String(d.promptFontSize ?? "")}|${serializeTranscriptLook(d.transcriptLook)}`;
  } else {
    lookKey = String(look ?? "");
  }
  // Normal keeps the key it had; a row's height in Thinking or Verbose is another height.
  const view = source.view && source.view !== "normal" ? `:${source.view}` : "";
  return `${lookKey}:${String(source.attachments)}${view}`;
};

/// Rows buffered above and below the mounted window during a width change / live resize so each
/// drag frame measures only O(mounted) rows instead of re-measuring every row in the chat.
const LIVE_RESIZE_BUFFER = 24;

export type EstimateNearWindow = {
  first: number;
  last: number;
  /// True while a live resize drag is in progress; false on settle.
  live?: boolean;
};

export class ListEstimator {
  /// Prepared text by row (model.ts keeps the most recently measured).
  private prepared = new Map<string, PreparedRow>();
  /// Estimated heights by row object: a changed list measures only its changed rows.
  private heights: RowHeights = new WeakMap();
  private readonly buffers = new LayoutBuffers();
  private source: EstimateSource | undefined;
  private last: { rows: readonly AcpmuxRow[]; layout: ConversationLayout; width: number; partial: boolean } | undefined;
  /// Last committed mounted window for the active session, recorded in `useLayoutEffect`.
  private mounted:
    | { sessionKey: string; first: number; last: number; firstId: string | undefined; rowCount: number }
    | undefined;
  private lastSettleToken: number | undefined;
  /// Rows array whose non-rough entries are already populated in `this.heights`.
  private seededRows: readonly AcpmuxRow[] | undefined;

  /// Records the currently mounted row window `[first, last)` for the active session so width
  /// changes measure only the visible window plus a small buffer instead of the whole transcript.
  noteMounted(sessionKey: string, rows: readonly AcpmuxRow[], first: number, last: number): void {
    if (last <= first || rows.length === 0) return;
    const clampedFirst = Math.max(0, Math.min(first, rows.length - 1));
    const clampedLast = Math.max(clampedFirst + 1, Math.min(last, rows.length));
    this.mounted = {
      sessionKey,
      first: clampedFirst,
      last: clampedLast,
      firstId: rows[clampedFirst]?.id,
      rowCount: rows.length,
    };
  }

  /// Whether the last estimate was a partial live-resize pass that should settle once width holds.
  isPartial(): boolean {
    return this.last?.partial === true;
  }

  private resolveNearWindow(
    rows: readonly AcpmuxRow[],
    sessionKey: string,
    explicit?: EstimateNearWindow,
  ): { from: number; to: number } | undefined {
    if (rows.length === 0) return undefined;
    let first: number;
    let last: number;
    if (explicit !== undefined) {
      if (explicit.last <= explicit.first) return undefined;
      first = explicit.first;
      last = explicit.last;
    } else {
      const m = this.mounted;
      if (!m || m.sessionKey !== sessionKey || m.last <= m.first) return undefined;
      let shift = 0;
      if (m.firstId !== undefined && rows[m.first]?.id !== m.firstId) {
        const candidate = rows.length - m.rowCount;
        if (rows[m.first + candidate]?.id === m.firstId) shift = candidate;
        else if (this.last?.rows !== rows) return undefined;
      }
      first = m.first + shift;
      last = m.last + shift;
    }
    const from = Math.max(0, first - LIVE_RESIZE_BUFFER);
    const to = Math.min(rows.length, last + LIVE_RESIZE_BUFFER);
    if (to <= from || (to - from) * 2 >= rows.length) return undefined;
    return { from, to };
  }

  /// Each row's estimated height and gap at `width`. Rows the last estimate started with keep their places.
  /// When `roughAbove` is set (px from the bottom), older rows above that band use cheap char-count fallbacks
  /// instead of synchronous Markdown lexing so initial chat open only lexes rows near the viewport.
  estimate(
    rows: readonly AcpmuxRow[],
    width: number,
    source: EstimateSource,
    roughAbove?: number,
    options?: { settleToken?: number; near?: EstimateNearWindow },
  ): ConversationLayout {
    const before = this.source;
    const beforeKey = before?.sessionId ?? "";
    const sourceKey = source.sessionId ?? "";
    const sameSessionKey = before !== undefined && beforeKey === sourceKey;
    const adoptedSession =
      before !== undefined &&
      beforeKey === "" &&
      sourceKey !== "" &&
      before.registry === source.registry &&
      before.look === source.look &&
      before.attachments === source.attachments &&
      before.view === source.view &&
      this.last !== undefined &&
      this.last.rows.length > 0;
    if (
      before !== undefined &&
      (sameSessionKey || adoptedSession) &&
      before.registry === source.registry &&
      before.look === source.look &&
      before.attachments === source.attachments &&
      before.view === source.view
    ) {
      if (adoptedSession && this.mounted && this.mounted.sessionKey === "") {
        this.mounted = { ...this.mounted, sessionKey: sourceKey };
      }
      this.source = source;
    } else if (
      !before ||
      before.registry !== source.registry ||
      beforeKey !== sourceKey ||
      before.look !== source.look ||
      before.attachments !== source.attachments ||
      before.view !== source.view
    ) {
      // Row ids and versions are local to a session, and a look or registry measures every row anew.
      this.prepared = new Map();
      this.heights = new WeakMap();
      this.last = undefined;
      this.mounted = undefined;
      this.seededRows = undefined;
      this.lastSettleToken = options?.settleToken;
      this.source = source;
      const { sessionId } = source;
      // Another chat takes the heights it left in this page. The same chat in another look or
      // registry keeps none: what it left was measured with the old one.
      if (sessionId !== undefined) {
        if (before?.sessionId === sessionId) keptLayouts.forget(sessionId);
        else keptLayouts.show(sessionId, source.look, source.attachments, source.registry, gridScale());
      }
    }
    const { registry } = source;
    const last = this.last;
    const settleToken = options?.settleToken;
    const settledNow = settleToken !== undefined && settleToken !== this.lastSettleToken;
    // StrictMode / repeated render with identical inputs during a live resize: keep the partial layout.
    if (
      last !== undefined &&
      last.partial &&
      last.width === width &&
      last.rows === rows &&
      !settledNow &&
      options?.near?.live !== false
    ) {
      return last.layout;
    }
    if (settleToken !== undefined) this.lastSettleToken = settleToken;

    const widthMoved = last !== undefined && last.width !== width && width > 0;
    const window = this.resolveNearWindow(rows, sourceKey, options?.near);
    const liveResize = widthMoved && window !== undefined && options?.near?.live !== false;
    const resizing = liveResize && last !== undefined ? { rows: last.rows, layout: last.layout, ...window } : undefined;
    const partial = resizing !== undefined;
    // Never use a partial or rough layout as a `previous` prefix base (matches VirtualTranscript `estimateFrom`).
    const previous =
      last !== undefined && last.width === width && !last.partial && !last.layout.rough
        ? { rows: last.rows, layout: last.layout }
        : undefined;
    // At a new width or when settling after a partial live resize, rows away from the view keep their
    // last height unvisited (`layoutConversation` `near.all` + `LayoutCarry`), so both drag frames and
    // settle stay O(mounted) instead of scanning all 8,000 rows.
    const near = window !== undefined && (widthMoved || last?.partial === true) ? { ...window, all: true } : window;
    // Skip O(N) `keptLayouts.seed` scan during live resize or when this exact non-rough `rows` array
    // is already populated in `this.heights` (`keptLayouts.seed` is a no-op for rows already in `into`).
    const skipSeed = resizing !== undefined || this.seededRows === rows;
    const known = skipSeed
      ? this.heights
      : keptLayouts.seed(source.sessionId, rows, this.heights, gridScale(), { width, lookKey: heightLook(source) });

    const layout = layoutConversation(
      rows,
      width,
      this.prepared,
      (row, measureWidth) => registry[rowKind(row)]?.measure?.(row, measureWidth),
      known,
      previous,
      source.sessionId,
      resizing,
      near,
      roughAbove,
      this.buffers,
    );
    if (!layout.rough && !partial) this.seededRows = rows;
    this.last = { rows, layout, width, partial };
    return layout;
  }

  /// Keeps what the last estimate laid out for the chat's next show: references only. Called after a commit.
  /// Pass `{ persist: false }` during active width changes so `turnRenderCache.putRowHeights` is deferred
  /// until the width settles.
  record(options?: { persist?: boolean }) {
    const { source, last } = this;
    if (!source || source.sessionId === undefined || !last) return;
    keptLayouts.record(source.sessionId, {
      // The engine reads a mounted row's drawn height itself, at each mount.
      drawn: undefined,
      rows: last.rows,
      heights: this.heights,
      look: source.look,
      view: source.attachments,
      registry: source.registry,
    });
    if (options?.persist !== false && !last.partial) {
      turnRenderCache.putRowHeights(last.rows, this.heights, last.width, gridScale(), heightLook(source));
    }
  }

  /// Persists the last settled estimate's row heights into the disk-backed render cache.
  persistHeights() {
    const { source, last } = this;
    if (!source || source.sessionId === undefined || !last || last.partial) return;
    turnRenderCache.putRowHeights(last.rows, this.heights, last.width, gridScale(), heightLook(source));
  }
}
