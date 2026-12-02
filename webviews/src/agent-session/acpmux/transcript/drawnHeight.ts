import { LayeredMap } from "../conversation/layeredMap";
import { skippedRow } from "../conversation/offscreenRows";
import { shelvedRow } from "../conversation/shelvedRows";
import type { AcpmuxRow } from "../model";

/// A row's height as the page drew it at a width. It places the row until its next version is drawn.
export type DrawnHeight = {
  sessionId?: string;
  version: number;
  width: number;
  height: number;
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
  status?: string,
  collapsing?: boolean,
  row?: AcpmuxRow,
) => void;

/// Enqueues a row's pre-paint measurement after all sibling content layout effects have written.
/// `defer`: a streamed token or the footer-to-reply-room swap. A compatible cached height holds
/// until the row's ResizeObserver reports a size change.
export type QueueDrawn = (
  node: HTMLElement,
  id: string,
  version: number,
  status?: string,
  defer?: "token" | "reply-room",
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
  return height > 0 || node.getClientRects().length > 0 ? height : undefined;
}

/// Whether a drawn row is collapsing to nothing (a read "New since you looked" line shrinking on the
/// motion step, SinceDivider.tsx): the layout shrinks its gaps with it (model.ts `collapsingHeight`).
export function collapsingRow(node: HTMLElement): boolean {
  return node.querySelector("[data-row-collapsing]") !== null;
}

/// Each drawn row's height by id (conversation/layeredMap.ts).
export type DrawnHeights = LayeredMap<DrawnHeight>;
