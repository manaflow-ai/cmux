/**
 * A new chat's typed text on its way to the host (`chat.unsentDraft`), which keeps it with the tab across a
 * relaunch. It goes at most every `intervalMs` while the person types (leading and trailing edge: the first
 * change goes at once, and the last text always goes), and at once on `flush()` (blur, the page hidden, a
 * send). Before, a 300 ms debounce held every change until typing paused, so a crash lost all text typed
 * since the last pause.
 *
 * Seed guard: "" never goes before a non-empty text went. A relaunched chat starts with "" and its kept
 * draft comes later in the handshake; "" sent first would remove that draft from the host's file.
 */
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export interface UnsentDraftThrottle {
  /** The composer's text changed. */
  push(text: string): void;
  /** Sends the waiting text now, if any. */
  flush(): void;
  /** Sends the waiting text now and resolves once the host answered the last send (a quit waits on it).
   * A send the host refused resolves too: the text stays in the page, and a quit cannot retry it. */
  settle(): Promise<void>;
  /** Stops the timer (a waiting text is not sent: call `flush()` first to keep it). */
  dispose(): void;
}

export interface UnsentDraftThrottleOptions {
  send(text: string): unknown;
  intervalMs?: number;
  now?: () => number;
  setTimer?: (run: () => void, ms: number) => unknown;
  clearTimer?: (timer: unknown) => void;
}

export function createUnsentDraftThrottle(options: UnsentDraftThrottleOptions): UnsentDraftThrottle {
  const interval = options.intervalMs ?? 300;
  const now = options.now ?? (() => Date.now());
  const useVisibleDefault = options.setTimer === undefined && options.clearTimer === undefined;
  const setTimer =
    options.setTimer ??
    ((run: () => void, ms: number) => {
      if (!useVisibleDefault) {
        // timeout: caller provided clearTimer override, use raw timeout handle.
        return setTimeout(run, ms);
      }
      const start = Date.now();
      let done = false;
      let handle: ReturnType<typeof setTimeout> | undefined;
      let unsubscribe = () => {};
      const cancel = () => {
        done = true;
        unsubscribe();
        if (handle !== undefined) {
          clearTimeout(handle);
          handle = undefined;
        }
      };
      const finish = () => {
        if (done) return;
        cancel();
        run();
      };
      const arm = (wallNow = Date.now(), initial = false) => {
        if (done || handle !== undefined || isPageHidden()) return;
        const remaining = Math.max(0, ms - Math.max(0, wallNow - start));
        if (remaining === 0 && !initial) {
          finish();
          return;
        }
        // timeout: trailing unsent draft flush while visible (hibernates while hidden).
        handle = setTimeout(() => {
          handle = undefined;
          if (!done && !isPageHidden()) finish();
        }, remaining);
      };
      arm(start, true);
      if (!done) {
        unsubscribe = onPageVisibilityChange((hidden) => {
          if (hidden) {
            if (handle !== undefined) {
              clearTimeout(handle);
              handle = undefined;
            }
            return;
          }
          arm();
        });
      }
      return cancel;
    });
  const clearTimer =
    options.clearTimer ??
    ((handle: unknown) => {
      if (useVisibleDefault) (handle as () => void)();
      else clearTimeout(handle as ReturnType<typeof setTimeout>);
    });
  let lastSent: string | undefined;
  let lastSentAt = -Infinity;
  let pending: string | undefined;
  let timer: unknown;
  let sentNonEmpty = false;
  let lastDelivery: Promise<unknown> = Promise.resolve();

  const deliver = (text: string) => {
    lastSent = text;
    lastSentAt = now();
    if (text) sentNonEmpty = true;
    lastDelivery = Promise.resolve(options.send(text)).catch(() => undefined);
  };
  const stopTimer = () => {
    if (timer !== undefined) clearTimer(timer);
    timer = undefined;
  };
  const sendPending = () => {
    stopTimer();
    const text = pending;
    pending = undefined;
    if (text !== undefined && text !== lastSent) deliver(text);
  };
  return {
    push(text) {
      if (!text && !sentNonEmpty) return; // the seed guard
      if (text === lastSent && pending === undefined) return;
      pending = text;
      const wait = lastSentAt + interval - now();
      if (wait <= 0) return sendPending();
      if (timer === undefined) timer = setTimer(sendPending, wait);
    },
    flush: sendPending,
    settle() {
      sendPending();
      return lastDelivery.then(() => undefined);
    },
    dispose: stopTimer,
  };
}
