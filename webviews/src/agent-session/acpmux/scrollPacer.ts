import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/** The latest transcript scroll state waiting for the next display frame. */
export type ScrollFrame = { top: number; atLatest: boolean };

/** Resolve a stale queued frame against live scroll position and current reader intent. */
export function authoritativeScrollIntent({
  top,
  scrollHeight,
  clientHeight,
  following,
  jumping,
  deadband,
}: {
  top: number;
  scrollHeight: number;
  clientHeight: number;
  following: boolean;
  jumping: boolean;
  deadband: number;
}): boolean {
  return jumping || (following && top >= scrollHeight - clientHeight - deadband);
}

type RequestFrame = (callback: FrameRequestCallback) => number;
type CancelFrame = (handle: number) => void;

/**
 * Coalesces transcript scroll updates so one display frame commits the latest offset.
 * `flush` commits a motion write before its current frame paints and cancels queued work.
 * `cancel` is called when the transcript unmounts or placement takes over.
 */
export function createScrollPacer(
  commit: (frame: ScrollFrame) => void,
  requestFrame: RequestFrame = (callback) => requestAnimationFrame(callback),
  cancelFrame: CancelFrame = (handle) => cancelAnimationFrame(handle),
) {
  let pending: ScrollFrame | undefined;
  let handle: number | undefined;
  let unsubscribe: (() => void) | undefined;
  // A motion callback has already committed this position before paint. Its later native
  // scroll event needs no second commit, unless the offset or follow intent changed.
  let immediate: ScrollFrame | undefined;
  const stopVisibility = () => {
    unsubscribe?.();
    unsubscribe = undefined;
  };
  const cancelFrameOnly = () => {
    if (handle !== undefined) cancelFrame(handle);
    handle = undefined;
  };
  const cancelPending = () => {
    pending = undefined;
    cancelFrameOnly();
    stopVisibility();
  };
  const arm = () => {
    if (pending === undefined || handle !== undefined || isPageHidden()) return;
    handle = requestFrame(() => {
      handle = undefined;
      const next = pending;
      pending = undefined;
      stopVisibility();
      if (next) commit(next);
    });
  };
  const ensureVisibility = () => {
    if (unsubscribe !== undefined) return;
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) cancelFrameOnly();
      else arm();
    });
  };

  return {
    enqueue(frame: ScrollFrame) {
      if (immediate?.top === frame.top && immediate.atLatest === frame.atLatest) return;
      immediate = undefined;
      pending = frame;
      ensureVisibility();
      arm();
    },
    flush(frame: ScrollFrame) {
      cancelPending();
      if (immediate?.top === frame.top && immediate.atLatest === frame.atLatest) return;
      immediate = frame;
      commit(frame);
    },
    cancel() {
      cancelPending();
      immediate = undefined;
    },
  };
}
