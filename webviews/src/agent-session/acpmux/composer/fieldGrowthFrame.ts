import type { FieldGrowthDetail } from "./fieldGrowthEvent";

type Growth = { target: HTMLElement; detail: FieldGrowthDetail };

/// All transcript lists leave the field's observer frame free of transcript work. A resize heard
/// while that work waits or runs is replayed next frame, so a one-off tray or ask resize is not lost.
export function deferFieldGrowth(run: (growth: Growth) => void, resized: () => void) {
  let pending: Growth | undefined;
  let frame = 0;
  let release = 0;
  let running = false;
  let dirty = false;
  let stopped = false;
  const flush = () => {
    frame = 0;
    const growth = pending;
    pending = undefined;
    if (!growth || stopped) return;
    running = true;
    try {
      run(growth);
    } finally {
      running = false;
      if (release) cancelAnimationFrame(release);
      if (!stopped)
        release = requestAnimationFrame(() => {
          release = 0;
          if (!dirty) return;
          dirty = false;
          resized();
        });
    }
  };
  return {
    schedule(growth: Growth) {
      if (stopped) return;
      pending = growth;
      if (!frame) frame = requestAnimationFrame(flush);
    },
    holdResize() {
      if (!frame && !release && !running) return false;
      dirty = true;
      return true;
    },
    stop() {
      stopped = true;
      if (frame) cancelAnimationFrame(frame);
      if (release) cancelAnimationFrame(release);
      frame = release = 0;
      pending = undefined;
      dirty = false;
    },
  };
}
