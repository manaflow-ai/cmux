import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import type { GuestPrompts } from "../agent-session/guest/guestPrompts";
import { ChiefUnavailable, InvalidClientMessageId, type ChiefApi } from "./api";
import { ChiefAccessError, ExpiredSession } from "./wire";

type Clock = {
  now(): number;
  set(run: () => void, ms: number): unknown;
  clear(timer: unknown): void;
};
const clock: Clock = {
  now: () => Date.now(),
  set: (run, ms) => setTimeout(run, ms),
  clear: (timer) => clearTimeout(timer as ReturnType<typeof setTimeout>),
};

/** HTTP owns one active request, including retries. Wire reconnects only resume this same queue;
 * they never enqueue another copy of a request that is still awaiting its HTTP receipt. */
export class ChiefOutbox {
  private online = false;
  private stopped = false;
  private active?: AbortController;
  private timer?: unknown;
  private stopVisibility?: () => void;
  private pendingDueAt?: number;
  private retry?: { id: string; attempt: number; at: number };

  constructor(
    private readonly prompts: GuestPrompts,
    private readonly api: Pick<ChiefApi, "send">,
    private readonly terminal: (state: "expired" | "inaccessible") => void,
    private readonly time: Clock = clock,
  ) {}

  connected(): void {
    if (this.stopped) return;
    this.online = true;
    this.pump();
  }

  disconnected(): void {
    this.online = false;
    this.cancelTimer();
  }

  queued(): void {
    this.pump();
  }

  accepted(clientId: string): void {
    if (this.stopped) return;
    this.prompts.update({ client_id: clientId, state: "approved" });
    if (this.retry?.id === clientId) this.retry = undefined;
    this.cancelTimer();
    this.pump();
  }

  stop(): void {
    this.stopped = true;
    this.disconnected();
    this.active?.abort();
    this.retry = undefined;
  }

  private clearRawTimer(): void {
    if (this.timer !== undefined) this.time.clear(this.timer);
    this.timer = undefined;
  }

  private cancelTimer(): void {
    this.clearRawTimer();
    this.pendingDueAt = undefined;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
  }

  private armWait(dueAt: number, nowAt: number): void {
    this.pendingDueAt = dueAt;
    const schedule = (delayMs: number) => {
      this.timer = this.time.set(() => {
        this.cancelTimer();
        this.pump();
      }, delayMs);
    };
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (this.stopped || !this.online || this.pendingDueAt === undefined) {
        this.cancelTimer();
        return;
      }
      if (hidden) {
        this.clearRawTimer();
        return;
      }
      const remaining = this.pendingDueAt - this.time.now();
      if (remaining > 0) {
        if (this.timer === undefined) schedule(remaining);
      } else {
        this.cancelTimer();
        this.pump();
      }
    });
    if (!isPageHidden()) {
      const remaining = dueAt - nowAt;
      if (remaining > 0) schedule(remaining);
      else {
        this.cancelTimer();
        this.pump();
      }
    }
  }

  private isSending(clientId: string): boolean {
    const list = this.prompts.list();
    for (let i = 0; i < list.length; i += 1) {
      if (list[i]!.clientId === clientId) return list[i]!.state === "sending";
    }
    return false;
  }

  private pump(): void {
    if (this.stopped || !this.online || this.active || this.timer !== undefined || this.pendingDueAt !== undefined)
      return;
    const prompt = this.prompts.unsent()[0];
    if (!prompt) return;
    if (this.retry?.id !== prompt.clientId) this.retry = undefined;
    const nowAt = this.time.now();
    const dueAt = this.retry?.at ?? 0;
    if (dueAt - nowAt > 0) {
      this.armWait(dueAt, nowAt);
      return;
    }
    const request = new AbortController();
    this.active = request;
    void this.api
      .send(prompt.text, prompt.clientId, request.signal)
      .then(
        () => {
          if (!this.stopped) this.accepted(prompt.clientId);
        },
        (error: unknown) => {
          if (this.stopped) return;
          if (error instanceof ExpiredSession || error instanceof ChiefAccessError) {
            this.stop();
            this.terminal(error instanceof ExpiredSession ? "expired" : "inaccessible");
            // A wire receipt may win the race against a late HTTP/network failure.
          } else if (!this.isSending(prompt.clientId)) {
            return;
          } else if (
            !(error instanceof InvalidClientMessageId) &&
            (error instanceof ChiefUnavailable ||
              error instanceof TypeError ||
              (error instanceof DOMException && error.name === "TimeoutError"))
          ) {
            const attempt = (this.retry?.attempt ?? 0) + 1;
            this.retry = {
              id: prompt.clientId,
              attempt,
              at: this.time.now() + Math.min(30_000, 1_000 * 2 ** Math.min(attempt - 1, 5)),
            };
          } else this.prompts.update({ client_id: prompt.clientId, state: "refused" });
        },
      )
      .finally(() => {
        if (this.active === request) this.active = undefined;
        this.pump();
      });
  }
}
