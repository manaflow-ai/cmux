type FrameSamples = { frames: number[]; work: number[]; longTasks: number[] };
type SamplingWindow = {
  __longTasks: number[];
  __finishFrameWindow?: () => FrameSamples;
};

// Playwright serializes this function for the page, so its runtime dependencies are browser globals.
export function startFrameWindow() {
  const w = window as unknown as SamplingWindow;
  const frames: number[] = [];
  const work: number[] = [];
  w.__longTasks.length = 0;

  const step = (time: number) => {
    frames.push(time);
    const start = performance.now();
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      work.push(performance.now() - start);
    };
    channel.port2.postMessage(0);
    frame = requestAnimationFrame(step);
  };
  let frame = requestAnimationFrame(step);

  w.__finishFrameWindow = () => {
    cancelAnimationFrame(frame);
    // A queued message can still finish. It owns this window's array, and this snapshot stays fixed.
    return { frames, work: [...work], longTasks: [...w.__longTasks] };
  };
}

export function stopFrameWindow(): FrameSamples {
  const w = window as unknown as SamplingWindow;
  const finish = w.__finishFrameWindow;
  if (!finish) throw new Error("No frame window to stop");
  delete w.__finishFrameWindow;
  return finish();
}
