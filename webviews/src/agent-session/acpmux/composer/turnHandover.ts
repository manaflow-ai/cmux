// Stop stays while one turn hands over to the next (Leo, 2026-11-11, on his NIGHTLY's end of a turn,
// where Stop went and came back as two other agents' messages started the next turn: "the animation
// system is so borked and unintegrated").
//
// acpmux ends a turn, then runs what waits in its queue as the next one a moment later. Between the
// two the snapshot says nothing runs, so the send slot drew Send's empty glyph (or nothing) for that
// moment and Stop came back with the next turn: the control flickered under the pointer. A turn that
// ends with something in the queue that will run (not held, not held by Stop, not waiting on the
// owner, and the queue not paused by a failure) is handing over: Stop stays, as it does for a
// prompt held while an agent starts. Pressed then it stops the turn that starts (the composer's Stop
// path, unchanged), and the queue keeps its prompts (composer.md rule 24).
//
// Bounded: the handover ends when the next turn starts, the queue empties or is held, or after
// HANDOVER_MS if no turn comes (acpmux then has something else to say: a pause, a held prompt).
// One timer only while handing over; none at rest.
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { QueuedPrompt } from "../model";

/// The longest Stop stays with nothing running before the next turn starts.
export const HANDOVER_MS = 2_000;

/// Whether `queue` holds a prompt acpmux runs next on its own.
export function runsNext(queue: readonly QueuedPrompt[], paused: boolean): boolean {
  if (paused) return false;
  for (let i = 0; i < queue.length; i += 1) {
    const entry = queue[i]!;
    if (!entry.held && !entry.heldByStop && !entry.awaitingOwner) return true;
  }
  return false;
}

/// The handover's state across renders: the running state the composer last drew, and whether the
/// last change of it was a running turn ending with a queued prompt to run. Read during render
/// (`see`), like the Stop presence (turnPresence.ts): a turn's start and end are each one render of
/// the composer. They were two each: the state kept as React state, set while rendering on every
/// change of `working`, drew the composer again at once, so a turn drew it twice more than it
/// changed (test/agent-pane-tool-call-renders.test.ts: 5 composer renders over a turn of tool calls,
/// 2 of them these). `see` is the same for the same inputs, so a render React runs again agrees.
export class TurnHandover {
  private workingNow: boolean;
  private ended = false;

  constructor(working: boolean) {
    this.workingNow = working;
  }

  /// Whether the chat hands over now, `working` and `next` (runsNext) as this render reads them.
  see(working: boolean, next: boolean): boolean {
    if (working !== this.workingNow) {
      // A handover starts only from a running turn, never at rest.
      this.ended = this.workingNow && !working;
      this.workingNow = working;
    }
    // The queue emptied or was held: this handover is over, whatever the queue does next.
    if (!next) this.ended = false;
    return this.ended;
  }

  /// No turn came within HANDOVER_MS.
  expire(): void {
    this.ended = false;
  }
}

/// Whether `state`'s chat hands over now.
function handsOver(state: { watch: TurnHandover }, working: boolean, next: boolean): boolean {
  return state.watch.see(working, next);
}

/// Whether the chat is between a turn that ended and the queued turn acpmux starts next.
export function useTurnHandover(working: boolean, queue: readonly QueuedPrompt[], paused: boolean): boolean {
  const next = runsNext(queue, paused);
  // State only for the timer's wake: a new object when HANDOVER_MS passes, so the composer reads it again.
  const [state, setState] = useState(() => ({ watch: new TurnHandover(working) }));
  const handing = handsOver(state, working, next);
  useEffect(() => {
    if (!handing) return undefined;
    const start = Date.now();
    const dueAt = start + HANDOVER_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const expireNow = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      setState((current) => {
        current.watch.expire();
        return { watch: current.watch };
      });
    };
    const arm = (at: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        expireNow();
        return;
      }
      // timeout: composer handover hold bound; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        expireNow();
      }, left);
    };
    if (!isPageHidden()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [handing]);
  return handing;
}
