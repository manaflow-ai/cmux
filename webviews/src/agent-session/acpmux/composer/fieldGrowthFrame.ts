import type { FieldGrowthDetail } from "./fieldGrowthEvent";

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
  // ResizeObserver callbacks run before paint. Cross the next frame first, then run the
  // post-frame task so WebKit cannot execute the work in the growth frame.
  const afterPaint = (done: () => void) => {
    requestAnimationFrame(() => setTimeout(done, 0));
  };
  const release = () => {
    if (stopped || !releaseScheduled) return;
    if (scheduled || running) {
      afterPaint(release);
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
        if (!releaseScheduled) {
          releaseScheduled = true;
          afterPaint(release);
        }
      }
    }
  };
  return {
    schedule(growth: Growth) {
      if (stopped) return;
      pending = growth;
      if (scheduled) return;
      scheduled = true;
      // ResizeObserver runs before paint. The transcript's room/render work belongs after that
      // paint, so a key's growth frame can show the composer's own motion without waiting on it.
      afterPaint(() => {
        if (stopped || !scheduled) return;
        flush();
      });
    },
    holdResize() {
      if (!scheduled && !releaseScheduled && !running) return false;
      dirty = true;
      return true;
    },
    stop() {
      stopped = true;
      scheduled = releaseScheduled = false;
      pending = undefined;
      dirty = false;
    },
  };
}
