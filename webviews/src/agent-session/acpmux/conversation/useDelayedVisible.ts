import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// How long a wait runs before its spinner shows (Leo, 2026-11-25, "just go": a spinner only on a
/// real wait). Shorter waits finish before anything draws, so nothing flickers.
export const SPINNER_DELAY_MS = 300;

/// True once `delayMs` has passed since mount; at once when `delayMs` is 0. Hibernates its delay
/// timer while the page is hidden so parked tabs do not wake just to reveal an unseen spinner.
export function useDelayedVisible(delayMs: number = SPINNER_DELAY_MS): boolean {
  const [visible, setVisible] = useState(delayMs <= 0);
  useEffect(() => {
    if (delayMs <= 0) {
      setVisible(true);
      return;
    }
    setVisible(false);
    const start = Date.now();
    const dueAt = start + delayMs;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const reveal = () => {
      timer = undefined;
      if (!active) return;
      stop();
      setVisible(true);
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        reveal();
        return;
      }
      // timeout: spinner reveal delay; hibernates while hidden.
      timer = setTimeout(reveal, left);
    };
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [delayMs]);
  return visible;
}
