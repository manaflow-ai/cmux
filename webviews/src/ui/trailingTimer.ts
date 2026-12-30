/// A trailing timer: `push(ms)` runs `fire` once `ms` pass with no later push, as a clearTimeout and a
/// setTimeout per push do, but with one timer per quiet stretch. A push while the timer waits only moves
/// its deadline; when the timer comes early it waits out the rest. A fling up a long chat pushes a few of
/// these every frame (the scroll lead's reset, the idle place's write, the rail's rest), and the
/// clearTimeout and setTimeout pairs were seconds of a run's main thread (bench/transcript-scroll-up.bench.ts
/// FIXTURE=flat MODE=fling SPLIT=1: clearTimeout and setTimeout self time).
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

export type TrailingTimer = {
  push(ms: number): void;
  /// Drops the run waiting, if any; the timer that comes for it does nothing.
  cancel(): void;
  /// Drops the run waiting and its timer (an unmount).
  stop(): void;
  /// Whether a run waits.
  readonly pending: boolean;
};

export function trailingTimer(fire: () => void): TrailingTimer {
  let timer: ReturnType<typeof setTimeout> | undefined;
  let due: number | undefined;
  let armedFor = Number.POSITIVE_INFINITY;
  let unsubscribeVisibility: (() => void) | undefined;
  const clearTimer = () => {
    if (timer !== undefined) clearTimeout(timer);
    timer = undefined;
    armedFor = Number.POSITIVE_INFINITY;
  };
  const stopVisibility = () => {
    unsubscribeVisibility?.();
    unsubscribeVisibility = undefined;
  };
  const arm = (ms: number, now: number) => {
    if (due === undefined || isPageHidden()) return;
    const delay = Math.max(0, ms);
    armedFor = now + delay;
    // timeout: trailing debounce timer for scroll/UI quiet stretches
    timer = setTimeout(come, delay);
  };
  const come = () => {
    timer = undefined;
    armedFor = Number.POSITIVE_INFINITY;
    if (due === undefined) {
      stopVisibility();
      return;
    }
    const nowAt = Date.now();
    const left = due - nowAt;
    if (left > 0) return arm(left, nowAt);
    due = undefined;
    stopVisibility();
    fire();
  };
  const ensureVisibility = () => {
    if (unsubscribeVisibility !== undefined) return;
    unsubscribeVisibility = onPageVisibilityChange((hidden) => {
      if (due === undefined) {
        stopVisibility();
        return;
      }
      if (hidden) clearTimer();
      else {
        const nowAt = Date.now();
        arm(due - nowAt, nowAt);
      }
    });
  };
  return {
    push(ms) {
      const startNow = Date.now();
      due = startNow + ms;
      ensureVisibility();
      if (isPageHidden()) {
        clearTimer();
        return;
      }
      if (timer !== undefined && armedFor <= due) return;
      clearTimer();
      arm(ms, startNow);
    },
    cancel() {
      due = undefined;
      clearTimer();
      stopVisibility();
    },
    stop() {
      due = undefined;
      clearTimer();
      stopVisibility();
    },
    get pending() {
      return due !== undefined;
    },
  };
}
