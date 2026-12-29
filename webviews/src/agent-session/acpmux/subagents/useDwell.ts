import { useEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// `value`, changing at most once per `dwellMs`: a change inside the dwell waits for its end, and
/// only the newest waiting value then shows, so a burst collapses to one change. Hibernates its
/// dwell timer while the page is hidden and flushes on visibility restore once the dwell elapsed.
export function useDwell<T>(value: T, dwellMs: number): T {
  const [shown, setShown] = useState(value);
  // The first value is held too: a part that mounts mid-burst (a new kind in the hat's header) shows
  // what it mounted with for a whole dwell before its first change.
  const [mountedAt] = useState(Date.now);
  const shownAt = useRef<number | undefined>(undefined);
  useEffect(() => {
    if (Object.is(value, shown)) return;
    const start = Date.now();
    const dueAt = (shownAt.current ?? mountedAt) + dwellMs;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const show = (at: number) => {
      timer = undefined;
      if (!active) return;
      active = false;
      shownAt.current = at;
      setShown(value);
    };
    if (dueAt <= start) {
      show(start);
      return;
    }
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        show(at);
        return;
      }
      // timeout: dwell timer collapsing rapid bursts; hibernates while hidden.
      timer = setTimeout(() => show(Date.now()), left);
    };
    const unsubscribe = onPageVisibilityChange((hidden) => {
      if (!active) return;
      if (hidden) clear();
      else arm(Date.now());
    });
    if (!isPageHidden()) arm(start);
    return () => {
      active = false;
      clear();
      unsubscribe();
    };
  }, [value, shown, dwellMs, mountedAt]);
  return shown;
}
