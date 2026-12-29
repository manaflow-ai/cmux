import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

type PendingWait = {
  timer: ReturnType<typeof setTimeout> | undefined;
  dueAt: number;
  stopVisibility: () => void;
  resolve: (ready: boolean) => void;
};

/** One cancellable backoff, owned by the selected direct client. Hibernates while hidden. */
export class OlderPageDelay {
  private pending?: PendingWait;

  wait(ms: number): Promise<boolean> {
    this.cancel();
    return new Promise((resolve) => {
      const nowAt = Date.now();
      const entry: PendingWait = {
        timer: undefined,
        dueAt: nowAt + ms,
        stopVisibility: () => {},
        resolve,
      };
      this.pending = entry;

      const finish = () => {
        if (this.pending !== entry) return;
        this.pending = undefined;
        entry.stopVisibility();
        if (entry.timer !== undefined) {
          clearTimeout(entry.timer);
          entry.timer = undefined;
        }
        entry.resolve(true);
      };

      const arm = (delay: number) => {
        if (this.pending !== entry || entry.timer !== undefined) return;
        // timeout: bounded older-history page fetch backoff while page is visible
        entry.timer = setTimeout(() => {
          entry.timer = undefined;
          if (this.pending !== entry || isPageHidden()) return;
          const remaining = entry.dueAt - Date.now();
          if (remaining > 0) {
            arm(remaining);
            return;
          }
          finish();
        }, delay);
      };

      entry.stopVisibility = onPageVisibilityChange((hidden) => {
        if (this.pending !== entry) return;
        if (hidden) {
          if (entry.timer !== undefined) {
            clearTimeout(entry.timer);
            entry.timer = undefined;
          }
          return;
        }
        const remaining = entry.dueAt - Date.now();
        if (remaining > 0) arm(remaining);
        else finish();
      });

      if (!isPageHidden()) arm(ms);
    });
  }

  // Selection reset/close cancels the timer AND releases its waiter. A late timer never asks
  // for the old session, and callers waiting on loadOlder do not remain pending indefinitely.
  cancel(): void {
    const pending = this.pending;
    this.pending = undefined;
    if (!pending) return;
    pending.stopVisibility();
    if (pending.timer !== undefined) clearTimeout(pending.timer);
    pending.resolve(false);
  }
}
