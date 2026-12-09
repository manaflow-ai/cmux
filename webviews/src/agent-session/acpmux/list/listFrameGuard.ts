// The anchored list's frame guard: the shipped list's rule (conversation/frameGuard.ts says how it
// runs, VirtualTranscript.tsx `armFrameGuard` and `guardOffset` run it there). While the reader
// scrolls, the scroller's offset is read once more after every frame callback and before the frame
// paints, and an offset that moved is handled as its scroll event would be, in the frame that paints it.
//
// A scroll event comes at the start of the frame after its offset was written. An offset a frame
// callback wrote (a fling's or a drag's step, a wheel's default applied there) was painted with the
// rows of the offset before it: a far step painted a view with no row, and a step into the room above
// the loaded rows (listOlderRoom.ts) was given back only after that room was painted empty.
//
// The engine (listEngine.ts) arms the guard at each scroll event and each input of the reader's, and
// its `read` does what a scroll event does. The guard reads until the offset has stood still
// `SCROLL_GUARD_IDLE_MS`.
//
// The read's hook is the engine's own ResizeObserver, the one that reports the rows: each frame the
// guard observes one element anew (`GuardWatch.target`, the shell's spacer) and the engine hands that
// element's report here (`reported`), before it looks at the rows' reports. Not an observer of the
// guard's own: observers report in an order that is the browser's (Chromium: as made; WebKit: as each
// first observed), and where the rows' report came first, its pass read the reader's step and left
// the render to the next frame, so a fling of five viewports a frame painted four frames in five
// with no row (transcript-fling.test.ts in WebKit). The watched element is not the scroller: an
// element observed anew reports only a box that is not empty, so a scroller that went hidden while
// the guard ran would never say so.

import { FrameGuard } from "../conversation/frameGuard";

/// How long after the offset last moved the guard keeps reading it each frame (VirtualTranscript.tsx
/// `SCROLL_GUARD_IDLE_MS`): a fling's frames and the pauses between a trackpad's flicks.
export const SCROLL_GUARD_IDLE_MS = 250;

type GuardClock = { now: () => number; frame: (run: () => void) => number; cancelFrame: (id: number) => void };

/// The engine's observer and the element the guard observes anew each frame.
export type GuardWatch = {
  observer: { observe(node: Element): void; unobserve(node: Element): void };
  target: () => Element | null;
};

export class ListFrameGuard {
  private readonly guard: FrameGuard;
  /// The offset as the guard last read it: only a move starts the idle time again.
  private seen: number | undefined;
  /// The guard's read, run when the watched element reports (`reported`).
  private report: (() => void) | undefined;
  /// The element observed for the next report.
  private watched: Element | undefined;

  /// `read`: the offset may have moved; it handles the move as a scroll event would.
  /// `watch`: undefined where the page has no ResizeObserver (tests): the read then runs in the
  /// guard's frame callback.
  constructor(
    clock: GuardClock,
    node: () => HTMLElement | null,
    read: (node: HTMLElement) => void,
    private readonly watch?: GuardWatch,
    /// Whether the guard reads on though the offset stands still (a step from here would show no row).
    /// Asked at each of the guard's frames, not at its reads: a frame longer than the idle time
    /// (a page of history that lands) would end the guard between two reads.
    keep?: () => boolean,
  ) {
    this.guard = new FrameGuard({
      read: () => {
        const scroller = node();
        if (!scroller) return;
        if (scroller.scrollTop !== this.seen) this.guard.moved();
        read(scroller);
        // What the read left, also an offset it wrote: that write is no move.
        this.seen = scroller.scrollTop;
      },
      node: () => (watch ? watch.target() : node()),
      idleMs: SCROLL_GUARD_IDLE_MS,
      keep,
      now: clock.now,
      requestFrame: clock.frame,
      cancelFrame: clock.cancelFrame,
      observer: (callback) => {
        if (!watch) return undefined;
        this.report = callback;
        return {
          observe: (target) => {
            // Another element than the last (the shell drew its spacer anew): the last one is let go.
            if (this.watched !== target) this.unwatch();
            this.watched = target;
            watch.observer.observe(target);
          },
          unobserve: (target) => watch.observer.unobserve(target),
          disconnect: () => this.unwatch(),
        };
      },
    });
  }

  /// A scroll or an input that may move the offset: it is read this frame and each frame until it is still.
  arm() {
    this.guard.arm();
  }

  /// Whether `target` is the element the guard observes: its report is the guard's, not a row's.
  watches(target: Element): boolean {
    return target === this.watched;
  }

  /// The watched element reported: the frame's callbacks are over, and the offset is read.
  reported() {
    this.report?.();
  }

  /// The scroller went: no frame is asked for after this.
  stop() {
    this.guard.stop();
    this.unwatch();
    this.seen = undefined;
  }

  private unwatch() {
    if (this.watched) this.watch?.observer.unobserve(this.watched);
    this.watched = undefined;
  }
}
