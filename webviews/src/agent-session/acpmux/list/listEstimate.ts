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
    const tokenPairs = tokens
      ? Object.keys(tokens)
          .sort()
          .map((k) => `${k}=${String(tokens[k] ?? "")}`)
          .join(",")
      : "";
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
    lookKey = [
      d.font,
      d.uiFont,
      d.uiFamily,
      d.proseFamily,
      d.fontSize,
      d.lineHeight,
      d.codeFamily,
      d.codeScale,
      d.minimal,
      d.replyFont,
      d.replyFontSize,
      d.promptFont,
      d.promptFontSize,
      serializeTranscriptLook(d.transcriptLook),
    ]
      .map((v) => String(v ?? ""))
      .join("|");
  } else {
    lookKey = String(look ?? "");
  }
  // Normal keeps the key it had; a row's height in Thinking or Verbose is another height.
  const view = source.view && source.view !== "normal" ? `:${source.view}` : "";
  return `${lookKey}:${String(source.attachments)}${view}`;
};

export class ListEstimator {
  /// Prepared text by row (model.ts keeps the most recently measured).
  private prepared = new Map<string, PreparedRow>();
  /// Estimated heights by row object: a changed list measures only its changed rows.
  private heights: RowHeights = new WeakMap();
  private readonly buffers = new LayoutBuffers();
  private source: EstimateSource | undefined;
  private last: { rows: readonly AcpmuxRow[]; layout: ConversationLayout; width: number } | undefined;

  /// Each row's estimated height and gap at `width`. Rows the last estimate started with keep their places.
  /// When `roughAbove` is set (px from the bottom), older rows above that band use cheap char-count fallbacks
  /// instead of synchronous Markdown lexing so initial chat open only lexes rows near the viewport.
  estimate(rows: readonly AcpmuxRow[], width: number, source: EstimateSource, roughAbove?: number): ConversationLayout {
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
    const layout = layoutConversation(
      rows,
      width,
      this.prepared,
      (row, measureWidth) => registry[rowKind(row)]?.measure?.(row, measureWidth),
      keptLayouts.seed(source.sessionId, rows, this.heights, gridScale(), { width, lookKey: heightLook(source) }),
      last && last.width === width ? { rows: last.rows, layout: last.layout } : undefined,
      source.sessionId,
      undefined,
      undefined,
      roughAbove,
      this.buffers,
    );
    this.last = { rows, layout, width };
    return layout;
  }

  /// Keeps what the last estimate laid out for the chat's next show: references only. Called after a commit.
  record() {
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
    turnRenderCache.putRowHeights(last.rows, this.heights, last.width, gridScale(), heightLook(source));
  }
}
