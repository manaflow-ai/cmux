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
// and the read forces no layout. A row whose drawn size still differs from its cached size on two
// such reads, with neither size changing between them, is one no report is coming for: the guard
// resizes it and writes one line to the page console. A hidden page draws no frame and is not read.

import { useEffect, useRef } from "react";
import type { ChatVirtualizerApi, StaleRowSize } from "../../../ui/useChatVirtualizer";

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
        if (!stale) {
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
