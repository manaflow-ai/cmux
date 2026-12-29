import { useEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// `value`, changing at most once per `dwellMs`: a change inside the dwell waits for its end, and
/// only the newest waiting value then shows, so a burst collapses to one change.
export function useDwell<T>(value: T, dwellMs: number): T {
  const [shown, setShown] = useState(value);
  // The first value is held too: a part that mounts mid-burst (a new kind in the hat's header) shows
  // what it mounted with for a whole dwell before its first change.
  const [mountedAt] = useState(Date.now);
  const shownAt = useRef<number | undefined>(undefined);
  useEffect(() => {
    if (Object.is(value, shown)) return;
    const now = Date.now();
    const dueAt = (shownAt.current ?? mountedAt) + dwellMs;
    const show = () => {
      shownAt.current = Date.now();
      setShown(value);
    };
    if (dueAt - now <= 0) {
      show();
      return;
    }
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe = () => {};
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      show();
    };
    const arm = (at = Date.now()) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, dueAt - at);
      if (remaining === 0) {
        finish();
        return;
      }
      // timeout: coalesce rapid subagent state transitions within dwell window (hibernates while hidden)
      timer = setTimeout(finish, remaining);
    };
    arm(now);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
    return () => {
      done = true;
      unsubscribe();
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [value, shown, dwellMs, mountedAt]);
  return shown;
}
