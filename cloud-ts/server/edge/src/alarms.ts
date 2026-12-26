import type { EveryOpts, Runtime, Timers } from "../../control/src/runtime.ts";
import type { DurableObjectStorage } from "./cf.ts";

type Task = { ms: number; fn: () => void | Promise<void>; when?: () => boolean; lastRun: number; since: number };

const KEEPALIVE_MS = 20_000;

/**
 * The edge runtime: periodic sweeps on the object's single alarm, and a keep-alive for work
 * that outlives its request.
 *
 * Tasks live in memory and are registered again each time the object is built (the core and
 * the features call `every` in their constructors / init). Only the alarm time is stored by
 * the platform. So after a wake-up a task has no "last run"; it then runs on the first alarm,
 * possibly early, which is fine for an idempotent sweep. While no task's `when` holds, no
 * alarm is armed and the object sleeps for free; `poke()` after each event arms it again as
 * soon as one holds.
 */
export class EdgeRuntime implements Runtime {
  readonly name = "edge" as const;
  private tasks = new Set<Task>();
  private armed: number | null | undefined; // undefined: not read from storage yet
  private chain: Promise<void> = Promise.resolve();
  private pending = 0;
  private keepTimer: ReturnType<typeof setInterval> | null = null;
  alarmsRun = 0;

  constructor(private readonly storage: DurableObjectStorage) {
    // The keep-alive: while work is held, a heartbeat alarm counts as activity for the object.
    this.tasks.add({ ms: KEEPALIVE_MS, fn: () => this.hold(), when: () => this.pending > 0, lastRun: 0, since: Date.now() });
  }

  /** The platform lets one pending timer keep an object for 15 minutes at most: each heartbeat starts a new one. */
  private hold() {
    if (this.keepTimer) clearInterval(this.keepTimer);
    this.keepTimer = this.pending > 0 ? setInterval(() => {}, 10_000) : null;
  }

  readonly timers: Timers = {
    every: (ms: number, fn: () => void | Promise<void>, opts?: EveryOpts) => {
      const task: Task = { ms: Math.max(ms, 1000), fn, when: opts?.when, lastRun: 0, since: Date.now() };
      this.tasks.add(task);
      this.rearm();
      return () => {
        this.tasks.delete(task);
      };
    },
  };

  waitUntil(p: Promise<unknown>) {
    this.pending++;
    // A pending timer keeps the object from hibernating; the heartbeat alarm keeps it from
    // being evicted as idle while it waits (for a machine to boot and dial in, say).
    if (!this.keepTimer) this.hold();
    this.rearm();
    void p
      .catch(() => {})
      .finally(() => {
        if (--this.pending === 0 && this.keepTimer) {
          clearInterval(this.keepTimer);
          this.keepTimer = null;
        }
      });
  }

  get held() {
    return this.pending;
  }

  private nextDue(): number | null {
    let due: number | null = null;
    for (const t of this.tasks) {
      if (t.when && !t.when()) continue;
      const at = (t.lastRun || t.since) + t.ms;
      if (due === null || at < due) due = at;
    }
    return due;
  }

  /** Call after every event: arms the alarm when a task became needed, or is due before the alarm that is armed. */
  poke() {
    const due = this.nextDue();
    // An alarm in time re-evaluates in its handler. A later one (the keep-alive's, 20 s away) would hold the task up.
    if (this.armed !== undefined && (due === null || (this.armed !== null && this.armed <= due))) return;
    this.rearm();
  }

  private rearm() {
    this.chain = this.chain.then(() => this.arm()).catch(() => {});
  }

  // `armed` is written before each call to storage, never after it: an alarm whose time has passed can fire while the
  // call is still awaited. Written afterwards, `armed` named an alarm that had already fired, so nothing armed one
  // again and an idle machine kept running.
  private async arm() {
    if (this.armed === undefined) {
      const at = await this.storage.getAlarm();
      if (this.armed === undefined) this.armed = at;
    }
    const due = this.nextDue();
    if (due === null) {
      const was = this.armed;
      this.armed = null;
      if (was !== null) await this.write(() => this.storage.deleteAlarm());
      return;
    }
    // An earlier alarm stays: it runs the sweep early and re-arms. A later one is pulled in.
    if (this.armed !== null && this.armed <= due) return;
    this.armed = due;
    await this.write(() => this.storage.setAlarm(due));
  }

  /** A write that failed leaves the stored alarm unknown: the next event reads it again. */
  private async write(op: () => Promise<void>) {
    try {
      await op();
    } catch (e) {
      this.armed = undefined;
      throw e;
    }
  }

  /** The object's alarm handler. Runs what is due (or never ran since the wake-up), then re-arms. */
  async onAlarm() {
    this.alarmsRun++;
    this.armed = null;
    const now = Date.now();
    for (const t of [...this.tasks]) {
      if (t.when && !t.when()) continue;
      if (t.lastRun && now - t.lastRun < t.ms / 2) continue;
      t.lastRun = now;
      try {
        await t.fn();
      } catch (e) {
        console.error("cloud-ts edge: timer task failed", e);
      }
    }
    this.rearm();
    await this.chain;
  }
}
