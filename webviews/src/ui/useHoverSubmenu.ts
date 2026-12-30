import { useCallback, useEffect, useLayoutEffect, useRef, useState, type MouseEvent } from "react";
import { MOTION_MS } from "../motion/scale.generated";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/** Grace window before a hovered submenu closes after pointer leave (diagonal travel across the corner). */
export const HOVER_SUBMENU_CLOSE_GRACE_MS = MOTION_MS.standard;

export type HoverSubmenuTimers = {
  set: (callback: () => void, delayMs: number) => number;
  clear: (id: number) => void;
};

const defaultTimers: HoverSubmenuTimers = {
  // timeout: hover-submenu close grace delay; caller hibernates timer while hidden.
  set: (callback, delayMs) => window.setTimeout(callback, delayMs),
  clear: (id) => window.clearTimeout(id),
};

const NOOP = () => {};
const EMPTY_OPTIONS: UseHoverSubmenuOptions = {};
const CAPTURE_ONCE: AddEventListenerOptions = { capture: true, once: true };
const ONCE_ONLY: AddEventListenerOptions = { once: true };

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
export function useHoverSubmenu(options: UseHoverSubmenuOptions = EMPTY_OPTIONS) {
  const graceMs = options.graceMs ?? HOVER_SUBMENU_CLOSE_GRACE_MS;
  const timers = options.timers ?? defaultTimers;
  const timersRef = useRef(timers);
  useLayoutEffect(() => {
    timersRef.current = timers;
  }, [timers]);

  const [open, setOpen] = useState(false);
  const hoveredRef = useRef(false);
  const closeCleanupRef = useRef<(() => void) | null>(null);
  const dragCleanupRef = useRef<(() => void) | null>(null);

  const cancelPendingClose = useCallback(() => {
    if (closeCleanupRef.current !== null) {
      closeCleanupRef.current();
      closeCleanupRef.current = null;
    }
    if (dragCleanupRef.current !== null) {
      dragCleanupRef.current();
      dragCleanupRef.current = null;
    }
  }, []);

  const scheduleClose = useCallback(() => {
    if (closeCleanupRef.current !== null) {
      closeCleanupRef.current();
      closeCleanupRef.current = null;
    }
    const start = Date.now();
    const dueAt = start + graceMs;
    let timerId: number | null = null;
    let done = false;
    const clearTimer = () => {
      if (timerId !== null) {
        timersRef.current.clear(timerId);
        timerId = null;
      }
    };
    let unsubscribe: () => void = NOOP;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimer();
      unsubscribe();
      if (closeCleanupRef.current === cleanup) closeCleanupRef.current = null;
      if (!hoveredRef.current) setOpen(false);
    };
    const arm = (now: number) => {
      if (done || timerId !== null) return;
      const left = dueAt - now;
      if (left <= 0) {
        finish();
        return;
      }
      timerId = timersRef.current.set(() => {
        timerId = null;
        finish();
      }, left);
    };
    const cleanup = () => {
      done = true;
      clearTimer();
      unsubscribe();
    };
    closeCleanupRef.current = cleanup;
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) clearTimer();
      else arm(Date.now());
    });
    if (!isPageHidden()) arm(start);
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
        let attached = false;
        let unsubscribe: () => void = NOOP;
        const detachDrag = () => {
          if (!attached) return;
          attached = false;
          window.removeEventListener("pointerup", finishDrag, true);
          window.removeEventListener("mouseup", finishDrag, true);
          window.removeEventListener("blur", finishDrag);
        };
        const finishDrag = () => {
          if (dragCleanupRef.current !== null) {
            dragCleanupRef.current();
            dragCleanupRef.current = null;
          }
          if (!hoveredRef.current) scheduleClose();
        };
        const attachDrag = () => {
          if (attached) return;
          attached = true;
          window.addEventListener("pointerup", finishDrag, CAPTURE_ONCE);
          window.addEventListener("mouseup", finishDrag, CAPTURE_ONCE);
          window.addEventListener("blur", finishDrag, ONCE_ONLY);
        };
        unsubscribe = onPageVisibilityChange((hidden) => {
          if (hidden) detachDrag();
          else finishDrag();
        });
        dragCleanupRef.current = () => {
          detachDrag();
          unsubscribe();
        };
        if (!isPageHidden()) attachDrag();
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
