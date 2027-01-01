import { useLayoutEffect, useRef, useState } from "react";
import { getMediaQuery, prefersReducedMotion, REDUCED_MOTION_QUERY } from "../../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { StreamReveal, wordEdge } from "../streamReveal";
import { pageAway } from "../../shared/pageReveal";
import { MOTION_MS } from "../../../motion/scale.generated";
import { motionToken } from "../../../ui/motion/motionTokens";
import { lineEdge, type StreamingStyle } from "./streamingStyle";

/// The display frames the reveal runs on, its clock, and the timer the clock falls back on (tests drive
/// their own).
export const revealFrames = {
  request: (callback: (now: number) => void): number => requestAnimationFrame(callback),
  cancel: (handle: number): void => cancelAnimationFrame(handle),
  now: (): number => performance.now(),
  later: (callback: () => void, ms: number): unknown => setTimeout(callback, ms),
  clear: (handle: unknown): void => clearTimeout(handle as ReturnType<typeof setTimeout>),
};

/// How long the reveal clock waits for a display frame before it does that frame's work on a timer.
/// Newly shown text draws in `.cv-fresh` spans, whose fade starts from `color: transparent`, and only
/// this clock takes the spans away. WebKit can hold back a page's display frames, and its animations with
/// them, while the page still reads visible (`pageAway()` false). A short reply is one block, all of it
/// in those spans, so every such reply kept its height and painted nothing while calls and prompts,
/// which never fade, still drew (Leo, 2026-12-08: "this chat your messages unloaded for some reason even
/// though your tool calls were kept"). With the backstop a fade outlives its frames by at most this
/// long, and a held last word shows too. When frames come they do the work, and the timer finds none.
export const REVEAL_BACKSTOP_MS = 250;

const reducedMotion = () => typeof window !== "undefined" && prefersReducedMotion(window);

/// Text revealed `count` characters at a time; each step fades in for FRESH_FADE_STEPS of the
/// host's `--agent-motion-in` from `born`.
export type Reveal = { id: number; count: number; born: number };
/// How many of the host's `--agent-motion-in` steps the fade of newly revealed text runs
/// (conversation.css `.cv-fresh` on `--agent-motion-fresh`, which runs the same): Claude Code's
/// `[data-transcript-new]` fade, 400 ms ease-out, ten thirds of the 120 ms step (Leo, 2026-11-25:
/// "have more fading as messages fade and come in. like the claude code ... you need to follow them
/// more closely"). It was one step (Leo, 2026-11-09: "cannot lag nor can they take long"); the words
/// still land where they rest at once, only their ink comes up over the fade.
export const FRESH_FADE_STEPS = 10 / 3;
/// How long newly revealed text keeps its fade (acp-streaming.md "Reveal animation"). `.cv-fresh`
/// runs FRESH_FADE_STEPS of the host's `--agent-motion-in`. The fallback matches the conversation
/// stylesheet's default. The host can change this token at runtime, so expiry reads it as spans are
/// retired instead of letting a fixed scale value outlive or cut short the CSS fade.
export const FADE_MS = MOTION_MS.micro * FRESH_FADE_STEPS;

function freshFadeMs(): number {
  if (typeof document === "undefined") return FADE_MS;
  try {
    // Kept per page and theme (motionTokens.ts): read each frame of a fade, the style read recalculated
    // the page's style after every commit that drew new text (a tool's output, 0.074 ms a record).
    // A look's own streamed-text fade (`--cmux-motion-stream`, cmux.agentPane.style/1) wins; unset it
    // reads as nothing (desktop.css declares it `initial`), so the host's fade-in times it, as `.cv-fresh` does.
    const look = motionToken(document.documentElement, "--cmux-motion-stream", document);
    const token = look.trim() ? look : motionToken(document.documentElement, "--agent-motion-in", document);
    const value = Number.parseFloat(token);
    if (!Number.isFinite(value) || value < 0) return FADE_MS;
    if (token.endsWith("ms")) return value * FRESH_FADE_STEPS;
    if (token.endsWith("s")) return value * 1000 * FRESH_FADE_STEPS;
  } catch {
    // A document without computed styles (SSR or a minimal test DOM) uses the stylesheet fallback.
  }
  return FADE_MS;
}

/// What shows of the reply: its first `length` characters of `text` (the text that was drawn), the
/// steps still fading in, and the time of the last step. `done` is whether the stream had ended.
type Shown = { text: string; done: boolean; length: number; fresh: Reveal[]; now: number };

/// The fade's length, read from the stylesheet by the frame loop (a style read in render would force
/// a style recalc on the commit that draws new text).
let fadeMs = FADE_MS;

/// One row's work for a display frame: true while it has more to show or a fade to drop.
type RevealTick = (now: number) => boolean;

/// The one clock every revealing row runs on (chat-instant-under-load.md, piece 4). One display frame
/// callback for the whole page, however many rows hold a last word or a fading step: each row advances
/// in it, React batches their state into one render and one commit, and the host's fade token is read
/// once a frame instead of once a row (a computed-style read each). It holds a frame only while some row
/// has work, and gives it back when none has. Before it, each row ran its own frame loop.
export const revealClock = {
  rows: new Set<RevealTick>(),
  handle: 0,
  /// Which requested frame is the clock's: a frame callback the clock no longer waits for (cancelled,
  /// or superseded) does nothing when it runs.
  frame: 0,
  /// The timer that does the frame's work when no frame comes (REVEAL_BACKSTOP_MS), and when the work
  /// last ran.
  backstop: undefined as unknown,
  ranAt: -Infinity,
  stopVisibility: undefined as (() => void) | undefined,
  watchVisibility(): void {
    if (this.stopVisibility || typeof document === "undefined" || typeof document.addEventListener !== "function") {
      return;
    }
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        this.pauseSchedule();
        if (this.rows.size) revealFrame(revealFrames.now());
      } else if (this.rows.size && !this.handle) {
        this.request();
      }
    }, document);
  },
  pauseSchedule(): void {
    if (this.handle) revealFrames.cancel(this.handle);
    this.handle = 0;
    this.frame += 1;
    if (this.backstop !== undefined) revealFrames.clear(this.backstop);
    this.backstop = undefined;
  },
  /// Runs `tick` from the next display frame on, until it returns false or is removed.
  add(tick: RevealTick): void {
    this.rows.add(tick);
    this.watchVisibility();
    if (!this.handle && !isPageHidden()) this.request();
  },
  /// Takes `tick` off the clock; the clock gives its frame back when no row is left.
  remove(tick: RevealTick): void {
    this.rows.delete(tick);
    if (!this.rows.size) this.stop();
  },
  has(tick: RevealTick): boolean {
    return this.rows.has(tick);
  },
  request(): void {
    if (isPageHidden()) return;
    const frame = (this.frame += 1);
    this.handle = revealFrames.request((now) => {
      if (frame === this.frame) revealFrame(now);
    });
    this.armBackstop(REVEAL_BACKSTOP_MS);
  },
  /// One timer for the whole clock, not one a frame: while frames do the work it waits out what is left
  /// of REVEAL_BACKSTOP_MS again; once none has for that long, it does the work itself.
  armBackstop(wait: number): void {
    if (this.backstop !== undefined || isPageHidden()) return;
    this.backstop = revealFrames.later(() => {
      this.backstop = undefined;
      if (!this.rows.size || isPageHidden()) return;
      const idle = revealFrames.now() - this.ranAt;
      if (idle < REVEAL_BACKSTOP_MS) this.armBackstop(REVEAL_BACKSTOP_MS - idle);
      else revealFrame(revealFrames.now());
    }, wait);
  },
  stop(): void {
    this.pauseSchedule();
    this.stopVisibility?.();
    this.stopVisibility = undefined;
  },
};

function revealFrame(now: number): void {
  const clock = revealClock;
  clock.handle = 0;
  clock.ranAt = revealFrames.now();
  fadeMs = freshFadeMs();
  try {
    // A row that throws leaves the clock (as its own loop stopped before); the rows after it stay on it.
    // A snapshot: a row added during this frame starts on the next one.
    for (const tick of Array.from(clock.rows)) {
      if (!clock.rows.has(tick)) continue;
      let more = false;
      try {
        more = tick(now);
      } finally {
        if (!more) clock.rows.delete(tick);
      }
    }
  } finally {
    if (clock.rows.size) {
      if (!clock.handle && !isPageHidden()) clock.request();
    } else clock.stop();
  }
}

/// The next `Shown` for `text`: all of it that has arrived, ending at a whole word while the stream
/// runs (wordEdge; `release` lets the last word show too), and the newly shown characters as one
/// fading step. Away (a hidden page), Reduce Motion and the `instant` streaming style show everything
/// with no fade; `lines` ends at a whole line instead of a whole word (streamingStyle.ts).
function nextShown(
  before: Shown,
  text: string,
  done: boolean,
  now: number,
  {
    reduce,
    away,
    release,
    id,
    style = "words",
  }: { reduce: boolean; away: boolean; release: boolean; id: () => number; style?: StreamingStyle },
): Shown {
  const kept = Math.min(before.length, text.length);
  if (reduce || away || style === "instant") return { text, done, length: text.length, fresh: [], now };
  const edge = style === "lines" ? lineEdge : wordEdge;
  const length = edge(text, text.length, done || release, kept);
  const fresh: Reveal[] = [];
  for (let i = 0; i < before.fresh.length; i += 1) {
    const step = before.fresh[i]!;
    if (now - step.born < fadeMs) fresh.push(step);
  }
  if (length > kept) fresh.push({ id: id(), count: length - kept, born: now });
  return { text, done, length, fresh, now: length > kept ? now : before.now };
}

/// The part of `text` to show, and the steps still fading in. Text shows in the commit that brings it,
/// which acpmux's snapshots make once per display frame (direct.ts `emitInFrame`): the reply's height
/// changes only when text arrives, and every streamed chunk draws the reply once. Newly shown text
/// fades in (`.cv-fresh`), an ink (colour) effect that never changes height. A pacer used to let text
/// through over the frames after it arrived (StreamReveal): each step grew the row again, and the row's
/// growth fed the follow chase (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, step 3).
/// A frame loop runs only to show a held last word once text stops arriving and to drop finished fades.
/// `style` is `agentPane.display.streaming` (streamingStyle.ts); `words`, the default, is the reveal above.
function createRevealIdGenerator() {
  let nextId = 0;
  return () => (nextId += 1);
}

export function useStreamReveal(
  text: string,
  streaming: boolean,
  style: StreamingStyle = "words",
  options?: { allowShrink?: boolean },
): { visible: string; fresh: Reveal[]; now: number } {
  const [reduce, setReduce] = useState(reducedMotion);
  const reduceRef = useRef(reduce);
  const [nextRevealId] = useState(createRevealIdGenerator);
  const allowShrink = options?.allowShrink === true;
  // Assistant text is append-only. A reconnect can briefly deliver a shorter prefix; keep the
  // last complete body on screen until the replacement page restores it, unless the caller
  // authoritatively trimmed a leaked trailer or hidden error chunk (`allowShrink`).
  const [knownText, setKnownText] = useState(text);
  if ((allowShrink || text.length >= knownText.length) && text !== knownText) setKnownText(text);
  const displayText = !allowShrink && text.length < knownText.length ? knownText : text;
  // Text there when the row mounts shows at once; only what arrives after it fades in.
  const [shown, setShown] = useState<Shown>(() => ({
    text: displayText,
    done: !streaming,
    length: displayText.length,
    fresh: [],
    now: 0,
  }));
  const done = !streaming;
  let current = shown;
  if (displayText !== shown.text || done !== shown.done) {
    // A completed historical row replaced by a fuller body (a page swap) is already settled: it
    // shows whole, never faded in as if it had just streamed.
    current =
      done && shown.done
        ? { text: displayText, done, length: displayText.length, fresh: [], now: shown.now }
        : nextShown(shown, displayText, done, revealFrames.now(), {
            reduce,
            away: pageAway(),
            release: false,
            id: nextRevealId,
            style,
          });
    // Set during render: React draws this component again before its children, so the reply's
    // Markdown renders once per chunk.
    setShown(current);
  }
  const latestStyle = useRef(style);
  const latest = useRef(current);
  useLayoutEffect(() => {
    reduceRef.current = reduce;
    latestStyle.current = style;
    latest.current = current;
  });
  // This row's work on the page's one reveal clock (revealClock), made once: while the last word is
  // held, or a step still fades, once a frame. It reads the latest state itself; a new chunk puts it
  // on the clock only when it is off.
  const [tick] = useState<RevealTick>(() => (now: number) => {
    const before = latest.current;
    let next = before;
    const held = before.length < before.text.length;
    const away = pageAway();
    if (away && (held || before.fresh.length > 0)) {
      next = { ...before, length: before.text.length, fresh: [] };
    } else if (held && now - before.now >= StreamReveal.stallMs) {
      // The last word counts as whole once text stops arriving: before a tool call it has no space
      // after it, and the agent may work on the call for seconds.
      next = nextShown(before, before.text, before.done, now, {
        reduce: reduceRef.current,
        away,
        release: true,
        id: nextRevealId,
        style: latestStyle.current,
      });
    } else if (before.fresh.length > 0) {
      // A finished fade's span goes in a commit that draws text anyway, or once every fade is done.
      let allExpired = true;
      for (let i = 0; i < before.fresh.length; i += 1) {
        if (now - before.fresh[i]!.born < fadeMs) {
          allExpired = false;
          break;
        }
      }
      if (allExpired) next = { ...before, fresh: [] };
    }
    if (next !== before) {
      latest.current = next;
      setShown(next);
    }
    return next.length < next.text.length || next.fresh.length > 0;
  });
  useLayoutEffect(() => {
    if (revealClock.has(tick)) return;
    if (current.length >= current.text.length && !current.fresh.length) return;
    revealClock.add(tick);
  });
  useLayoutEffect(() => () => revealClock.remove(tick), [tick]);
  // Reduce Motion can change while the row is mounted, and the stylesheet follows it at once.
  // Turned on, the whole reply shows now and no step is left fading; later text shows as it arrives
  // with no fade. Turned off, later text fades in again.
  useLayoutEffect(() => {
    const query = typeof window === "undefined" ? undefined : getMediaQuery(REDUCED_MOTION_QUERY, window);
    if (!query) return;
    const changed = () => {
      const on = query.matches;
      if (reduceRef.current === on) return;
      reduceRef.current = on;
      setReduce(on);
      if (!on) return;
      revealClock.remove(tick);
      const before = latest.current;
      if (before.length === before.text.length && !before.fresh.length) return;
      const next = { ...before, length: before.text.length, fresh: [] };
      latest.current = next;
      setShown(next);
    };
    changed();
    query.addEventListener("change", changed);
    return () => query.removeEventListener("change", changed);
  }, [tick]);
  return {
    visible: displayText.slice(0, Math.min(current.length, displayText.length)),
    fresh: current.fresh,
    now: current.now,
  };
}
