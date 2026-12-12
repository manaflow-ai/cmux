// The control plane's runtime seam. The core (control.ts, db.ts, http.ts, live.ts, features)
// uses only web-standard APIs plus the adapters here, so the same code runs as a long-lived
// Bun process and as a per-team object on an edge runtime that drops memory between events.

export type RuntimeName = "bun" | "edge";

export type EveryOpts = {
  /**
   * The tick is only needed while this returns true. A runtime that sleeps between events
   * (edge) arms no wake-up while every task's `when` is false, so an idle team costs nothing.
   * It must be cheap and synchronous, and must read state that survives a restart (memory
   * the core rebuilds from SQL, or SQL itself).
   */
  when?: () => boolean;
};

export interface Timers {
  /**
   * Run `fn` about every `ms` until the returned function is called. `fn` must be an
   * idempotent sweep over stored state ("pause what is idle", "delete what expired"): on a
   * runtime that drops memory it can run early, late, or right after a wake-up. This is the
   * only timer that survives such a drop; a raw setTimeout/setInterval is lost with memory
   * and, while pending, keeps an edge object from sleeping.
   */
  every(ms: number, fn: () => void | Promise<void>, opts?: EveryOpts): () => void;
}

export interface Runtime {
  readonly name: RuntimeName;
  readonly timers: Timers;
  /**
   * Keep the control plane in memory until `p` settles. For work that continues after the
   * request that started it has been answered (placing a thread, a background clone). A
   * no-op on a long-lived process.
   */
  waitUntil(p: Promise<unknown>): void;
}

/** Long-lived process: plain intervals, nothing to keep alive. */
export const processRuntime: Runtime = {
  name: "bun",
  timers: {
    every(ms, fn, opts) {
      // A sweep that throws (its database went away under it, a driver call failed) must not take the
      // process down with an uncaught error, and a tick already queued when the task is cancelled must
      // not run against a store that is closing.
      let live = true;
      let said = false;
      const failed = (e: unknown) => {
        if (said) return;
        said = true;
        console.error(`a periodic task failed (reported once): ${e instanceof Error ? e.message : String(e)}`);
      };
      const t = setInterval(() => {
        if (!live) return;
        try {
          if (opts?.when && !opts.when()) return;
          const r = fn();
          if (r) r.catch(failed);
        } catch (e) {
          failed(e);
        }
      }, ms);
      return () => {
        live = false;
        clearInterval(t);
      };
    },
  },
  waitUntil() {},
};
