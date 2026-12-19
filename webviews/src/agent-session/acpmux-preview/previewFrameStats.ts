const SAMPLE_LIMIT = 60;
const PUBLISH_EVERY = 30;

/** Retain only the durations used in the rolling FPS mean. */
export function createPreviewFrameWindow() {
  const samples: number[] = [];
  let next = 0;
  return {
    add(duration: number) {
      samples[next] = duration;
      next = (next + 1) % SAMPLE_LIMIT;
    },
    get size() {
      return samples.length;
    },
    average() {
      return samples.reduce((sum, value) => sum + value, 0) / samples.length;
    },
  };
}

/** A preview measurement owns its latest frame and a fixed-size sample window. */
export function startPreviewFrameStats(
  publish: (fps: string) => void,
  requestFrame = (callback: FrameRequestCallback) => requestAnimationFrame(callback),
  cancelFrame = (id: number) => cancelAnimationFrame(id),
  startTime = performance.now(),
): () => void {
  const samples = createPreviewFrameWindow();
  let previous = startTime;
  let count = 0;
  let pending: number | null = null;
  let stopped = false;

  const tick: FrameRequestCallback = (now) => {
    pending = null;
    if (stopped) return;
    samples.add(now - previous);
    previous = now;
    if (count++ % PUBLISH_EVERY === 0) {
      const average = samples.average();
      publish(`${(1000 / average).toFixed(0)} FPS · ${average.toFixed(2)} ms`);
    }
    if (!stopped) pending = requestFrame(tick);
  };
  pending = requestFrame(tick);
  return () => {
    stopped = true;
    if (pending !== null) cancelFrame(pending);
    pending = null;
  };
}
