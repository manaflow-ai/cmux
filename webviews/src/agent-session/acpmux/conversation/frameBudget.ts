// The chat's minimal motion under load (Leo, 2026-11-09: "i wonder if we can do a thing where like at
// really high loads if it knows it can't performantly perform the animation... it just goes into
// minimal ish mode? and just does things as fast as it can/some sort of fallback ish thing").
//
// While the chat is busy (a row commit, reader input, a send: `poke`), each display frame's gap is read.
// If the last second's frames missed MISSED_ENTER_MS of budget (each gap's time past two frames, spread
// over SUSTAINED_MS), or a Chromium `longtask` held the main thread that long, the chat's `.acpmux-shell`
// (never the whole page) gets `data-chat-motion="minimal"`. Every chat motion token under it goes to 0
// (composerStates.css MINIMAL-MOTION), and the web motion gate given a node in it
// (`motionMode(doc, node)`, ui/motion/motionMode.ts) moves nothing: rows land in place, nothing slides
// or settles, no glide follows. The rest of the page keeps its motion.
// Once frames hold budget for HEALTHY_FOR the mark goes; the hysteresis stops flapping.
//
// Cost: one frame callback while busy, none while idle, O(frames in a second) per frame. The loop stops
// after QUIET_FRAMES in-budget frames with no poke (about 200 ms), or IDLE_FRAMES after the last poke
// when frames keep missing. A chat idle in minimal motion reads no frames: one timer after HEALTHY_FOR
// removes the mark, but only when the loop stopped on QUIET_FRAMES. If it ran out of IDLE_FRAMES with
// frames still missing (a loaded machine), it stays minimal: removing the mark there brought the next
// record in on its 80 ms fade, held at its first keyframe (entranceClock.ts), so at 4 fps it was
// invisible for 250 ms to 1 s (Leo's NIGHTLY, 2026-11-16: "it shuold be instant even under load").
// Its next poke reads frames again. `dispose` ends the loop, timer and observer and removes the mark; a
// hidden page counts no gap.

import { slackTimersFor } from "../../../pages/shared/slackTimers";
import { isPageHidden } from "../../../ui/visibleInterval";
import { frameTally } from "./frameTally";

/// The mark on the chat, or on any element over it (gallery variants, test pages).
export const CHAT_MOTION_ATTR = "data-chat-motion";
export const MINIMAL_MOTION = "minimal";
/// A page pinning its motion (a test page measuring motion on a runner) sets this; the budget never marks it.
export const FULL_MOTION = "full";

/// A display frame at 60 Hz, the slowest display the chat draws on (ms).
const FRAME = 1000 / 60;
/// What the frames may miss over WINDOW (ms, each gap's time past two frames, summed) before the
/// chat goes minimal: about seven dropped frames in a second.
// motion-allow: a dropped-frame budget, not a motion
export const MISSED_ENTER_MS = 120;
/// The misses must span this much of the window (ms): sustained load, not one burst. A single long task
/// (first draw of a long chat, a page of history) misses once and leaves motion on.
export const SUSTAINED_MS = 250;
/// The span the frames are read over (ms).
export const WINDOW = 1000;
/// How long frames hold budget (no gap past two frames) before the chat moves again (ms).
export const HEALTHY_FOR = 2000;
/// With no poke for this many frames (1.5 s at 60 Hz) the loop stops even while frames miss. Counted in
/// frames, not time, so a page whose clock stands still (a test's) ends too.
export const IDLE_FRAMES = 90;
/// In-budget frames in a row with no poke: the chat is at rest and the loop stops (200 ms at 60 Hz).
/// Misses so far stay in the window (FrameBudgetState), so load that keeps poking still adds up. Before,
/// every commit read IDLE_FRAMES: 51 to 63 frames of the 5 s at rest after a chat switch
/// (bench/chat-switch.bench.ts, chat_switch.*.idle_wakeups).
export const QUIET_FRAMES = 12;
/// A gap past this is the page returning from hidden or sleep, not a busy frame (ms).
const AWAY_GAP = 5000;

export type FrameBudget = {
  /// The chat is doing work: read frames for IDLE_FRAMES more.
  poke(): void;
  /// Whether the chat is in its minimal motion now.
  readonly minimal: boolean;
  /// Ends the loop and the observer, and takes the mark away.
  dispose(): void;
};

type Clock = {
  now(): number;
  frame(callback: (time: number) => void): number;
  cancel(handle: number): void;
  /// One callback `ms` from now (the idle chat's way back from minimal); the page's timer by default.
  later?(callback: () => void, ms: number): number;
  cancelLater?(handle: number): void;
};

/// The gaps' budget over the window: the decision, separate from the clock for testing.
export class FrameBudgetState {
  minimal = false;
  /// Each missed span (end time, ms missed), oldest first.
  private missed: { at: number; ms: number }[] = [];
  private missedHead = 0;
  private missedTotal = 0;
  private healthySince: number | undefined;

  /// A frame `gap` ms after the last, at `now`. Returns whether the mode changed.
  frame(gap: number, now: number): boolean {
    if (!(gap > 0) || gap >= AWAY_GAP) return false;
    const over = gap - 2 * FRAME;
    if (over > 0) this.miss(over, now);
    else if (this.healthySince === undefined) this.healthySince = now;
    return this.decide(now);
  }

  /// The main thread was held `ms` past the engine's long-task bound at `now`.
  busy(ms: number, now: number): boolean {
    if (ms > 0) this.miss(ms, now);
    return this.decide(now);
  }

  /// The chat did no work for HEALTHY_FOR, so nothing missed a frame. Returns whether the mode changed.
  rested(): boolean {
    if (!this.minimal) return false;
    this.minimal = false;
    this.missed.length = 0;
    this.missedHead = 0;
    this.missedTotal = 0;
    this.healthySince = undefined;
    return true;
  }

  private miss(ms: number, now: number): void {
    this.missed.push({ at: now, ms });
    this.missedTotal += ms;
    this.healthySince = undefined;
  }

  private decide(now: number): boolean {
    const cutoff = now - WINDOW;
    while (this.missedHead < this.missed.length && this.missed[this.missedHead]!.at < cutoff) {
      this.missedTotal -= this.missed[this.missedHead]!.ms;
      this.missedHead += 1;
    }
    if (this.missedHead === this.missed.length) {
      this.missed.length = 0;
      this.missedHead = 0;
      this.missedTotal = 0;
    } else if (this.missedHead >= 32 && this.missedHead * 2 >= this.missed.length) {
      this.missed = this.missed.slice(this.missedHead);
      this.missedHead = 0;
      let total = 0;
      for (let i = 0; i < this.missed.length; i += 1) total += this.missed[i]!.ms;
      this.missedTotal = total;
    }
    const active = this.missed.length - this.missedHead;
    const spread = active > 0 ? this.missed[this.missed.length - 1]!.at - this.missed[this.missedHead]!.at : 0;
    if (!this.minimal && this.missedTotal >= MISSED_ENTER_MS && spread >= SUSTAINED_MS) {
      this.minimal = true;
      this.healthySince = undefined;
      return true;
    }
    if (this.minimal && this.healthySince !== undefined && now - this.healthySince >= HEALTHY_FOR) {
      this.minimal = false;
      this.missed.length = 0;
      this.missedHead = 0;
      this.missedTotal = 0;
      return true;
    }
    return false;
  }
}

/// Whether a rows commit is work: a row came, went or moved on (id or version). The pane hands fresh row
/// objects for commits changing none (a switch's second events page, a reconcile); poking for those read
/// IDLE_FRAMES frames at rest (bench/chat-switch.bench.ts: 58 to 91 frames in 5 s). Check the live
/// tail first, then scan from the front for earlier edits or a reconcile.
export function rowsMoved(
  before: readonly { id: string; version: number }[],
  after: readonly { id: string; version: number }[],
): boolean {
  if (before === after) return false;
  if (before.length !== after.length) return true;
  const last = after.length - 1;
  if (last < 0) return false;
  const prev = before[last]!;
  const tail = after[last]!;
  if (prev !== tail && (prev.id !== tail.id || prev.version !== tail.version)) return true;
  for (let index = 0; index < last; index += 1) {
    const was = before[index]!;
    const now = after[index]!;
    if (was !== now && (was.id !== now.id || was.version !== now.version)) return true;
  }
  return false;
}

const shared = new WeakMap<Element, { budget: FrameBudget; users: number }>();

/// The frame budget of `chat` (the element the mark goes on), one per chat however many transcripts it
/// draws; each caller disposes its own use, the last ends it.
export function shareFrameBudget(chat: Element): FrameBudget {
  const known = shared.get(chat);
  if (known) {
    known.users += 1;
    return releasing(chat, known);
  }
  const entry = { budget: createFrameBudget(chat), users: 1 };
  shared.set(chat, entry);
  return releasing(chat, entry);
}

function releasing(chat: Element, entry: { budget: FrameBudget; users: number }): FrameBudget {
  let released = false;
  return {
    poke: () => entry.budget.poke(),
    get minimal() {
      return entry.budget.minimal;
    },
    dispose() {
      if (released) return;
      released = true;
      entry.users -= 1;
      if (entry.users > 0) return;
      entry.budget.dispose();
      shared.delete(chat);
    },
  };
}

export function createFrameBudget(chat: Element, clock?: Clock): FrameBudget {
  const doc = chat.ownerDocument;
  const view = doc.defaultView;
  const time: Clock = clock ?? {
    now: () => view?.performance?.now() ?? Date.now(),
    frame: (callback) =>
      typeof view?.requestAnimationFrame === "function" ? view.requestAnimationFrame(callback) : -1,
    cancel: (handle) => {
      if (handle >= 0 && typeof view?.cancelAnimationFrame === "function") view.cancelAnimationFrame(handle);
    },
  };
  // The rest is a deadline that may run up to a heartbeat late: on the page's shared timer it rides a beat
  // instead of waking a resting chat, and runs on the beat that rests the page (slackTimers.ts). Armed on
  // an already resting page, it waits for the wake that ends the rest: no motion to restore, and its own
  // timer woke the chat 2.8 to 4 s into the rest (bench/chat-switch.bench.ts idle_wakeups). The wake runs
  // it before the waking input is handled.
  const timers = view ? slackTimersFor(view) : undefined;
  const later =
    clock?.later ??
    ((callback: () => void, ms: number) =>
      timers?.later(callback, ms, undefined, { atRest: true, whenAwake: true }) ?? -1);
  const cancelLater = clock?.cancelLater ?? ((handle: number) => timers?.cancel(handle));
  const state = new FrameBudgetState();
  let handle: number | undefined;
  let rest: number | undefined;
  let last: number | undefined;
  let left = 0;
  // In-budget frames in a row with no poke (QUIET_FRAMES), and whether a poke came since the last frame.
  let quiet = 0;
  let poked = false;
  let disposed = false;
  // An automated browser (`navigator.webdriver`: motion tests on a runner) keeps its motion unless it
  // asks for the budget (`cmuxFrameBudget: "on"`).
  const automated =
    Boolean(view?.navigator?.webdriver) &&
    (view as unknown as { cmuxFrameBudget?: string } | null)?.cmuxFrameBudget !== "on";
  const apply = () => {
    // A page pinning FULL_MOTION on or over the chat is never marked.
    if (automated || chat.closest(`[${CHAT_MOTION_ATTR}="${FULL_MOTION}"]`)) return;
    if (state.minimal) chat.setAttribute(CHAT_MOTION_ATTR, MINIMAL_MOTION);
    else if (chat.getAttribute(CHAT_MOTION_ATTR) === MINIMAL_MOTION) chat.removeAttribute(CHAT_MOTION_ATTR);
  };
  const tick = (at: number) => {
    handle = undefined;
    if (disposed) return;
    const now = time.now();
    const pageHidden = isPageHidden(doc);
    const gap = pageHidden || last === undefined ? undefined : at - last;
    if (gap !== undefined) {
      // The always-on frame tally (frameTally.ts), read by `cmux debug perf frames` and the frame goal.
      frameTally.note(gap);
      if (state.frame(gap, now)) apply();
    }
    last = pageHidden ? undefined : at;
    quiet = !poked && gap !== undefined && gap <= 2 * FRAME ? quiet + 1 : 0;
    poked = false;
    // Idle: stop reading. Still minimal: healthy after HEALTHY_FOR with no work. Only a loop that stopped on
    // QUIET_FRAMES saw the chat draw in time; one that ran out of IDLE_FRAMES still missing is loaded and
    // stays minimal for its next record.
    const settled = quiet >= QUIET_FRAMES;
    left = settled ? 0 : left - 1;
    if (left > 0) handle = time.frame(tick);
    else {
      last = undefined;
      quiet = 0;
      if (state.minimal && rest === undefined && settled) {
        const next = later(() => {
          rest = undefined;
          if (!disposed && left <= 0 && state.rested()) apply();
        }, HEALTHY_FOR);
        if (next >= 0) rest = next;
      }
    }
  };
  // Long tasks where the engine reports them (Chromium); WebKit has none, frames cover it.
  let observer: PerformanceObserver | undefined;
  try {
    const Observer = (view as (Window & typeof globalThis) | null)?.PerformanceObserver;
    if (Observer?.supportedEntryTypes?.includes("longtask")) {
      observer = new Observer((list) => {
        if (left <= 0) return;
        let changed = false;
        for (const entry of list.getEntries()) changed = state.busy(entry.duration - 50, time.now()) || changed;
        if (changed) apply();
      });
      observer.observe({ type: "longtask", buffered: false });
    }
  } catch {
    observer = undefined;
  }
  return {
    get minimal() {
      return state.minimal;
    },
    poke() {
      if (disposed) return;
      left = IDLE_FRAMES;
      quiet = 0;
      poked = true;
      if (rest !== undefined) cancelLater(rest);
      rest = undefined;
      if (handle === undefined) {
        const next = time.frame(tick);
        if (next >= 0) handle = next;
      }
    },
    dispose() {
      disposed = true;
      if (handle !== undefined) time.cancel(handle);
      handle = undefined;
      if (rest !== undefined) cancelLater(rest);
      rest = undefined;
      observer?.disconnect();
      state.minimal = false;
      apply();
    },
  };
}

/// Whether `node`'s chat is in minimal motion (the mark on it or over it).
export function minimalMotion(node: Element | null | undefined): boolean {
  return Boolean(node?.closest(`[${CHAT_MOTION_ATTR}="${MINIMAL_MOTION}"]`));
}
