import { useCallback, useEffect, useRef, useState, type MouseEvent } from "react";
import { MOTION_MS } from "../motion/scale.generated";

/** Grace window before a hovered submenu closes after pointer leave (diagonal travel across the corner). */
export const HOVER_SUBMENU_CLOSE_GRACE_MS = MOTION_MS.standard;

export type HoverSubmenuTimers = {
  set: (callback: () => void, delayMs: number) => number;
  clear: (id: number) => void;
};

const defaultTimers: HoverSubmenuTimers = {
  set: (callback, delayMs) => window.setTimeout(callback, delayMs),
  clear: (id) => window.clearTimeout(id),
};

export type UseHoverSubmenuOptions = {
  graceMs?: number;
  timers?: HoverSubmenuTimers;
};

/**
 * Manages hover open/close state for a floating submenu beside its trigger item.
 *
 * - Keeps the submenu open across brief diagonal leaves (`HOVER_SUBMENU_CLOSE_GRACE_MS`),
 *   cancelling dismissal immediately if the pointer re-enters.
 * - Never closes while a pointer button is held (`event.buttons !== 0`), so dragging a
 *   scrollable submenu's scrollbar thumb outside its bounds does not dismiss it mid-drag.
 * - Exposes immediate `openNow`, `closeNow`, and `toggle` for keyboard and click actions.
 */
export function useHoverSubmenu(options: UseHoverSubmenuOptions = {}) {
  const graceMs = options.graceMs ?? HOVER_SUBMENU_CLOSE_GRACE_MS;
  const timers = options.timers ?? defaultTimers;
  const timersRef = useRef(timers);
  timersRef.current = timers;

  const [open, setOpen] = useState(false);
  const hoveredRef = useRef(false);
  const closeTimerRef = useRef<number | null>(null);
  const dragCleanupRef = useRef<(() => void) | null>(null);

  const cancelPendingClose = useCallback(() => {
    if (closeTimerRef.current !== null) {
      timersRef.current.clear(closeTimerRef.current);
      closeTimerRef.current = null;
    }
    if (dragCleanupRef.current !== null) {
      dragCleanupRef.current();
      dragCleanupRef.current = null;
    }
  }, []);

  const scheduleClose = useCallback(() => {
    if (closeTimerRef.current !== null) {
      timersRef.current.clear(closeTimerRef.current);
    }
    closeTimerRef.current = timersRef.current.set(() => {
      closeTimerRef.current = null;
      if (!hoveredRef.current) setOpen(false);
    }, graceMs);
  }, [graceMs]);

  const openNow = useCallback(() => {
    cancelPendingClose();
    setOpen(true);
  }, [cancelPendingClose]);

  const closeNow = useCallback(() => {
    hoveredRef.current = false;
    cancelPendingClose();
    setOpen(false);
  }, [cancelPendingClose]);

  const toggle = useCallback(() => {
    cancelPendingClose();
    setOpen((value) => !value);
  }, [cancelPendingClose]);

  const onMouseEnter = useCallback(() => {
    hoveredRef.current = true;
    cancelPendingClose();
    setOpen(true);
  }, [cancelPendingClose]);

  const onMouseLeave = useCallback(
    (event: Pick<MouseEvent, "buttons">) => {
      hoveredRef.current = false;
      cancelPendingClose();
      // Keep open while a mouse button is held (e.g. dragging a scrollbar thumb outside the popup).
      if (event.buttons !== 0) {
        const finishDrag = () => {
          if (dragCleanupRef.current !== null) {
            dragCleanupRef.current();
            dragCleanupRef.current = null;
          }
          if (!hoveredRef.current) scheduleClose();
        };
        window.addEventListener("pointerup", finishDrag, { capture: true, once: true });
        window.addEventListener("mouseup", finishDrag, { capture: true, once: true });
        window.addEventListener("blur", finishDrag, { once: true });
        dragCleanupRef.current = () => {
          window.removeEventListener("pointerup", finishDrag, true);
          window.removeEventListener("mouseup", finishDrag, true);
          window.removeEventListener("blur", finishDrag);
        };
        return;
      }
      scheduleClose();
    },
    [cancelPendingClose, scheduleClose],
  );

  useEffect(() => cancelPendingClose, [cancelPendingClose]);

  return {
    open,
    openNow,
    closeNow,
    toggle,
    onMouseEnter,
    onMouseLeave,
  };
}
