// Coalesces offscreen bottom-of-transcript and background-task/subagent live snapshots while the
// reader is scrolled up away from the live edge and actively scrolling.
//
// When a session has running subagents, background commands, and live streaming at the tail, each
// frame-rate tick otherwise forces full React reconciliation and virtualizer measurement work while
// the reader is scrolling through history thousands of pixels above. Holding only non-visible live
// updates until the scroll rests (bounded by ScrollQuiet's max hold) keeps 120Hz upward scrolling
// smooth while letting pagination ("history"), follow re-engagement, sends, and switches land immediately.

import type { ScrollQuiet } from "../scrollQuiet";

const DEFERRABLE_REASONS = new Set([
  "session changed",
  "tool_call_update",
  "agent_message_chunk",
  "agent_thought_chunk",
  "process_output",
  "background_task_update",
  "usage_update",
]);

/// Returns true when an emit reason represents non-visible live/background churn that can safely
/// coalesce while the reader is scrolled up and actively moving through older history.
export function isDeferrableOffscreenReason(reason: string, streamGrew: boolean): boolean {
  if (streamGrew) return true;
  if (DEFERRABLE_REASONS.has(reason)) return true;
  return reason.startsWith("claude.system.") || reason.startsWith("background_");
}

export class ScrollStormGate {
  private cancelHold: (() => void) | undefined;
  private heldReason: string | undefined;
  private heldCount = 0;

  constructor(
    private readonly quiet: () => ScrollQuiet | undefined,
    private readonly onFlush: (reason: string) => void,
  ) {}

  /// Holds an offscreen live/background update when the reader is scrolled up (`!following`) and
  /// actively scrolling. Returns `true` when the update was coalesced and should not emit this frame.
  holdIfScrolling(following: boolean, reason: string, streamGrew: boolean): boolean {
    if (following || !isDeferrableOffscreenReason(reason, streamGrew)) return false;
    const quiet = this.quiet();
    if (!quiet?.scrolling()) return false;
    this.heldReason = reason;
    this.heldCount += 1;
    if (!this.cancelHold) {
      this.cancelHold = quiet.afterScroll(() => {
        this.cancelHold = undefined;
        const pending = this.heldReason;
        this.heldReason = undefined;
        if (pending !== undefined) this.onFlush(pending);
      });
    }
    return true;
  }

  /// Drops any pending hold because a fresh snapshot already drew (e.g., an older page landed) or
  /// the client closed.
  release(): void {
    this.cancelHold?.();
    this.cancelHold = undefined;
    this.heldReason = undefined;
  }

  /// Flushes any coalesced offscreen update immediately (e.g., reader returned to live-edge follow).
  flushNow(): void {
    const pending = this.heldReason;
    this.release();
    if (pending !== undefined) this.onFlush(pending);
  }

  /// Reason currently waiting for scroll rest, if any.
  pendingReason(): string | undefined {
    return this.heldReason;
  }

  /// Total updates coalesced across the lifetime of this gate (diagnostic / test metric).
  coalescedCount(): number {
    return this.heldCount;
  }
}
