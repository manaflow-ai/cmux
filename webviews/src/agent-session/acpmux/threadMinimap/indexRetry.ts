// RFD 0199 §5: a rail card open on a pending tick keeps asking for the prompt index with capped backoff until the
// index names the tick or the card closes. Before, the client read the index at most PROMPT_INDEX_TRIES (3) times
// on its own and the card asked once per open, so an index that failed three times (a reconnect, a peer's read
// deadline) left the card blank until the pointer left and came back.

import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// The first retry's wait, doubled each failure up to `capMs`.
export const INDEX_RETRY = { firstMs: 250, capMs: 8_000 } as const;

/// The wait before retry ATTEMPT (0 for the first). Jittered down by up to a fifth, so cards in many panes do not
/// retry in step; never above the cap.
export function indexRetryDelay(attempt: number, random: () => number = Math.random): number {
  const base = Math.min(INDEX_RETRY.capMs, INDEX_RETRY.firstMs * 2 ** Math.max(0, Math.min(attempt, 30)));
  return Math.round(base * (1 - 0.2 * Math.min(1, Math.max(0, random()))));
}

type Timers = {
  setTimeout: (run: () => void, ms: number) => unknown;
  clearTimeout: (handle: unknown) => void;
};

/// Asks ASK now and again after each answer that did not name the prompts, waiting `indexRetryDelay` between,
/// until one names them (true) or the returned stop runs (the card closed, the tick was named by a page, another
/// chat). ASK returning undefined (no index to ask) ends it. One ask in flight at a time; an answer after stop is
/// ignored.
export function retryIndexWhileOpen(
  ask: () => Promise<boolean> | undefined,
  {
    timers = globalThis as unknown as Timers,
    random = Math.random,
    onDelay,
  }: {
    timers?: Timers;
    random?: () => number;
    onDelay?: (ms: number) => void;
  } = {},
): () => void {
  let stopped = false;
  let paused = false;
  let timer: unknown;
  let attempt = 0;
  let stopVisibility: (() => void) | undefined;
  const clearTimer = () => {
    if (timer !== undefined) {
      timers.clearTimeout(timer);
      timer = undefined;
    }
  };
  const stop = () => {
    stopped = true;
    paused = false;
    clearTimer();
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const run = () => {
    timer = undefined;
    if (stopped) return;
    const read = ask();
    if (!read) {
      stop();
      return;
    }
    read.then(
      (named) => next(named),
      () => next(false),
    );
  };
  const next = (named: boolean) => {
    if (stopped) return;
    if (named) {
      stop();
      return;
    }
    if (isPageHidden()) {
      clearTimer();
      paused = true;
      return;
    }
    paused = false;
    const ms = indexRetryDelay(attempt++, random);
    onDelay?.(ms);
    timer = timers.setTimeout(run, ms);
  };
  stopVisibility = onPageVisibilityChange((hidden) => {
    if (stopped) return;
    if (hidden) {
      if (timer !== undefined) {
        clearTimer();
        paused = true;
      }
      return;
    }
    if (paused) {
      paused = false;
      run();
    }
  });
  if (isPageHidden()) paused = true;
  else run();
  return stop;
}
