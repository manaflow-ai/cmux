// What the anchored list's shell reads besides the engine's frame: the scroller's box, how far the
// bottom stack reaches over it, and the chat's Retry target.

import { useLayoutEffect, useMemo, useState } from "react";
import { dockClearSpans, dockClearStops } from "../conversation/dockClear";
import { type RetryScan, retryScanOf } from "../conversation/turns";
import type { AcpmuxRow } from "../model";

/// The scroller's box. `width` includes the scrollbar's lane (`lane`): rows lay out across it, against
/// the scroller's full width like the composer. `paneWidth` is the pane's own width.
export type ListBox = { height: number; width: number; lane: number; paneWidth: number };

/// The last box a list measured, which the next list's first render starts from.
let lastBox: ListBox = { height: 600, width: 760, lane: 0, paneWidth: 760 };

const sameBox = (a: ListBox, b: ListBox) =>
  a.height === b.height && a.width === b.width && a.lane === b.lane && a.paneWidth === b.paneWidth;

/// The scroller's box, measured before paint and on every resize.
export function useListBox(ref: React.RefObject<HTMLElement | null>): ListBox {
  const [box, setBox] = useState(() => lastBox);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const measure = () => {
      // No layout box at all (a hidden view): keep the last box, or every row would be measured again on show.
      if (node.getClientRects().length === 0 || node.clientHeight <= 0) return;
      const lane = Math.max(0, node.offsetWidth - node.clientWidth);
      const width = node.clientWidth + lane;
      const shell = node.closest<HTMLElement>(".acpmux-shell")?.clientWidth;
      const next = { height: node.clientHeight, width, lane, paneWidth: shell && shell > 0 ? shell : width };
      lastBox = next;
      setBox((before) => (sameBox(before, next) ? before : next));
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [ref]);
  return box;
}

/// The bottom stack over the view: `space` is how far it reaches over the view's foot (the room under
/// the last row), `height` its whole height, `holes` the view mask's stops behind its clear rows.
export type ListDock = { space: number; height: number; holes: string };

const NO_DOCK: ListDock = { space: 0, height: 0, holes: "" };

/// The bottom stack's reach, measured before paint and whenever the stack or the view resizes.
export function useListDock(dock: HTMLElement | null | undefined, ref: React.RefObject<HTMLElement | null>): ListDock {
  const [measured, setMeasured] = useState(NO_DOCK);
  useLayoutEffect(() => {
    const view = ref.current;
    if (!dock || !view) {
      setMeasured(NO_DOCK);
      return;
    }
    const measure = () => {
      const stack = dock.getBoundingClientRect();
      const box = view.getBoundingClientRect();
      const space = stack.height > 0 ? Math.max(0, Math.min(stack.height, box.bottom - stack.top)) : 0;
      const holes = space > 0 ? dockClearStops(dockClearSpans(dock, box.bottom)) : "";
      const height = Math.max(0, stack.height);
      setMeasured((before) =>
        before.space === space && before.height === height && before.holes === holes
          ? before
          : { space, height, holes },
      );
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measure);
    observer.observe(dock);
    observer.observe(view);
    return () => observer.disconnect();
  }, [dock, ref]);
  return measured;
}

/// The chat's one Retry (turns.ts `retryScanOf`): the last prompt's reply footer, or the prompt if none.
/// Each scan reads only the rows after those the last scan's rows kept.
class RetryScanner {
  private last: RetryScan | undefined;

  scan(rows: readonly AcpmuxRow[]) {
    this.last = retryScanOf(rows, this.last);
    return this.last.target;
  }
}

/// The ids of the chat's Retry target. They key the context, so a streamed token redraws no prompt or footer.
export function useRetryTarget(rows: readonly AcpmuxRow[]): { promptId?: string; footerId?: string } {
  const [scanner] = useState(() => new RetryScanner());
  const target = useMemo(() => scanner.scan(rows), [scanner, rows]);
  const { promptId, footerId } = target;
  return useMemo(() => ({ promptId, footerId }), [promptId, footerId]);
}
