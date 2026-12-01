/// A ResizeObserver for jsdom, which has none, that runs as the browser's does. `observe` reports the
/// target's first size once: the spec's initial observation, which the browser delivers in the layout
/// pass before the frame paints, and here in the next microtask (inside the test's `act`). After that
/// the test reports a size change itself through `observers` (a redrawn row).
///
/// A stub that only ever fires when the test calls it never measures a row the code leaves to its
/// observer. Since #54659, VirtualTranscript leaves rows mounted during a fling (a scroll that outruns
/// the warm rows) to their observer rather than reading them in the commit. With the old stub, the
/// first scroll in transcript-long-chat-updates left those rows at their estimates.
///
/// The initial entry carries the target's box (from its getBoundingClientRect, which the test stubs) as
/// `contentRect` and `borderBoxSize`, the shape every observer in the transcript reads.
function entryFor(target: Element) {
  const rect = target.getBoundingClientRect();
  return {
    target,
    contentRect: rect,
    borderBoxSize: [{ inlineSize: rect.width, blockSize: rect.height }],
  };
}

export function resizeObservers() {
  const observers = new Map<Element, (entries: { target: Element }[]) => void>();
  class ResizeObserver {
    constructor(private readonly callback: (entries: { target: Element }[]) => void) {}
    observe(target: Element) {
      observers.set(target, this.callback);
      queueMicrotask(() => {
        if (observers.get(target) === this.callback) this.callback([entryFor(target)]);
      });
    }
    unobserve(target: Element) {
      observers.delete(target);
    }
    disconnect() {
      for (const [target, callback] of observers) if (callback === this.callback) observers.delete(target);
    }
  }
  return { ResizeObserver, observers };
}
