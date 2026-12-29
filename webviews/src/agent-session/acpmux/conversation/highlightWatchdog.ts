// A time budget and idle/hidden lifecycle wrapper for each highlight worker (highlightPool.ts).
// Pierre's pool hands one job at a time to each worker and has no deadline, so a grammar stuck on
// hostile input would hold its worker forever. WatchedWorker stands in for one Worker:
// - When a file or diff job runs past HIGHLIGHT_BUDGET_MS it terminates the worker, answers the job
//   with an error (Pierre then keeps the card's plain lines; onTimeout lets the card draw as
//   PlainCode), and suspends the worker so the next job starts a fresh one with the same setup.
// - When the tab is hidden or idle (suspend() / idleSuspendMs), it terminates the underlying
//   DedicatedWorker thread while keeping WorkerPoolManager's pool & AST cache intact. When a new
//   job later arrives, WatchedWorker transparently starts a fresh Worker, replays initialize (with
//   all previously loaded languages and custom extensions) and set-render-options sequentially,
//   swallows the synthetic setup replies, and flushes queued jobs once setup completes.
// - A worker that fails before its first answer (a blocked script, a CSP mistake) is reported once
//   through onStartFailure, and its pending setup jobs answer with an error, so the pool falls back
//   to the main thread visibly instead of waiting forever.

/// How long one highlight job may run.
export const HIGHLIGHT_BUDGET_MS = 2_000;

type Clock = {
  setTimeout: (run: () => void, ms: number) => unknown;
  clearTimeout: (handle: never) => void;
};

type Options = {
  budgetMs?: number;
  /// When > 0, automatically suspend the underlying Worker after this many ms of zero active jobs.
  idleSuspendMs?: number;
  clock?: Clock;
  /// A job ran out of time; `name` is its file's name (the card's id).
  onTimeout?: (name: string) => void;
  /// The worker failed before it answered anything.
  onStartFailure?: (reason: string) => void;
  /// The worker answered its first message.
  onReady?: () => void;
};

type ResolvedLanguageEntry = { name: string; [key: string]: unknown };

type Message = {
  type?: string;
  id?: string;
  file?: { name?: string; [key: string]: unknown };
  diff?: { name?: string; [key: string]: unknown };
  resolvedLanguages?: ResolvedLanguageEntry[];
  customExtensionsVersion?: number;
  customExtensionMap?: unknown;
  [key: string]: unknown;
};

const defaultClock: Clock = {
  setTimeout: (run, ms) => globalThis.setTimeout(run, ms),
  clearTimeout: (handle) => globalThis.clearTimeout(handle),
};

export class WatchedWorker extends EventTarget {
  private worker: Worker | undefined;
  private readonly setup = new Map<string, Message>();
  private readonly resolvedLanguages = new Map<string, ResolvedLanguageEntry>();
  private customExtensions: { version: number; map: unknown } | undefined;
  private readonly jobs = new Map<string, { name: string; timer: unknown }>();
  private pendingSetup = new Set<string>();
  private answered = false;
  private failed = false;
  private terminated = false;
  private _suspended = false;
  private suspendWhenIdle = false;
  private replayingSetup = false;
  private readonly replayedSetupIds = new Set<string>();
  private replaySteps: Message[] = [];
  private replayHead = 0;
  private resumeQueue: Message[] = [];
  private resumeSeq = 0;
  private idleTimer: unknown | undefined;
  private readonly budget: number;
  private readonly idleSuspendMs: number;
  private readonly clock: Clock;

  constructor(
    private readonly make: () => Worker,
    private readonly options: Options = {},
  ) {
    super();
    this.budget = options.budgetMs ?? HIGHLIGHT_BUDGET_MS;
    this.idleSuspendMs = options.idleSuspendMs ?? 0;
    this.clock = options.clock ?? defaultClock;
    this.start();
  }

  /// True while the underlying Worker thread is terminated and waiting to restart on the next job.
  get suspended(): boolean {
    return this._suspended;
  }

  private start(): void {
    const worker = this.make();
    this.worker = worker;
    worker.addEventListener("message", (event) => {
      if (worker !== this.worker) return; // a replaced or suspended worker's late answer
      this.received((event as MessageEvent).data as Message);
    });
    worker.addEventListener("error", () => {
      if (worker !== this.worker) return;
      if (this.replayingSetup) {
        this.failResume("the highlight worker failed to restart");
        this.dispatchEvent(new Event("error"));
        return;
      }
      if (!this.answered) this.startFailed();
      this.dispatchEvent(new Event("error"));
    });
  }

  private clearIdleTimer(): void {
    if (this.idleTimer !== undefined) {
      this.clock.clearTimeout(this.idleTimer as never);
      this.idleTimer = undefined;
    }
  }

  private armIdleTimer(): void {
    this.clearIdleTimer();
    if (
      this.terminated ||
      this.failed ||
      this._suspended ||
      !this.answered ||
      this.idleSuspendMs <= 0 ||
      this.jobs.size > 0 ||
      this.pendingSetup.size > 0 ||
      this.replayingSetup
    ) {
      return;
    }
    this.idleTimer = this.clock.setTimeout(() => {
      this.idleTimer = undefined;
      this.suspend();
    }, this.idleSuspendMs);
  }

  private recordState(message: Message): void {
    if (Array.isArray(message.resolvedLanguages)) {
      for (const entry of message.resolvedLanguages) {
        if (entry && typeof entry.name === "string") {
          this.resolvedLanguages.set(entry.name, entry);
        }
      }
    }
    if (message.customExtensionsVersion != null && message.customExtensionMap != null) {
      this.customExtensions = {
        version: message.customExtensionsVersion,
        map: message.customExtensionMap,
      };
    }
  }

  private suspendNow(): void {
    this.clearIdleTimer();
    this.suspendWhenIdle = false;
    this.worker?.terminate();
    this.worker = undefined;
    this._suspended = true;
  }

  /// Terminates the underlying Worker thread when idle so hidden or quiet tabs hold zero worker
  /// isolates. If a job is in flight, defers suspension until the worker finishes it unless
  /// `cancelPendingSuspend()` or a new job arrives first. Returns true if suspended immediately.
  suspend(): boolean {
    if (this.terminated || this.failed || this._suspended) return false;
    this.clearIdleTimer();
    if (!this.answered || this.jobs.size > 0 || this.pendingSetup.size > 0 || this.replayingSetup) {
      this.suspendWhenIdle = true;
      return false;
    }
    this.suspendNow();
    return true;
  }

  /// Cancels a deferred `suspend()` request (e.g. when the tab becomes visible again before an
  /// in-flight job finishes).
  cancelPendingSuspend(): void {
    this.suspendWhenIdle = false;
    this.armIdleTimer();
  }

  private buildReplaySteps(firstMessage: Message): Message[] {
    const steps: Message[] = [];
    const init = this.setup.get("initialize");
    if (init && firstMessage.type !== "initialize") {
      const id = `__cmux_resume_init_${++this.resumeSeq}`;
      const replayedInit: Message = { ...init, id };
      if (this.resolvedLanguages.size > 0) {
        const resolvedLanguages: ResolvedLanguageEntry[] = [];
        for (const entry of this.resolvedLanguages.values()) resolvedLanguages.push(entry);
        replayedInit.resolvedLanguages = resolvedLanguages;
      }
      if (this.customExtensions) {
        replayedInit.customExtensionsVersion = this.customExtensions.version;
        replayedInit.customExtensionMap = this.customExtensions.map;
      }
      steps.push(replayedInit);
    }
    const opts = this.setup.get("set-render-options");
    if (opts && firstMessage.type !== "set-render-options" && firstMessage.type !== "initialize") {
      const id = `__cmux_resume_opts_${++this.resumeSeq}`;
      steps.push({ ...opts, id });
    }
    return steps;
  }

  private sendNextReplayStep(): void {
    if (this.replayHead < this.replaySteps.length && this.worker) {
      const next = this.replaySteps[this.replayHead++]!;
      if (this.replayHead >= this.replaySteps.length) {
        this.replaySteps.length = 0;
        this.replayHead = 0;
      }
      if (next.id) this.replayedSetupIds.add(next.id);
      this.worker.postMessage(next);
      return;
    }
    this.replaySteps.length = 0;
    this.replayHead = 0;
    this.replayingSetup = false;
    const queued = this.resumeQueue;
    this.resumeQueue = [];
    for (const msg of queued) {
      if (this.terminated || !this.worker) break;
      this.worker.postMessage(msg);
    }
    if (!this.terminated && this.jobs.size === 0 && this.pendingSetup.size === 0) {
      if (this.suspendWhenIdle) this.suspendNow();
      else this.armIdleTimer();
    }
  }

  private failResume(reason: string): void {
    this.replayingSetup = false;
    this.replayedSetupIds.clear();
    this.replaySteps.length = 0;
    this.replayHead = 0;
    const queued = this.resumeQueue;
    this.resumeQueue = [];
    const ids = new Set<string>();
    for (const msg of queued) {
      if (msg.id) ids.add(msg.id);
    }
    for (const [id, job] of this.jobs) {
      this.clock.clearTimeout(job.timer as never);
      ids.add(id);
    }
    this.jobs.clear();
    for (const id of this.pendingSetup) ids.add(id);
    this.pendingSetup.clear();
    this.worker?.terminate();
    this.worker = undefined;
    this._suspended = true;
    for (const id of ids) this.answerError(id, reason);
  }

  private received(data: Message): void {
    if (data?.id && this.replayedSetupIds.has(data.id)) {
      this.replayedSetupIds.delete(data.id);
      if (data.type === "error") {
        this.failResume(typeof data.error === "string" ? data.error : "the highlight worker failed to restart");
        return;
      }
      this.sendNextReplayStep();
      return;
    }
    if (!this.answered) {
      this.answered = true;
      this.options.onReady?.();
    }
    if (data?.id) {
      const job = this.jobs.get(data.id);
      if (job) {
        this.clock.clearTimeout(job.timer as never);
        this.jobs.delete(data.id);
      }
      this.pendingSetup.delete(data.id);
    }
    this.dispatchEvent(new MessageEvent("message", { data }));
    if (
      !this.terminated &&
      !this._suspended &&
      !this.replayingSetup &&
      this.jobs.size === 0 &&
      this.pendingSetup.size === 0
    ) {
      if (this.suspendWhenIdle) this.suspendNow();
      else this.armIdleTimer();
    }
  }

  private startFailed(): void {
    for (const id of this.pendingSetup) this.answerError(id, "the highlight worker failed to start");
    this.pendingSetup.clear();
    if (this.failed) return;
    this.failed = true;
    this.clearIdleTimer();
    this.options.onStartFailure?.("the highlight worker failed to start");
  }

  private answerError(id: string, error: string): void {
    this.dispatchEvent(new MessageEvent("message", { data: { type: "error", id, error } }));
  }

  postMessage(message: Message): void {
    if (this.terminated) return;
    this.clearIdleTimer();
    this.suspendWhenIdle = false;
    this.recordState(message);
    const id = message?.id;
    if (id && (message.type === "file" || message.type === "diff")) {
      const name = message.file?.name ?? message.diff?.name ?? "";
      const timer = this.clock.setTimeout(() => this.expire(id), this.budget);
      this.jobs.set(id, { name, timer });
    } else if (id && (message.type === "initialize" || message.type === "set-render-options")) {
      // The latest of each kind sets a fresh worker up the same way.
      this.setup.set(message.type, message);
      this.pendingSetup.add(id);
    }
    if (this._suspended) {
      this._suspended = false;
      const steps = this.buildReplaySteps(message);
      this.start();
      if (steps.length > 0) {
        this.replayingSetup = true;
        this.replaySteps = steps;
        this.replayHead = 0;
        this.resumeQueue.push(message);
        this.sendNextReplayStep();
        return;
      }
    } else if (this.replayingSetup) {
      this.resumeQueue.push(message);
      return;
    }
    this.worker?.postMessage(message);
  }

  private expire(id: string): void {
    const job = this.jobs.get(id);
    if (!job) return;
    this.clearIdleTimer();
    this.jobs.delete(id);
    let others: string[] | undefined;
    if (this.jobs.size > 0) {
      others = [];
      for (const [otherId, other] of this.jobs) {
        this.clock.clearTimeout(other.timer as never);
        others.push(otherId);
      }
      this.jobs.clear();
    }
    this.replayingSetup = false;
    this.replayedSetupIds.clear();
    this.replaySteps.length = 0;
    this.replayHead = 0;
    this.resumeQueue.length = 0;
    this.worker?.terminate();
    this.worker = undefined;
    // Stay suspended until the next job arrives, which will cleanly replay setup in order.
    this._suspended = true;
    this.answerError(id, "highlighting ran past its time budget");
    if (others) {
      for (const other of others) this.answerError(other, "highlighting ran past its time budget");
    }
    this.options.onTimeout?.(job.name);
  }

  terminate(): void {
    this.terminated = true;
    this.clearIdleTimer();
    this.suspendWhenIdle = false;
    this._suspended = false;
    this.replayingSetup = false;
    this.replayedSetupIds.clear();
    this.replaySteps.length = 0;
    this.replayHead = 0;
    this.resumeQueue.length = 0;
    for (const job of this.jobs.values()) this.clock.clearTimeout(job.timer as never);
    this.jobs.clear();
    this.pendingSetup.clear();
    this.worker?.terminate();
    this.worker = undefined;
  }
}
