import type { MachineLoadReport, MoveLoadStep } from "@cloud-ts/protocol/ext/move";

// Where the load of a moved chat is, told to the control plane at the few moments it asked for, while somebody waits
// for that load. A packet keeps a machine awake, and one after the pause mark wakes it again, so these are never
// periodic: at most REPORTS_MAX in all, none past REPORT_WINDOW_MS, none once the load ended or the machine was told
// that it is about to pause, and one with no link to go on is dropped, never kept for the next link.

export const REPORTS_MAX = 4;
export const REPORT_WINDOW_MS = 120_000;
/** A moment that comes this much too late was slept through: the machine was paused meanwhile, and nobody waits now. */
const LATE_MS = 5_000;

export type LoadClock = { now(): number; after(ms: number, f: () => void): () => void };
const realClock: LoadClock = {
  now: Date.now,
  after(ms, f) {
    const t = setTimeout(f, ms);
    (t as { unref?: () => void }).unref?.();
    return () => clearTimeout(t);
  },
};

/** What a harness start tells about itself while it loads a session. */
export type LoadWatch = {
  /** `program`: the harness process, once there is one (when it last printed anything). */
  step(step: MoveLoadStep, program?: { readonly lastOutputAt: number | null }): void;
  /** The load ended, well or not: nothing more is said. */
  end(): void;
};

export class LoadReport implements LoadWatch {
  private readonly startedAt: number;
  private current: MoveLoadStep = "restoring";
  private stepAt: number;
  private program?: { readonly lastOutputAt: number | null };
  private cancels: (() => void)[] = [];
  private over = false;

  /** `reportAt`: ms from now at which the asker wants to hear. `send` answers false when it had no link and dropped it. */
  constructor(
    private readonly sessionId: string,
    reportAt: readonly number[],
    private readonly send: (r: MachineLoadReport) => boolean,
    private readonly onEnd: () => void = () => {},
    private readonly clock: LoadClock = realClock,
  ) {
    this.startedAt = this.stepAt = clock.now();
    const asked = reportAt.filter((ms) => Number.isFinite(ms) && ms >= 0 && ms <= REPORT_WINDOW_MS).sort((a, b) => a - b);
    const moments = asked.slice(0, REPORTS_MAX);
    moments.forEach((ms, i) => {
      const last = i === moments.length - 1;
      if (ms === 0) this.say();
      else this.cancels.push(clock.after(ms, () => this.due(ms, last)));
    });
    this.over = !this.cancels.length;
  }

  /** Nothing more will be said. */
  get ended(): boolean {
    return this.over;
  }

  step(step: MoveLoadStep, program?: { readonly lastOutputAt: number | null }) {
    if (program) this.program = program;
    if (step === this.current) return;
    this.current = step;
    this.stepAt = this.clock.now();
  }

  end() {
    if (this.over) return;
    this.over = true;
    for (const c of this.cancels.splice(0)) c();
    this.onEnd();
  }

  private due(ms: number, last: boolean) {
    if (this.over) return;
    if (this.clock.now() - (this.startedAt + ms) > LATE_MS) return this.end();
    this.say();
    if (last) this.end();
  }

  private say() {
    const now = this.clock.now();
    const out = this.program?.lastOutputAt;
    this.send({
      sessionId: this.sessionId,
      step: this.current,
      atMs: now - this.startedAt,
      inStepMs: now - this.stepAt,
      outputAgoMs: typeof out === "number" ? now - out : null,
    });
  }
}
