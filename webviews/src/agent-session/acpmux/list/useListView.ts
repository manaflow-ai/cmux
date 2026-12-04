// What the anchored list's shell reads besides the engine's frame: the scroller's box, how far the
// bottom stack reaches over it, and the chat's Retry target.

import { useLayoutEffect, useMemo, useState } from "react";
import { flushSync } from "react-dom";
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

/// A size report is drawn in the frame it arrives in: a state update from an observer would render after
/// that frame's paint, and the rows would sit one frame at the place of the old size (a taller composer
/// over the last row, a shorter view's end below its foot). An effect's own update is drawn at once already.
function drawNow(update: () => void, fromObserver: boolean) {
  if (fromObserver) flushSync(update);
  else update();
}

/// The scroller's box, measured before paint and on every resize.
export function useListBox(ref: React.RefObject<HTMLElement | null>): ListBox {
  const [box, setBox] = useState(() => lastBox);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    // This list's own last box: `lastBox` is the last one of any list, and another pane's is no measure
    // of whether this one changed.
    let own: ListBox | undefined;
    const measure = (fromObserver: boolean) => {
      // No box (a hidden view): keep the last box, or every row would be measured again on show.
      if (node.clientHeight <= 0) return;
      const lane = Math.max(0, node.offsetWidth - node.clientWidth);
      const width = node.clientWidth + lane;
      const shell = node.closest<HTMLElement>(".acpmux-shell")?.clientWidth;
      const next = { height: node.clientHeight, width, lane, paneWidth: shell && shell > 0 ? shell : width };
      const changed = !own || !sameBox(own, next);
      own = next;
      lastBox = next;
      drawNow(() => setBox((before) => (sameBox(before, next) ? before : next)), fromObserver && changed);
    };
    measure(false);
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => measure(true));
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
    let last = NO_DOCK;
    const measure = (fromObserver: boolean) => {
      const stack = dock.getBoundingClientRect();
      const box = view.getBoundingClientRect();
      const space = stack.height > 0 ? Math.max(0, Math.min(stack.height, box.bottom - stack.top)) : 0;
      const holes = space > 0 ? dockClearStops(dockClearSpans(dock, box.bottom)) : "";
      const height = Math.max(0, stack.height);
      const changed = last.space !== space || last.height !== height || last.holes !== holes;
      if (changed) last = { space, height, holes };
      const next = last;
      drawNow(
        () =>
          setMeasured((before) =>
            before.space === next.space && before.height === next.height && before.holes === next.holes ? before : next,
          ),
        fromObserver && changed,
      );
    };
    measure(false);
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => measure(true));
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

/// The clear line: where what floats over the list's top starts (Jump to new, a subagent view's
/// corner). It is the lower of where the list shows (the scroller's top, plus the part a one-tab
/// pane's row floats over) and the header's bottom, so nothing placed from it reaches the tab strip
/// (https://github.com/manaflow-ai/cmux/issues/40021). Measured only while something floats there
/// (`floats`); a header or scroller that resizes moves the line before paint.
export function useClearTop(ref: React.RefObject<HTMLElement | null>, floats: boolean, topInset: number): number {
  const [clearTop, setClearTop] = useState(topInset);
  useLayoutEffect(() => {
    const scroller = ref.current;
    if (!floats || !scroller) return;
    const header = scroller.parentElement?.querySelector<HTMLElement>(":scope > .acpmux-header") ?? null;
    const measure = () => {
      const below = header ? header.offsetTop + header.offsetHeight : 0;
      const line = Math.max(scroller.offsetTop + topInset, below);
      setClearTop((now) => (now === line ? now : line));
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => flushSync(measure));
    observer.observe(scroller);
    if (header) observer.observe(header);
    return () => observer.disconnect();
  }, [ref, floats, topInset]);
  return clearTop;
}
