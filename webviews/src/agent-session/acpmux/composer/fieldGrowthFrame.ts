import type { FieldGrowthDetail } from "./fieldGrowthEvent";
import { afterFrame } from "../perf";

type Growth = { target: HTMLElement; detail: FieldGrowthDetail };

/// All transcript lists leave the field's observer frame free of transcript work. A resize heard
/// while that work waits or runs is replayed next frame, so a one-off tray or ask resize is not lost.
export function deferFieldGrowth(run: (growth: Growth) => void, resized: () => void) {
  let pending: Growth | undefined;
  let scheduled = false;
  let releaseScheduled = false;
  let running = false;
  let dirty = false;
  let stopped = false;
  let scheduleGeneration = 0;
  let releaseGeneration = 0;
  // ResizeObserver callbacks run before paint. Cross the next frame first, then run the
  // post-frame task so WebKit's MessageChannel fallback cannot execute in the growth frame.
  const afterPaint = (done: () => void) => {
    requestAnimationFrame(() => afterFrame(done));
  };
  const release = () => {
    if (stopped || !releaseScheduled) return;
    if (scheduled || running) {
      const nextReleaseGeneration = ++releaseGeneration;
      afterPaint(() => {
        if (stopped || !releaseScheduled || nextReleaseGeneration !== releaseGeneration) return;
        release();
      });
      return;
    }
    releaseScheduled = false;
    if (!dirty) return;
    dirty = false;
    resized();
  };
  const flush = () => {
    scheduled = false;
    const growth = pending;
    pending = undefined;
    if (!growth || stopped) return;
    running = true;
    try {
      run(growth);
    } finally {
      running = false;
      if (!stopped) {
        releaseScheduled = true;
        const nextReleaseGeneration = ++releaseGeneration;
        afterPaint(() => {
          if (stopped || !releaseScheduled || nextReleaseGeneration !== releaseGeneration) return;
          release();
        });
      }
    }
  };
  return {
    schedule(growth: Growth) {
      if (stopped) return;
      pending = growth;
      if (scheduled) return;
      scheduled = true;
      const nextScheduleGeneration = ++scheduleGeneration;
      // ResizeObserver runs before paint. The transcript's room/render work belongs after that
      // paint, so a key's growth frame can show the composer's own motion without waiting on it.
      afterPaint(() => {
        if (stopped || !scheduled || nextScheduleGeneration !== scheduleGeneration) return;
        flush();
      });
    },
    holdResize(ownsResize = true) {
      if (!ownsResize) return false;
      if (!scheduled && !releaseScheduled && !running) return false;
      dirty = true;
      return true;
    },
    stop() {
      stopped = true;
      scheduleGeneration += 1;
      releaseGeneration += 1;
      scheduled = releaseScheduled = false;
      pending = undefined;
      dirty = false;
    },
  };
}
