import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";

export interface VisibleFrameLoop {
  start(step: () => boolean): void;
  stop(): void;
}

/**
 * Runs a per-frame callback while the document is visible and `step()` returns true.
 * Skips hidden starts and cancels any active frame immediately on visibility hide
 * (attaching an active-loop-lifetime visibility listener with zero idle listeners).
 */
export function createVisibleFrameLoop(getDoc: () => Document | undefined): VisibleFrameLoop {
  let frame = 0;
  let stopVisibility: (() => void) | undefined;

  const stop = () => {
    if (frame !== 0) {
      cancelAnimationFrame(frame);
      frame = 0;
    }
    stopVisibility?.();
    stopVisibility = undefined;
  };

  const start = (step: () => boolean) => {
    const doc = getDoc();
    if (isPageHidden(doc)) {
      stop();
      return;
    }
    if (frame !== 0) return;
    if (!stopVisibility && doc && typeof doc.addEventListener === "function") {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) stop();
      }, doc);
    }
    const tick = () => {
      frame = 0;
      if (isPageHidden(getDoc())) {
        stop();
        return;
      }
      if (step()) {
        frame = requestAnimationFrame(tick);
      } else {
        stop();
      }
    };
    frame = requestAnimationFrame(tick);
  };

  return { start, stop };
}

export interface DeferredVisibleFrame {
  schedule(run: () => void): void;
  cancel(): void;
}

/**
 * Schedules a one-shot animation-frame callback that defers while the document is hidden
 * and re-arms once visible, cancelling cleanly on re-schedule or unmount.
 */
export function createDeferredVisibleFrame(getDoc: () => Document | undefined): DeferredVisibleFrame {
  let frame = 0;
  let stopVisibility: (() => void) | undefined;
  let pendingRun: (() => void) | undefined;

  const cancel = () => {
    pendingRun = undefined;
    if (frame !== 0) {
      cancelAnimationFrame(frame);
      frame = 0;
    }
    stopVisibility?.();
    stopVisibility = undefined;
  };

  const arm = () => {
    if (!pendingRun) return;
    const doc = getDoc();
    if (!stopVisibility && doc && typeof doc.addEventListener === "function") {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (frame !== 0) {
            cancelAnimationFrame(frame);
            frame = 0;
          }
        } else if (pendingRun && frame === 0) {
          arm();
        }
      }, doc);
    }
    if (isPageHidden(doc)) {
      if (frame !== 0) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
      return;
    }
    if (frame !== 0) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      if (isPageHidden(getDoc())) {
        arm();
        return;
      }
      const run = pendingRun;
      cancel();
      run?.();
    });
  };

  const schedule = (run: () => void) => {
    cancel();
    pendingRun = run;
    arm();
  };

  return { schedule, cancel };
}
