// The annotation chip's and a reply's "Annotation N" hover card (AnnotationChip.tsx, AnnotationRef.tsx).
import { useCallback, useEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

const CLOSE_DELAY_MS = 100;

/** A hover card that a pointer down inside keeps open: `hideSoon` then waits for a pointer down
 *  outside `anchor` and the card, or Escape (Lucas, 2026-12-06: "currently clicking on annotations
 *  there closes the popover"). */
export function useKeptHover(anchor: HTMLElement | null) {
  const [open, setOpen] = useState(false);
  const kept = useRef(false);
  const card = useRef<HTMLElement | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const close = useCallback(() => {
    clearTimeout(timer.current);
    kept.current = false;
    setOpen(false);
  }, []);
  const show = useCallback(() => {
    clearTimeout(timer.current);
    setOpen(true);
  }, []);
  const hideSoon = useCallback(() => {
    clearTimeout(timer.current);
    if (kept.current) return;
    if (isPageHidden(anchor?.ownerDocument)) {
      setOpen(false);
      return;
    }
    timer.current = setTimeout(() => {
      if (!kept.current) setOpen(false);
    }, CLOSE_DELAY_MS);
  }, [anchor]);
  const keep = useCallback(() => {
    clearTimeout(timer.current);
    kept.current = true;
  }, []);
  useEffect(() => () => clearTimeout(timer.current), []);
  useEffect(() => {
    if (!open || !anchor) return;
    const doc = anchor.ownerDocument;
    const outside = (event: PointerEvent) => {
      const target = event.target as Node | null;
      if (!kept.current || !target || anchor.contains(target) || card.current?.contains(target)) return;
      close();
    };
    // Escape closes the list; it stops there only when the list was kept open, so over a hovered list
    // it still reaches the composer (stopping the agent).
    const escape = (event: KeyboardEvent) => {
      if (
        event.key !== "Escape" ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey
      )
        return;
      if (kept.current) event.stopPropagation();
      close();
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden && !kept.current) close();
    }, doc);
    doc.addEventListener("pointerdown", outside, true);
    doc.addEventListener("keydown", escape, true);
    return () => {
      stopVisibility();
      doc.removeEventListener("pointerdown", outside, true);
      doc.removeEventListener("keydown", escape, true);
    };
  }, [open, anchor, close]);
  return { open, setOpen, show, hideSoon, keep, close, card };
}
