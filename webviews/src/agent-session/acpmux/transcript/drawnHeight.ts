import { isPageHidden } from "../../../ui/visibleInterval";
import { LayeredMap } from "../conversation/layeredMap";
import { skippedRow } from "../conversation/offscreenRows";
import { shelvedRow } from "../conversation/shelvedRows";
import type { AcpmuxRow } from "../model";

/// A row's height as the page drew it at a width. It places the row until its next version is drawn.
/// `actions`: whether a reply kept its action row's room then (model.ts `keepsReplyRoom`); a drawn
/// height taken without it, or with it, is stale once the row after the reply changes that.
export type DrawnHeight = {
  sessionId?: string;
  version: number;
  width: number;
  height: number;
  actions?: boolean;
  /// model.ts `statusEdge` when it was drawn: the room under the row depends on it.
  status?: string;
  /// Whether the row was collapsing to nothing then (it holds `[data-row-collapsing]`): its gaps
  /// shrink with it (model.ts `collapsingHeight`).
  collapsing?: true;
  /// What of the row was open when it was drawn, its state signature (conversation/rowOpenState.ts):
  /// a height drawn open never places the row closed, or the other way (`drawnOpenStateHolds`).
  open?: string;
};

/// `height` is undefined for a row the page has not laid out (drawnHeightOf). `row`: the row drawn,
/// whose open state the height is kept with (`DrawnHeight.open`).
export type ReportDrawn = (
  id: string,
  version: number,
  height: number | undefined,
  actions?: boolean,
  status?: string,
  collapsing?: boolean,
  row?: AcpmuxRow,
) => void;

/// Enqueues a row's pre-paint measurement after all sibling content layout effects have written.
/// `versionOnly`: only the row's version changed since its last queue (a streamed token), which the
/// row's ResizeObserver reports if it changed the row's size (queueDrawn). `reply-room` marks the
/// footer-to-reply-room class swap, whose border-box change is likewise reported by the observer.
export type QueueDrawn = (
  node: HTMLElement,
  id: string,
  version: number,
  actions?: boolean,
  status?: string,
  versionOnly?: boolean | "reply-room",
  row?: AcpmuxRow,
) => () => void;

/// A mounted row's drawn height, or undefined when the page has not laid it out (an undisplayed
/// transcript, or a DOM without layout): such a box has no client rects. A laid-out row that draws
/// nothing (a step of only quiet thoughts, a render update that joined an earlier card, a payload
/// that never came) is 0 high, and is placed at 0. Dropping that 0 as "not laid out" kept the row's
/// estimate, 26px for each of its items, as blank space in the transcript (Leo, 2026-10-21: a
/// screen-tall gap under "Worked for" and under an opened fold's last command).
/// The cleanup of a row whose commit queued no measure.
export const noQueue = () => {};

export function drawnHeightOf(node: HTMLElement): number | undefined {
  // A row whose contents the page skips (mounted away from the view, conversation/offscreenRows.ts)
  // is as high as it was placed: that is no drawn height, and it must not overwrite the estimate.
  if (skippedRow(node)) return undefined;
  // A shelved row (conversation/shelvedRows.ts) is as high as it was placed, the same way.
  if (shelvedRow(node)) return undefined;
  const height = node.getBoundingClientRect().height;
  // A parked tab kept drawn offscreen (`useHiddenRelease`) still reports valid positive heights,
  // while a collapsed hidden tab can report 0 with a client rect; never overwrite cached heights with 0 while hidden.
  if (isPageHidden(node.ownerDocument)) return height > 0 ? height : undefined;
  return height > 0 || node.getClientRects().length > 0 ? height : undefined;
}

/// Reads a row's drawn border-box height directly from its `ResizeObserverEntry` without forcing a
/// synchronous `getBoundingClientRect()` / `getClientRects()` layout read. Falls back to
/// `drawnHeightOf` only when `borderBoxSize` is unavailable (e.g. synthetic test entries) or when
/// both `blockSize` and `inlineSize` are 0 (to distinguish `display: none` from a laid-out 0px row).
export function drawnHeightFromEntry(
  entry: Pick<ResizeObserverEntry, "target"> & { borderBoxSize?: ResizeObserverEntry["borderBoxSize"] },
): number | undefined {
  const node = entry.target as HTMLElement;
  if (skippedRow(node) || shelvedRow(node)) return undefined;
  const hidden = isPageHidden(node.ownerDocument);
  const raw = entry.borderBoxSize;
  const box = Array.isArray(raw) ? raw[0] : (raw as ResizeObserverSize | undefined);
  if (box && typeof box.blockSize === "number" && Number.isFinite(box.blockSize)) {
    if (box.blockSize > 0) return box.blockSize;
    if (hidden) return undefined;
    if (typeof box.inlineSize === "number" && box.inlineSize > 0) return 0;
  }
  return drawnHeightOf(node);
}

/// Batches drawn-height reads across a set of row elements in a single read-only pass, reusing
/// `premeasured` entries (such as those from `drawnHeightFromEntry`) with zero DOM layout reads.
export function readDrawnHeights(
  nodes: Iterable<HTMLElement>,
  premeasured?: ReadonlyMap<HTMLElement, number | undefined>,
): Map<HTMLElement, number | undefined> {
  const heights = new Map<HTMLElement, number | undefined>();
  for (const node of nodes) {
    if (heights.has(node)) continue;
    if (premeasured?.has(node)) {
      heights.set(node, premeasured.get(node));
    } else {
      heights.set(node, drawnHeightOf(node));
    }
  }
  return heights;
}

/// Whether a drawn row is collapsing to nothing (a read "New since you looked" line shrinking on the
/// motion step, SinceDivider.tsx): the layout shrinks its gaps with it (model.ts `collapsingHeight`).
/// When `rowKind` is provided, non-divider rows skip the full DOM subtree `querySelector` scan in O(1).
export function collapsingRow(node: HTMLElement, rowKind?: string): boolean {
  if (rowKind !== undefined && rowKind !== "sinceDivider") return false;
  return node.querySelector("[data-row-collapsing]") !== null;
}

/// Each drawn row's height by id (conversation/layeredMap.ts).
export type DrawnHeights = LayeredMap<DrawnHeight>;
