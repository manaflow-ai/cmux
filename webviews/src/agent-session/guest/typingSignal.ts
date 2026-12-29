// The guest's `typing {on}` (design/chat-multiplayer.md 4.3): on at the first keystroke of a draft,
// off when it is sent or cleared or after 5 s without a keystroke, and never more than two frames a
// second; a change inside that gap goes when it ends, and only if it still differs from what was
// sent. One-shot timers only, none while nothing changes.

import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export const TYPING_IDLE_MS = 5_000;
/** At most two frames a second. */
export const TYPING_GAP_MS = 500;

export type TypingTimers = {
  set: (run: () => void, ms: number) => unknown;
  clear: (timer: unknown) => void;
  now: () => number;
};

const realTimers: TypingTimers = {
  set: (run, ms) => setTimeout(run, ms),
  clear: (timer) => clearTimeout(timer as ReturnType<typeof setTimeout>),
  now: () => performance.now(),
};

export class TypingSignal {
  /** What the room last heard. */
  private sent = false;
  private wanted = false;
  private lastSentAt = Number.NEGATIVE_INFINITY;
  private idle?: unknown;
  private gap?: unknown;
  private stopVisibility?: () => void;
  private pendingRevealFlush = false;

  constructor(
    /** Sends `typing {on}`; false when there is no live connection. */
    private readonly send: (on: boolean) => boolean,
    private readonly timers: TypingTimers = realTimers,
  ) {}

  /** The draft changed to `text`. */
  input(text: string): void {
    if (!text.trim() || isPageHidden()) return this.stop();
    this.clearIdle();
    this.ensureVisibility();
    this.idle = this.timers.set(() => {
      this.idle = undefined;
      this.want(false);
    }, TYPING_IDLE_MS);
    this.want(true);
  }

  /** The draft was sent or cleared. */
  stop(): void {
    this.clearIdle();
    this.want(false);
  }

  /** A new connection: the room heard nothing from this one yet. */
  reset(): void {
    this.sent = false;
    this.flush();
  }

  dispose(): void {
    this.pendingRevealFlush = false;
    this.clearIdle();
    this.clearGap();
    this.stopVisibility?.();
    this.stopVisibility = undefined;
  }

  private want(on: boolean): void {
    this.wanted = on;
    this.flush();
  }

  private flush(): void {
    if (this.wanted === this.sent) {
      this.pendingRevealFlush = false;
      this.detachIfIdle();
      return;
    }
    if (this.gap !== undefined) {
      this.detachIfIdle();
      return;
    }
    const wait = this.lastSentAt + TYPING_GAP_MS - this.timers.now();
    if (wait > 0) {
      if (isPageHidden()) {
        this.pendingRevealFlush = true;
        this.ensureVisibility();
        return;
      }
      this.ensureVisibility();
      this.gap = this.timers.set(() => {
        this.gap = undefined;
        this.flush();
      }, wait);
      return;
    }
    this.pendingRevealFlush = false;
    if (!this.send(this.wanted)) {
      this.detachIfIdle();
      return;
    }
    this.sent = this.wanted;
    this.lastSentAt = this.timers.now();
    this.detachIfIdle();
  }

  private ensureVisibility(): void {
    if (this.stopVisibility) return;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        this.clearIdle();
        if (this.gap !== undefined) {
          this.clearGap();
          this.pendingRevealFlush = true;
        }
        if (this.wanted) this.want(false);
        return;
      }
      if (this.pendingRevealFlush) {
        this.pendingRevealFlush = false;
        this.flush();
      }
    });
  }

  private detachIfIdle(): void {
    if (this.idle === undefined && this.gap === undefined && !this.pendingRevealFlush) {
      this.stopVisibility?.();
      this.stopVisibility = undefined;
    }
  }

  private clearIdle(): void {
    if (this.idle !== undefined) this.timers.clear(this.idle);
    this.idle = undefined;
  }

  private clearGap(): void {
    if (this.gap !== undefined) this.timers.clear(this.gap);
    this.gap = undefined;
  }
}
