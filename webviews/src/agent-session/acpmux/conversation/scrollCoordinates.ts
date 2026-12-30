import { writeScrollTop } from "./scrollController";

/** The transcript's logical row coordinates may fall between the browser's physical scroll ticks. */
export type ScrollCoordinateNode = {
  scrollTop: number;
  style: Pick<CSSStyleDeclaration, "setProperty" | "removeProperty">;
};

type ScrollOriginEntry = {
  origin: number;
  hasOrigin: boolean;
  thread: HTMLElement | null | undefined;
};
const states = new WeakMap<ScrollCoordinateNode, ScrollOriginEntry>();
/**
 * The origin is the thread's top margin: it moves the thread (absolutely placed at its `top`) by the
 * remainder in layout, as an offset of its `top` would. A plain property, not a custom one: Chromium
 * restyles an element and its children when an inline custom property changes (276 elements on a
 * 1,480-element chat, registered and non-inherited alike), and an element alone for a plain one (4).
 * Written on the scroller as an inherited custom property, each write restyled every element under it
 * (1,972), per streamed token.
 */
export const SCROLL_ORIGIN_PROPERTY = "margin-top";

export function scrollOrigin(node: ScrollCoordinateNode): number {
  const entry = states.get(node);
  return entry !== undefined && entry.hasOrigin ? entry.origin : 0;
}

/** Logical layout coordinates; ordinary wheel deltas change only the physical offset. */
export function layoutScrollTop(node: ScrollCoordinateNode): number {
  return node.scrollTop - scrollOrigin(node);
}

/** Convert a row-layout target to the current physical scrolling coordinate system. */
export function physicalScrollTop(node: ScrollCoordinateNode, logicalTop: number): number {
  return logicalTop + scrollOrigin(node);
}

/**
 * Where the origin is written: the transcript's thread (VirtualTranscript `.acpmux-thread`, the
 * scroller's spacer's child), the element it moves, so a write restyles that element alone. A node
 * with no thread (a test's) holds it itself.
 */
function originStyle(node: ScrollCoordinateNode, entry: ScrollOriginEntry): ScrollCoordinateNode["style"] {
  const cached = entry.thread;
  if (cached !== undefined) {
    if (cached === null) return node.style;
    const spacer = cached.parentElement;
    if (spacer !== null && spacer.parentElement === (node as unknown as Element)) {
      return cached.style;
    }
    entry.thread = undefined;
  }
  const query = (node as unknown as { querySelector?: Element["querySelector"] }).querySelector;
  if (typeof query !== "function") {
    entry.thread = null;
    return node.style;
  }
  const thread = query.call(node, ":scope > .acpmux-spacer > .acpmux-thread") as HTMLElement | null;
  if (thread !== null) {
    const spacer = thread.parentElement;
    if (spacer !== null && spacer.parentElement === (node as unknown as Element)) {
      entry.thread = thread;
    }
    return thread.style;
  }
  return node.style;
}

/** Reset on an intentional navigation/session/follow handoff, before its target is written. */
export function clearScrollOrigin(node: ScrollCoordinateNode): void {
  // No origin held, none written: nothing to restyle.
  const entry = states.get(node);
  if (entry === undefined || !entry.hasOrigin) return;
  entry.hasOrigin = false;
  entry.origin = 0;
  originStyle(node, entry).removeProperty(SCROLL_ORIGIN_PROPERTY);
}

/**
 * The existing row-anchor caller's one scroll write, followed by a bounded placement residual.
 * Applying this CSS origin on the thread (together with its existing lift) preserves row pixels;
 * a clamp or stale write rebases instead of translating the thread by a large distance.
 */
export function writeAnchorScrollTop(node: ScrollCoordinateNode, desiredLogicalTop: number): number {
  writeScrollTop(node, desiredLogicalTop, "anchor");
  return retainScrollOrigin(node, desiredLogicalTop);
}

/** Keep logical placement after an existing rounded physical write, without writing scrollTop again. */
export function retainScrollOrigin(node: ScrollCoordinateNode, desiredLogicalTop: number): number {
  const residual = node.scrollTop - desiredLogicalTop;
  let entry = states.get(node);
  if (residual === 0 || !Number.isFinite(residual) || Math.abs(residual) > 1) {
    if (entry !== undefined && entry.hasOrigin) {
      entry.hasOrigin = false;
      entry.origin = 0;
      originStyle(node, entry).removeProperty(SCROLL_ORIGIN_PROPERTY);
    }
    return 0;
  }
  // The same remainder as the one written: the thread already stands there.
  if (entry === undefined) {
    entry = { origin: residual, hasOrigin: true, thread: undefined };
    states.set(node, entry);
    originStyle(node, entry).setProperty(SCROLL_ORIGIN_PROPERTY, `${residual}px`);
  } else if (!entry.hasOrigin || entry.origin !== residual) {
    entry.origin = residual;
    entry.hasOrigin = true;
    originStyle(node, entry).setProperty(SCROLL_ORIGIN_PROPERTY, `${residual}px`);
  }
  return residual;
}
