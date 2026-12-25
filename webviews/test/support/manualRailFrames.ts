/// Install before copying the window methods to globalThis. Each draw runs exactly
/// the callbacks due for that frame. A callback can cancel another in the same
/// frame, and any newly requested callback waits for the next draw.
export function manualRailFrames(win: Pick<Window, "requestAnimationFrame" | "cancelAnimationFrame">) {
  const pending = new Map<number, FrameRequestCallback>();
  let next = 0;
  win.requestAnimationFrame = (callback) => {
    pending.set(++next, callback);
    return next;
  };
  win.cancelAnimationFrame = (id) => {
    pending.delete(id);
  };
  return (now: number) => {
    for (const id of [...pending.keys()]) {
      const callback = pending.get(id);
      pending.delete(id);
      callback?.(now);
    }
  };
}
