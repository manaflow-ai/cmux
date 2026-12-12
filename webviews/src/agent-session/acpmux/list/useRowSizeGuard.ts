// The row size guard of the TanStack transcript: no mounted row keeps a cached size the page does
// not draw.
//
// A row's place is the sum of the cached sizes over it (TanStackTranscript.tsx), and a mounted row's
// later size reaches the cache only through TanStack's ResizeObserver. TanStack skips that report in
// some states (a row away from a smooth scroll command's target, `shouldMeasureDuringScroll`), and
// the observer says nothing again while the row's box stays as it is. The row then keeps its early
// size, and the rows after it draw over its text.
//
// After each commit the guard reads the mounted rows once the next frame is drawn: after that
// frame's layout and its ResizeObserver reports, so a row the observer reported is not stale by then
// and the read forces no layout. A stale row is one whose own box is higher than its cached size (the
// next row starts inside it), or whose cached size is far over what it draws (a hole under it). A
// cached size also holds the gap under the row, which the transcript changes on its own clock as the
// rows after it arrive: a difference of a gap's size is not the guard's, and correcting it moved
// rows in view by 16 px in the middle of a stream. A row stale on two reads, with neither size
// changing between them, is one no report is coming for: the guard resizes it and writes one line to
// the page console. A hidden page draws no frame and is not read.

import { useEffect, useRef } from "react";
import type { ChatVirtualizerApi, StaleRowSize } from "../../../ui/useChatVirtualizer";
import { drawnHeightOf } from "../transcript/drawnHeight";

/// A cached size this far over the drawn one is a hole, not a gap that changed (gaps are under 48 px).
const HOLE_PX = 64;

/// Whether the row's own box (`body`, without the gap under it) shows the cached size is wrong.
export function staleRow(stale: StaleRowSize, body: number): boolean {
  return body > stale.cached + 0.5 || stale.cached - stale.drawn > HOLE_PX;
}

/// Lines the guard writes per page: enough to name a cause, never a flood.
const REPORT_LIMIT = 20;
let reports = 0;

function report(node: Element, stale: StaleRowSize): void {
  if (reports >= REPORT_LIMIT) return;
  reports += 1;
  const kind = /acpmux-(?!row)([\w-]+)/.exec(node.className)?.[1] ?? "row";
  console.warn(
    `chat.row.stale kind=${kind} index=${stale.index} cached=${stale.cached.toFixed(1)} drawn=${stale.drawn.toFixed(1)}`,
  );
}

export function useRowSizeGuard(
  api: ChatVirtualizerApi,
  thread: React.RefObject<HTMLElement | null>,
  released: boolean,
  /// The row's own drawn height, undefined when the page has not laid it out.
  bodyOf: (node: HTMLElement) => number | undefined = drawnHeightOf,
): void {
  /// Whether a read waits or runs: one serves every commit until it ends.
  const waits = useRef(false);
  const frame = useRef(0);
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const seen = useRef(new WeakMap<Element, StaleRowSize>());
  // Every commit: a row can grow on any of them.
  useEffect(() => {
    if (released || waits.current || typeof requestAnimationFrame !== "function") return;
    const check = () => {
      timer.current = undefined;
      const host = thread.current;
      if (!host) {
        waits.current = false;
        return;
      }
      // A scroll's own measures and scroll writes come first; the guard reads once it rests.
      if (api.scrolling()) {
        wait();
        return;
      }
      let again = false;
      // Read every row first, then resize: a resize can commit, and a read after it lays out again.
      const fixes: [Element, StaleRowSize][] = [];
      for (const node of host.querySelectorAll<HTMLElement>(".acpmux-row")) {
        const stale = api.staleSize(node);
        const body = stale ? bodyOf(node) : undefined;
        if (!stale || body === undefined || !staleRow(stale, body)) {
          seen.current.delete(node);
          continue;
        }
        const was = seen.current.get(node);
        if (was && was.index === stale.index && was.cached === stale.cached && was.drawn === stale.drawn) {
          seen.current.delete(node);
          fixes.push([node, stale]);
        } else {
          seen.current.set(node, stale);
          again = true;
        }
      }
      for (const [node, stale] of fixes) {
        report(node, stale);
        api.resizeItem(stale.index, stale.drawn);
      }
      if (again) wait();
      else waits.current = false;
    };
    const wait = () => {
      waits.current = true;
      frame.current = requestAnimationFrame(() => {
        frame.current = 0;
        timer.current = setTimeout(check, 0);
      });
    };
    wait();
  });
  useEffect(
    () => () => {
      if (frame.current !== 0) cancelAnimationFrame(frame.current);
      if (timer.current !== undefined) clearTimeout(timer.current);
      frame.current = 0;
      timer.current = undefined;
      waits.current = false;
    },
    [],
  );
}
