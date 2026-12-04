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

import { FrameGuard } from "../conversation/frameGuard";

/// How long after the offset last moved the guard keeps reading it each frame (VirtualTranscript.tsx
/// `SCROLL_GUARD_IDLE_MS`): a fling's frames and the pauses between a trackpad's flicks.
export const SCROLL_GUARD_IDLE_MS = 250;

type GuardClock = { now: () => number; frame: (run: () => void) => number; cancelFrame: (id: number) => void };

export class ListFrameGuard {
  private readonly guard: FrameGuard;
  /// The offset as the guard last read it: only a move starts the idle time again.
  private seen: number | undefined;

  /// Make it before the rows' ResizeObserver: observers report in the order they were made, and the
  /// guard's read comes before a row's size report in the same frame, which places the rows from the
  /// offset last handled (frameGuard.ts `makeObserver`).
  /// `read`: the offset may have moved; it handles the move as a scroll event would.
  constructor(clock: GuardClock, node: () => HTMLElement | null, read: (node: HTMLElement) => void) {
    this.guard = new FrameGuard({
      read: () => {
        const scroller = node();
        if (!scroller) return;
        if (scroller.scrollTop !== this.seen) this.guard.moved();
        read(scroller);
        // What the read left, also an offset it wrote: that write is no move.
        this.seen = scroller.scrollTop;
      },
      node,
      idleMs: SCROLL_GUARD_IDLE_MS,
      now: clock.now,
      requestFrame: clock.frame,
      cancelFrame: clock.cancelFrame,
      observer: (callback) => (typeof ResizeObserver === "function" ? new ResizeObserver(callback) : undefined),
    });
  }

  /// A scroll or an input that may move the offset: it is read this frame and each frame until it is still.
  arm() {
    this.guard.arm();
  }

  /// The scroller went: no frame is asked for after this.
  stop() {
    this.guard.stop();
    this.seen = undefined;
  }
}
