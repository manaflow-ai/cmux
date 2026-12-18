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
  let scheduleToken = 0;
  let releaseToken = 0;
  // ResizeObserver callbacks run before paint. Cross the next frame and then a task so transcript
  // work cannot execute before that frame paints. WebKit's zero-delay timers can miss several
  // frames under load, so use a posted task there. Chromium uses the browser's prioritized task
  // queue when available, which keeps a growth render from waiting behind unrelated work.
  const userAgent = typeof navigator === "undefined" ? "" : navigator.userAgent;
  const webKit = /AppleWebKit/.test(userAgent) && !/(Chrome|Chromium|CriOS|Edg)/.test(userAgent);
  const afterPaintTask = (done: () => void) => {
    if (!webKit) {
      const scheduler = (
        globalThis as { scheduler?: { postTask?: (task: () => void, options: { priority: string }) => unknown } }
      ).scheduler;
      if (typeof scheduler?.postTask === "function") {
        void scheduler.postTask(done, { priority: "user-blocking" });
      } else {
        setTimeout(done, 0);
      }
      return;
    }
    if (typeof MessageChannel === "undefined") {
      setTimeout(done, 0);
      return;
    }
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      done();
    };
    channel.port2.postMessage(0);
  };
  const afterPaint = (done: () => void) => {
    requestAnimationFrame(() => {
      // WebKit may run a posted-message task before the paint that follows the rAF which
      // scheduled it. Give that engine one more display callback so transcript layout cannot
      // feed back into the same ResizeObserver delivery.
      if (webKit) requestAnimationFrame(() => afterPaintTask(done));
      else afterPaintTask(done);
    });
  };
  const flush = () => {
    scheduled = false;
    const growth = pending;
    pending = undefined;
    if (stopped) return;
    // The growth started its rise in its own task (`drop`): only a resize held meanwhile is left.
    if (!growth) {
      if (!dirty) return;
      dirty = false;
      resized();
      return;
    }
    running = true;
    try {
      run(growth);
    } finally {
      running = false;
      if (!stopped) {
        releaseScheduled = true;
        const token = ++releaseToken;
        afterPaint(() => {
          if (stopped || !releaseScheduled || token !== releaseToken) return;
          releaseScheduled = false;
          if (!dirty) return;
          dirty = false;
          resized();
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
      if (releaseScheduled) {
        releaseScheduled = false;
        releaseToken += 1;
      }
      const token = ++scheduleToken;
      // ResizeObserver runs before paint. The transcript's room/render work belongs after that
      // paint, so a key's growth frame can show the composer's own motion without waiting on it.
      afterPaint(() => {
        if (stopped || !scheduled || token !== scheduleToken) return;
        flush();
      });
    },
    /// Transcript work waits for the next frame or runs: a new growth joins it, in order.
    busy() {
      return !stopped && ((scheduled && pending !== undefined) || running);
    },
    /// The growth that waits for the frame: the latest of a key's growths heard in one task.
    waiting() {
      return stopped ? undefined : pending;
    },
    /// The growth that waits is done without the frame: its rise started in the key's own task.
    /// The frame still comes, so a resize held meanwhile replays there.
    drop(growth: Growth) {
      if (pending === growth) pending = undefined;
    },
    holdResize() {
      if (!scheduled && !releaseScheduled && !running) return false;
      dirty = true;
      return true;
    },
    stop() {
      stopped = true;
      scheduleToken += 1;
      releaseToken += 1;
      scheduled = releaseScheduled = false;
      pending = undefined;
      dirty = false;
    },
  };
}
