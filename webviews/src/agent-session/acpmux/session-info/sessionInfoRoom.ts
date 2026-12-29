import { useLayoutEffect, useState } from "react";
import { flushSync } from "react-dom";
import { observeElementResize, observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { SIDE_PANEL, paneRoom, type PaneRoom } from "./sessionInfoModel";

/// Composer stack height (`.acpmux-dock` in `shell`) while `on`: from its highest child's top to the
/// shell's foot. A new chat's dock is `display: contents` (bottomStack.css), so only children have boxes.
/// One ResizeObserver on dock and children (a MutationObserver re-observes), disconnected when `on` goes
/// false or the shell changes. Changes draw in the same frame (flushSync in Phase 2, like VirtualTranscript);
/// a scheduled render drew the old foot over the grown stack.
export function useDockHeight(shell: HTMLElement | null | undefined, on: boolean): number {
  const [height, setHeight] = useState(0);
  useLayoutEffect(() => {
    const dock = on ? shell?.querySelector<HTMLElement>(".acpmux-dock") : null;
    if (!shell || !dock) return;
    const readHeight = (): number | undefined => {
      const shellBox = shell.getBoundingClientRect();
      if (shellBox.width <= 0 && shellBox.height <= 0 && shell.clientWidth <= 0 && shell.clientHeight <= 0) {
        return undefined;
      }
      let top = Infinity;
      const dockBox = dock.getBoundingClientRect();
      if (dockBox.height > 0) top = Math.min(top, dockBox.top);
      const { children } = dock;
      for (let i = 0; i < children.length; i += 1) {
        const box = children[i]!.getBoundingClientRect();
        if (box.height > 0) top = Math.min(top, box.top);
      }
      return top === Infinity ? 0 : Math.max(0, Math.round(shellBox.bottom - top));
    };
    let last = readHeight();
    if (last !== undefined) setHeight(last);
    let observing = false;
    const prepareRead = (): (() => void) | undefined => {
      const next = readHeight();
      if (next === undefined || next === last) return;
      const commit = () => {
        last = next;
        setHeight(next);
      };
      return observing ? () => flushSync(commit) : commit;
    };
    const doc = shell.ownerDocument;
    const stops = new Map<Element, () => void>();
    const current = new Set<Element>();
    const syncObserved = () => {
      current.clear();
      current.add(dock);
      const { children } = dock;
      for (let i = 0; i < children.length; i += 1) current.add(children[i]!);
      for (const [el, stop] of stops) {
        if (!current.has(el)) {
          stop();
          stops.delete(el);
        }
      }
      for (const el of current) {
        if (!stops.has(el)) stops.set(el, observeElementResize(el, prepareRead));
      }
      current.clear();
    };
    const children = new MutationObserver(() => {
      syncObserved();
      prepareRead()?.();
    });
    if (!isPageHidden(doc)) {
      syncObserved();
      children.observe(dock, { childList: true });
    }
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        children.disconnect();
      } else {
        syncObserved();
        prepareRead()?.();
        children.observe(dock, { childList: true });
      }
    }, doc);
    return () => {
      stopVisibility();
      children.disconnect();
      for (const stop of stops.values()) stop();
      stops.clear();
    };
  }, [shell, on]);
  return height;
}

const UNMEASURED: PaneRoom = { width: 0, side: 0, height: 0 };
const samePaneRoom = (a: PaneRoom, b: PaneRoom) => a.width === b.width && a.side === b.side && a.height === b.height;

/// The chat's room, followed as the pane resizes and the side panel changes (`beside`); width 0 until
/// measured. A resize draws in the frame with the new width (observer runs after layout, before paint;
/// `flushSync` in Phase 2): plain state drew later, the panel floating over the narrowed transcript.
export function usePaneRoom(shell: HTMLElement | null | undefined, live: boolean, beside: unknown): PaneRoom {
  const [room, setRoom] = useState<PaneRoom>(UNMEASURED);
  useLayoutEffect(() => {
    if (!shell || !live) return;
    const readRoom = (): PaneRoom | undefined => {
      if (shell.clientWidth <= 0 && shell.clientHeight <= 0) return undefined;
      return paneRoom(shell);
    };
    let last = readRoom();
    if (last) setRoom((current) => (samePaneRoom(current, last!) ? current : last!));
    const side = shell.querySelector<HTMLElement>(SIDE_PANEL);
    let observing = false;
    const stop = observeElementsResize([shell, side], () => {
      const next = readRoom();
      if (!next || (last && samePaneRoom(next, last))) return;
      const commit = () => {
        last = next;
        setRoom((current) => (samePaneRoom(current, next) ? current : next));
      };
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    return stop;
  }, [shell, live, beside]);
  return room;
}
