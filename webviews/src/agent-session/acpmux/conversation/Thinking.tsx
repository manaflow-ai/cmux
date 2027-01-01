// "Thinking 4s": a running turn before its first output, with the time since the prompt (`since`),
// ticking each second. No mark blinks before it (Leo, 2026-10-20: "have we removed this yet");
// the word carries the motion: a theme-accent light band sweeps across it (`is-shimmer`,
// conversation.css), still under Reduce Motion and the static status look. Before the turn, while
// the prompt waits for its agent, the line already reads "Thinking" with no start status and no
// Cancel (Leo, 2026-11-01), so it keeps one place and look from send to first output (cx-ncc.58).
// Only the status is the live region. While the chat waits on the person (an ask above the
// composer, waitingOn.ts), the line says that instead, with no time, under the same sweep (Leo,
// 2026-11-22: all in the thinking spot glimmers), never "Thinking". Words only, in the line's own
// tone: no dot, no pill, as the question card's header (question/QuestionCard.tsx) draws "Needs your input".
import {
  type RefObject,
  useContext,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  useEffect,
  useReducer,
} from "react";
import { Tooltip } from "../../../ui/Tooltip";
import { hasResizeObserver, observeElementResizeBatch } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { motionMode } from "../../../ui/motion/motionMode";
import { motionToken } from "../../../ui/motion/motionTokens";
import { experimentArm } from "../../../experiments/experiment";
import { usePaneLanguage, useT } from "../i18n";
import { AgentNamesContext } from "./agentNames";
import { agentStartLook } from "./agentStart.experiment";
import { compactingLine } from "./compactingLine.experiment";
import { liveLineTimes } from "./liveLineTimes.experiment";
import { oneRowPerCall } from "./oneRowPerCall.experiment";
import { Spinner } from "./icons";
import { RunningTime } from "./RunningTime";
import { BackgroundHint } from "./BackgroundHint";
import { useSubsessionInfo } from "../subagents/subsessions";
import { LiveShimmer } from "./LiveShimmer";
import { WaitingWords } from "./WaitingWords";
import { ThinkingGlyph } from "./ThinkingGlyph";
import { JumpDots } from "./JumpDots";
import { useThinkingLook } from "./thinkingLook";
import { Slot } from "../../../slots/Slot";
import { slotVariant, useSlotVariant } from "../../../slots/registry";
import { thinkingIndicatorSlot, type ThinkingIndicatorProps } from "../../../slots/thinkingIndicator";
import { DefaultThinkingIndicator } from "../../../slots/thinkingIndicator/DefaultThinkingIndicator";
import { formatDuration, spanDuration } from "./turns";
import { WaitingOnContext } from "./waitingOn";
import { LiveLinkLine } from "./LiveLinkLine";
import { LiveReconnectingContext } from "./reconnectingLine";
import { usePageNow as useTicking } from "../../../ui/pageClock";
import { WorkingCountsContext, workingParts } from "./workingForModel";
import { motionAllowed } from "../subagents/trayMotionModel";
import { verbLeads } from "./toolVerbModel";
import { statusVerbAt, statusVerbLabels, useStatusVerbConfig } from "../statusVerbs";
import { thinkingVerb, ThinkingVerbsContext } from "./thinkingVerbs";
import type { AcpmuxCompaction, AcpmuxTurnRetry } from "../model";
import { retryParts, retryQuietMs, SILENT_MS, WRITING_MS, liveLead } from "./thinkingModel";
import { useConnectionQuietFrom } from "../../../ui/lasting";
import { CACHE_EXPIRY_REASON } from "./cacheCompaction";
import type { LiveLinePulse } from "./liveLinePulse";
import { useAgentSignature } from "./agentSignatureModel";
import { AgentSignature } from "./AgentSignature";
import { type LiveWait, subagentsLabel, waitingLabel } from "./liveWait";
import { useLiveLineTokens } from "./liveLineTokens";
import { TurnTokens } from "./TurnTokens";
import { workingTokens } from "./turnTokensModel";
import "../../../ui/motion/motion.css";
/// False while `key` changed within the last `ms`, true once it held still that long (or is none).
/// `since`, when known, is when the key's text was written: a key already that old at mount is quiet
/// from the first frame instead of counting `ms` from the mount.
/// `pulse`, on the transcript's live line, moves the key per chunk without a draw (liveLinePulse.ts):
/// the line draws only when it turns quiet or a chunk ends its quiet.
function useQuiet(
  key: string | undefined,
  ms: number,
  since?: number,
  now: () => number = Date.now,
  pulse?: LiveLinePulse,
): boolean {
  const age = () => (since === undefined ? 0 : Math.max(0, now() - since));
  const [quiet, setQuiet] = useState(() => key === undefined || age() >= ms);
  // The key at mount: only it is timed from `since`; a later key just moved.
  const mounted = useRef(key);
  // The newest key heard, from props or the pulse, and when its window ends. A draw bringing a key
  // the pulse already brought keeps that window: it is no new chunk.
  const latest = useRef<{ key: string; until: number } | undefined>(undefined);
  // The first streamed chunk inserts the answer and changes `key` in the same commit. A layout
  // effect makes the line read "Writing" before paint, not one frame of "Thinking" under the first
  // token. The timer stays an ordinary effect so it never blocks layout.
  useLayoutEffect(() => {
    if (key === undefined) {
      latest.current = undefined;
      setQuiet(true);
      return;
    }
    // The window ends `ms` after the key last moved. The timer rechecks when it fires, so a chunk
    // heard meanwhile only moves this, never a timer.
    if (latest.current?.key !== key)
      latest.current = { key, until: now() + (key === mounted.current ? ms - age() : ms) };
    const span = latest.current;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const settle = () => {
      const left = span.until - now();
      timer = undefined;
      if (left > 0) timer = setTimeout(settle, left);
      else setQuiet(true);
    };
    if (span.until <= now()) setQuiet(true);
    else {
      setQuiet(false);
      timer = setTimeout(settle, span.until - now());
    }
    const off = pulse?.subscribe(() => {
      const moved = pulse.line()?.quietKey;
      if (moved === undefined || moved === span.key) return;
      span.key = moved;
      span.until = now() + ms;
      setQuiet(false);
      if (timer === undefined) settle();
    });
    return () => {
      off?.();
      if (timer !== undefined) clearTimeout(timer);
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `since` only seeds the mounted key
  }, [key, ms, pulse]);
  return quiet;
}

/// When the transcript's live line last heard anything, to the next whole second, for events heard
/// without a draw (liveLinePulse.ts `heard`); undefined off the transcript. It draws the line at
/// most once a second while events stream, and at once when a silent line hears one.
function useHeardPulse(pulse: LiveLinePulse | undefined): number | undefined {
  const heard = () => pulse?.heard();
  return useSyncExternalStore(pulse?.subscribe ?? noSubscription, heard, heard);
}
const noSubscription = () => () => {};

/// When `key` last changed while mounted (on `now`'s clock), or undefined while it is still the
/// mount key: for what carries no time of its own (streamed chunks, a derived state).
/// `earlier` says when a key was already heard without a draw (the live line's pulse): a draw
/// bringing it late takes that time, or none, never the draw's.
function useChangedAt(
  key: string | undefined,
  now: () => number,
  earlier?: (key: string | undefined) => number | null | undefined,
): number | undefined {
  const [seen, setSeen] = useState<{ key: string | undefined; at?: number }>({ key });
  if (seen.key === key) return seen.at;
  const before = earlier?.(key);
  const next = { key, at: before === undefined ? now() : (before ?? undefined) };
  setSeen(next);
  return next.at;
}

/// The words the live line said before its latest change, and how many changes it has rolled.
type Roll = {
  key?: string;
  label: string;
  lead?: { lead: string; rest: string };
  turns: number;
  out?: Roll;
  /// What followed the words when they rolled out: time and counts ("1m · 1.7K tokens").
  tail?: string;
};

/// What the line says, from props: a change of any rolls the line (`useRoll`). Clocks, counts and
/// pulse are not here; they continue under whichever words show.
const SAYS = [
  "starting",
  "doing",
  "doingAt",
  "doingShell",
  "sendTo",
  "sendSession",
  "draft",
  "done",
  "call",
  "doneMs",
  "liveState",
  "liveAgents",
  "liveAgentNames",
  "liveCompaction",
  "command",
  "retry",
] as const satisfies readonly (keyof ThinkingProps)[];
type Says = Pick<ThinkingProps, (typeof SAYS)[number]>;
type ThinkingProps = NonNullable<Parameters<typeof ThinkingLine>[0]>;

/// The least time one set of words stays on the line before the next replaces it, in full motion.
/// Quick message sends flipped the line between "Thinking", "Sending message to X" and a call many
/// times a second, flickering (Leo, 2026-11-25: "the sending messages in rapid succession is really
/// bad looking. it's just your tool call/thinking glimmer text rapidly flickering up with very
/// bad/nonexistent fade-in fade-out"). Words changing sooner wait for the dwell's end and roll once
/// to the latest; words returning to what shows roll nothing. At most three 80 ms rolls a second.
export const LINE_DWELL_MS = 320;

function sameNames(a?: readonly string[], b?: readonly string[]): boolean {
  return a === b || (!!a && !!b && a.length === b.length && a.every((name, i) => name === b[i]));
}

function sameSays(a: Says, b: ThinkingProps): boolean {
  return (
    (a.starting ?? false) === (b.starting ?? false) &&
    a.doing === b.doing &&
    (a.doingShell ?? false) === (b.doingShell ?? false) &&
    a.sendTo === b.sendTo &&
    a.sendSession === b.sendSession &&
    (a.draft ?? false) === (b.draft ?? false) &&
    (a.done ?? false) === (b.done ?? false) &&
    a.call === b.call &&
    a.liveState === b.liveState &&
    (a.liveAgents ?? 0) === (b.liveAgents ?? 0) &&
    sameNames(a.liveAgentNames, b.liveAgentNames) &&
    (a.command ?? false) === (b.command ?? false) &&
    (a.retry !== undefined) === (b.retry !== undefined)
  );
}

function rollsNothing(says: Says): boolean {
  return (says.starting ?? false) || says.retry !== undefined;
}

function pickSays(props: ThinkingProps): Says {
  const says: Partial<Record<keyof Says, unknown>> = {};
  for (const name of SAYS) says[name] = props[name];
  return says as Says;
}

/// The line's words held for `LINE_DWELL_MS` since they last changed (one timeout per held change,
/// cleared by the next). Reduced or no motion shows each change at once.
function useLineDwell(props: ThinkingProps): ThinkingProps {
  const clock = props.now ?? Date.now;
  // A wake since the shown words were set means their dwell ran out.
  const [woken, wake] = useReducer((n: number) => n + 1, 0);
  const [shown, setShown] = useState(() => ({ at: clock(), says: pickSays(props), woken }));
  let hold = false;
  if (!sameSays(shown.says, props)) {
    const at = clock();
    hold =
      !rollsNothing(props) &&
      !rollsNothing(shown.says) &&
      at - shown.at < LINE_DWELL_MS &&
      woken === shown.woken &&
      motionMode() === "full" &&
      document.documentElement.dataset.liveDwell !== "off";
    if (!hold) setShown({ at, says: pickSays(props), woken });
  }
  const since = shown.at;
  useEffect(() => {
    if (!hold) return undefined;
    let id: ReturnType<typeof setTimeout> | undefined;
    let ended = false;
    let stopVis = () => {};
    const clearTimer = () => {
      if (id !== undefined) {
        clearTimeout(id);
        id = undefined;
      }
    };
    const fire = () => {
      if (ended) return;
      ended = true;
      clearTimer();
      stopVis();
      wake();
    };
    const arm = () => {
      if (ended || id !== undefined || isPageHidden()) return;
      const left = Math.max(0, LINE_DWELL_MS - (clock() - since));
      if (left <= 0) {
        fire();
        return;
      }
      id = setTimeout(() => {
        id = undefined;
        fire();
      }, left);
    };
    stopVis = onPageVisibilityChange((hidden) => {
      if (ended) return;
      if (hidden) clearTimer();
      else arm();
    });
    arm();
    return () => {
      ended = true;
      clearTimer();
      stopVis();
    };
  }, [hold, since, woken, clock]);
  return hold ? { ...props, ...shown.says } : props;
}

/// A running turn's live line (`ThinkingLine`), its words held briefly so quick changes never flash.
export function Thinking(props: ThinkingProps = {}) {
  return <ThinkingLine {...useLineDwell(props)} />;
}

/// The live line rolls its words when they change (Leo, 2026-11-05, on another app's status line:
/// "this is quite good too how it animates the changing text!!! we need to have that!!! for
/// changing tool calls at the bottom"): the old words roll up and out of the line as the new roll in
/// from below, both opaque and clipped to the line (conversation.css `cv-roll-*`). `key` names what the line says; the playful verb's
/// own rotation keeps one key, so only a new call or state rolls. Undefined (the line waits on the
/// person, retries or shows a start look) rolls nothing, and neither do the first words after it.
///
/// The whole line rolls as one, its time and counts with its words (Leo, 2026-11-11, on "Thinking 1m
/// · 1.7K tokens" turning to "Sending a message 1m" and back to "Thinking 1m 5s · 2.5K tokens": "the
/// animation system is so borked and unintegrated"): the old line's tail as it was last drawn
/// (`drawn`, the last commit's) rolls out with its words, and the new tail rolls in with the new
/// words (`.cv-worked--live[data-roll]`), so no count pops off or on while the words roll.
function useRoll(key: string | undefined, label: string, lead: Roll["lead"], tail: string): Roll {
  // `drawn`: the tail these words were last drawn with, kept in the render that draws it, so a new
  // roll takes the old tail in the render that rolls. A layout effect would cost each tool call's
  // start or end a second commit (and a layout read) before paint.
  const [roll, setRoll] = useState<Roll & { drawn: string }>({ key, label, lead, turns: 0, drawn: tail });
  if (key !== roll.key) {
    const rolls = key !== undefined && roll.key !== undefined;
    const next = {
      key,
      label,
      lead,
      // Away clears the count too: words coming back draw no roll in.
      turns: key === undefined ? 0 : roll.turns + (rolls ? 1 : 0),
      // The old words roll out with the tail they were last drawn with.
      out: rolls
        ? { key: roll.key, label: roll.label, lead: roll.lead, turns: roll.turns, tail: roll.drawn }
        : undefined,
      drawn: tail,
    };
    setRoll(next);
    return next;
  }
  if (label !== roll.label || tail !== roll.drawn) {
    const next = { ...roll, label, lead, drawn: tail };
    setRoll(next);
    return next;
  }
  return roll;
}

/// Whether the live line's boxes may have moved since its last commit: the hooks below read layout
/// only then, never on a commit that changed nothing drawn, as each streamed chunk does. They move
/// when what the line draws changes (`drawn`: words, time, counts, look, compared as effect deps)
/// or its node is new, or when a box resizes with no commit (pane width, font, theme slot), which a
/// ResizeObserver on the line and its boxes marks for the next commit. Read in layout effects only,
/// after this hook's own.
/// The line's boxes as last observed (`useLineMoved`): watches the line's current boxes via the
/// shared per-window ResizeObserver hub from `connect` to its cleanup.
class LineBoxes {
  /// Whether the last commit's `check` found the boxes may have moved. Read in layout effects only.
  moved = true;
  private node: HTMLDivElement | undefined;
  private drawn: readonly unknown[] | undefined;
  private resized = false;
  private connected = false;
  private hiddenDirty = false;
  private stopVisibility: (() => void) | undefined;
  private visibilityDoc: Document | undefined;
  private watched = new Map<Element, () => void>();
  private boxes = new Map<Element, string>();
  /// The words' box (`output.cv-thinking`) width as the observer last reported it: the width they
  /// were drawn at, kept across a new box until its first report, read with no forced layout
  /// (`useRollOutWidth`). Undefined until a first report.
  wordsWidth: number | undefined;
  /// The counts' left offsets as last laid out, read in the observer's callback (layout is clean
  /// there) whenever a watched box reports (`useCountGlide`). Undefined until a first report.
  countLefts: number[] | undefined;

  /// Whether a ResizeObserver reports the boxes: then `wordsWidth` is theirs and nothing reads layout.
  get observing(): boolean {
    return this.connected && hasResizeObserver(this.node);
  }

  private readonly onResize = (entries: readonly ResizeObserverEntry[]) => {
    if (!this.connected) return;
    const hidden = this.node !== undefined && isPageHidden(this.node.ownerDocument);
    for (const entry of entries) {
      const box = entry.borderBoxSize?.[0];
      const inlineSize = box ? box.inlineSize : entry.contentRect.width;
      const blockSize = box ? box.blockSize : entry.contentRect.height;
      // Ignore hidden-tab 0x0 collapse while keeping real non-zero entry widths up to date.
      if (hidden && inlineSize <= 0 && blockSize <= 0) continue;
      const size = `${inlineSize}x${blockSize}`;
      const before = this.boxes.get(entry.target);
      this.boxes.set(entry.target, size);
      if (entry.target.matches("output.cv-thinking")) this.wordsWidth = inlineSize;
      // A box's first report is its size when observed, already read in that commit.
      if (before !== undefined && before !== size) this.resized = true;
    }
    if (!this.node) return;
    if (hidden) {
      this.hiddenDirty = true;
      return;
    }
    this.countLefts = readLefts(this.node);
  };

  private watchVisibility(doc: Document | undefined) {
    if (!this.connected || doc === this.visibilityDoc) return;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.visibilityDoc = doc;
    if (!doc) return;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (!this.connected || hidden || !this.hiddenDirty) return;
      this.hiddenDirty = false;
      this.resized = true;
      if (this.node) this.countLefts = readLefts(this.node);
    }, doc);
  }

  /// Connects the line to the shared observer for its life; the returned cleanup releases its boxes.
  connect(): () => void {
    this.connected = true;
    return () => {
      this.connected = false;
      this.hiddenDirty = false;
      this.stopVisibility?.();
      this.stopVisibility = undefined;
      this.visibilityDoc = undefined;
      for (const stop of this.watched.values()) stop();
      this.watched.clear();
      this.boxes = new Map();
      this.wordsWidth = undefined;
      this.countLefts = undefined;
      // A remount (Strict Mode's second pass) reads and observes again.
      this.drawn = undefined;
    };
  }

  /// This commit's check: sets `moved`, and re-observes the boxes when what the line draws changed.
  check(node: HTMLDivElement | undefined, drawn: readonly unknown[]) {
    const was = this.drawn;
    const changed =
      node !== this.node ||
      was === undefined ||
      was.length !== drawn.length ||
      drawn.some((value, index) => !Object.is(value, was[index]));
    this.moved = changed || this.resized;
    this.resized = false;
    this.node = node;
    this.drawn = drawn;
    if (changed) this.track(node);
  }

  /// Observe the line, its direct boxes (whose sizes place the counts) and the words' box; release
  /// those gone. Only while connected.
  private track(node: HTMLDivElement | undefined) {
    if (!this.connected) return;
    this.watchVisibility(node?.ownerDocument);
    const boxes = new Set<Element>();
    if (node && hasResizeObserver(node)) {
      boxes.add(node);
      for (const child of node.children) boxes.add(child);
      const words = node.querySelector("output.cv-thinking");
      if (words) boxes.add(words);
    }
    for (const [box, stop] of this.watched)
      if (!boxes.has(box)) {
        stop();
        this.watched.delete(box);
        this.boxes.delete(box);
      }
    for (const box of boxes)
      if (!this.watched.has(box)) this.watched.set(box, observeElementResizeBatch(box, this.onResize));
  }
}

/// Whether the live line's boxes may have moved since its last commit: the hooks below read layout
/// only then, never on a commit that changed nothing drawn, as each streamed chunk does. They move
/// when what the line draws changes (`drawn`: words, time, counts, look, compared as effect deps)
/// or its node is new, or when a box resizes with no commit (pane width, font, theme slot), which a
/// ResizeObserver marks for the next commit. Read `moved` in layout effects only, after this hook's own.
function useLineMoved(line: RefObject<HTMLDivElement | null>, drawn: readonly unknown[]): LineBoxes {
  const [boxes] = useState(() => new LineBoxes());
  // One observer for the line's life, disconnected on unmount.
  useLayoutEffect(() => boxes.connect(), [boxes]);
  useLayoutEffect(() => {
    boxes.check(line.current ?? undefined, drawn);
  });
  return boxes;
}

/// Old words roll out as drawn (review of cmux#41078): cut at their width (ellipsis and all), time
/// and counts where they sat, never the full words past it, set on the roll's copies in the commit
/// that makes them, before paint. The width is the words' box as the ResizeObserver last reported
/// it (`LineBoxes.wordsWidth`), so no commit forces a layout (Leo, 2026-11-26: "Why should non
/// visible thing even affect the renderer thread anyways?"): the old read cost 340 ms of forced
/// style and layout in a traced replay under load. Without an observer it reads the box once per
/// commit that moved it (`useLineMoved`).
function useRollOutWidth(line: RefObject<HTMLDivElement | null>, turns: number, moved: LineBoxes) {
  const drawn = useRef<{ turns: number; width?: number }>({ turns });
  useLayoutEffect(() => {
    const node = line.current;
    if (!node) return;
    const last = drawn.current;
    const observing = moved.observing;
    // Nothing drawn moved: the width read last still holds.
    if (turns === last.turns && (observing || !moved.moved)) return;
    if (turns !== last.turns) {
      // Observed, the words' last report is the width they were drawn at.
      const seen = observing ? moved.wordsWidth : last.width;
      const width = seen && seen > 0 ? seen : undefined;
      if (width !== undefined) {
        const px = `${width}px`;
        const words = node.querySelector<HTMLElement>(":scope .cv-roll-out");
        const tail = node.querySelector<HTMLElement>(":scope .cv-roll-out__tail");
        if (words) words.style.width = px;
        if (tail) tail.style.left = px;
      }
    }
    const width = observing
      ? undefined
      : node.querySelector<HTMLElement>("output.cv-thinking")?.getBoundingClientRect().width;
    drawn.current = { turns, width: width && width > 0 ? width : undefined };
  });
}

/// The line's counts glide to where their words leave them (Leo, 2026-11-11: "the animation system
/// is so borked and unintegrated"): a count moving sideways without a roll (time grows a digit,
/// words change width under one key) slides from where it was drawn, transform only, so it never
/// jumps. A roll moves it with the words (`useRoll`); the roll's gates stop this too.
function useCountGlide(line: RefObject<HTMLDivElement | null>, turns: number, moved: LineBoxes) {
  const drawn = useRef<{ turns: number; lefts: number[] }>({ turns, lefts: [] });
  useLayoutEffect(() => {
    const node = line.current;
    if (!node) return;
    // Nothing drawn moved: the counts sit where last read, so none glides.
    if (turns === drawn.current.turns && !moved.moved) return;
    // Observed, where counts were drawn is the observer's last report, and only a glide reads where
    // they land: a roll or motion off reads no layout.
    const reported = moved.observing ? moved.countLefts : undefined;
    const before = reported ? { turns: drawn.current.turns, lefts: reported } : drawn.current;
    const glides = before.turns === turns && motionAllowed(node) && countsMove(node);
    const lefts = glides || !reported ? readLefts(node) : [];
    drawn.current = { turns, lefts };
    if (!glides) return;
    const counts = [...node.querySelectorAll<HTMLElement>(":scope > .cv-worked__count")];
    counts.forEach((count, index) => {
      const from = before.lefts[index];
      const dx = from === undefined ? 0 : from - lefts[index]!;
      if (Math.abs(dx) < 0.5) return;
      count.animate([{ translate: `${dx}px 0` }, { translate: "0 0" }], {
        duration: arriveMs(node),
        easing: "cubic-bezier(0.2, 0, 0, 1)",
      });
    });
  });
}

/// The live line's counts' left offsets, read from layout.
function readLefts(node: HTMLDivElement): number[] {
  return [...node.querySelectorAll<HTMLElement>(":scope > .cv-worked__count")].map((count) => count.offsetLeft);
}

/// The same gates as the roll (conversation.css `cv-roll-*`).
function countsMove(node: Element): boolean {
  const root = node.ownerDocument.documentElement;
  const cmux = root.getAttribute("data-cmux-motion");
  return (
    cmux !== "off" &&
    cmux !== "reduced" &&
    root.getAttribute("data-agent-motion") !== "off" &&
    root.getAttribute("data-status-indicators") !== "static"
  );
}

/// The arrival step (`--agent-motion-arrive`), in ms.
function arriveMs(node: Element): number {
  const v = motionToken(node, "--agent-motion-arrive");
  const n = Number.parseFloat(v);
  return Number.isFinite(n) && (v.endsWith("ms") || v.endsWith("s")) ? (v.endsWith("ms") ? n : n * 1000) : 120;
}

/// `doing`, `doingAt`, `doingShell`, `draft`, `untimed`, `quietKey`: the Codex-style live line at the
/// bottom of a running turn (conversation/turns.ts `codexLiveTurn`), the turn's one live block, which
/// each step replaces in place: "Thinking 18s" (the turn's time), the call in flight ("bun test 13s", or what it says it does, "Run the
/// web tests 13s"), the latest finished step until the next starts (`done`, "Ran grep … 15s"), or
/// "Writing a command 9s" while the agent still writes the command (`draft`). With no call it names
/// what the turn does instead: "Waiting on 2 subagents", "Writing", else "Thinking" (`liveState`).
/// One turn clock follows every phase: "Using repo: repo grep 3m 2s", with no token count or mark
/// before it: the shimmer is its only working sign (Leo, 2026-11-03: "we don't want the claude
/// symbol ellipsis thing btw we just keep the shimmer ONLY"). Past the turn's first step
/// (`turnTotal`) that clock follows a finished step's own time after a dot ("2s · 4m"), so a long
/// wait never reads as that long a think or call. All shimmer. While text streams (`quietKey` moves) the
/// line stays where it is and reads "Writing": it never leaves and comes back mid-turn (Leo,
/// 2026-11-04: "it appears and disappears????").
/// The words inside the live line's `<output>`. The thinking indicator is a theme slot
/// (schemas/theme/slots.json `chat.thinkingIndicator`); a named step is the line's own. While the slot
/// draws cmux's default variant, both are ONE `LiveShimmer` here, so the shimmer band is one element
/// from "Thinking" through each step and back (test/transcript-live-line-continuous-browser.test.ts:
/// "one shimmer band from the first frame to the last"). `<Slot>` for the default at this place made
/// React mount a new band at each change between the two. A theme's own variant draws through `<Slot>`
/// (its error boundary, its own mark) and a step then mounts the line's shimmer in its place.
function LiveWords({
  decorative,
  lead,
  ...indicator
}: ThinkingIndicatorProps & { decorative: boolean; lead: Roll["lead"] }) {
  const selected = useSlotVariant(thinkingIndicatorSlot);
  const builtIn = slotVariant(thinkingIndicatorSlot, selected)?.component === DefaultThinkingIndicator;
  if (decorative && !builtIn) return <Slot slot={thinkingIndicatorSlot} props={indicator} />;
  return <LiveShimmer label={indicator.label} verbs={decorative ? indicator.verbs : undefined} lead={lead} />;
}

/// The one shimmer every status in the live spot draws with (conversation.css `.cv-thinking.is-shimmer`): thinking, steps, sending, waiting, writing, compaction, retry.
export const SHIMMER_CLASS = "is-shimmer";

function ThinkingLine({
  starting = false,
  since,
  now = Date.now,
  doing,
  activityDots = false,
  doingAt,
  doingShell = false,
  sendTo,
  sendSession,
  draft = false,
  done = false,
  call,
  doneMs,
  liveState,
  liveAgents = 0,
  liveAgentNames,
  liveCompaction,
  phaseAt,
  heardAt,
  heardKey,
  liveWait,
  waitAt,
  turnTotal = false,
  untimed = false,
  headed = false,
  verbKey,
  quietKey,
  quietAt,
  below = false,
  command = false,
  retry,
  retryAt,
  pulse,
  glyphTrigger = starting ? "turnStart" : "thinking",
}: {
  /// The prompt waits for its agent to start (harnessSwitch.ts).
  starting?: boolean;
  since?: number;
  now?: () => number;
  doing?: string;
  /// The live line draws working dots before its words (thinkingLook.ts `jumpButton: "dots"`).
  activityDots?: boolean;
  doingAt?: number;
  doingShell?: boolean;
  /// The call in flight sends a message to `sendTo` (sub-session `sendSession`, by name once listed): "Sending message to tests".
  sendTo?: string;
  sendSession?: string;
  draft?: boolean;
  /// `doing` is a finished step ("Ran grep …"). The transcript's live line no longer holds one (turns.ts `codexLiveTurn`); a host may.
  done?: boolean;
  /// The id of the call `doing` names (turns.ts `codexLiveTurn`): while unchanged, its words change in place ("Writing gen.py", "Wrote gen.py"); only the next call rolls in (oneRowPerCall.experiment.ts).
  call?: string;
  /// How long that finished step took: shown beside it with `turnTotal`.
  doneMs?: number;
  /// With no call named: waiting on `liveAgents` foreground subagents, writing a reply (turns.ts `codexLiveTurn`), or compacting (`liveCompaction` running, timed from `doingAt`). Otherwise "Thinking".
  liveState?: "subagents" | "writing" | "compacting";
  liveAgents?: number;
  /// The subagents' names (turns.ts `foregroundAgentNames`).
  liveAgentNames?: readonly string[];
  liveCompaction?: AcpmuxCompaction;
  /// "Thinking" past the first step: when this stretch began (turns.ts `liveClock`), and when the turn last heard anything (`heardAt`; `heardKey` changes every event); SILENT_MS of nothing reads "Waiting".
  phaseAt?: number;
  heardAt?: number;
  heardKey?: string;
  /// What a silent line waits on (liveWait.ts): "Waiting on the model after Read App.tsx", never a
  /// bare "Waiting" (Leo, 2026-11-22: "everything that goes in there write more detailed things than
  /// just waiting").
  liveWait?: LiveWait;
  /// "Waiting on N subagents": when that wait began (turns.ts `codexLiveTurn`); the time ticks from it or from when the line turned to the wait, whichever is later.
  waitAt?: number;
  /// Past the first step the clock reads as the turn's whole time ("2s · 4m"), after the finished step's own time if any.
  turnTotal?: boolean;
  untimed?: boolean;
  /// Under a running turn's "Working for" header (turns.ts): the header says what the chat waits on.
  headed?: boolean;
  /// The turn's prompt id: keeps one playful verb per turn when Rotate is on.
  verbKey?: string;
  quietKey?: string;
  /// When the reply `quietKey` names was written (turns.ts `codexLiveTurn`): one already quiet past WRITING_MS at mount reads "Thinking".
  quietAt?: number;
  /// The turn's last row (conversation/turns.ts): as tall as the footer that replaces it.
  below?: boolean;
  /// The call in flight is a command: the line offers ⌃B, since its own row (BackgroundHint.tsx) is not drawn while it runs.
  command?: boolean;
  /// The harness retries a failed model request (acpmux `turn_retrying`): the line says so (`retryParts`) after acpmux's bound (`retryQuietMs`).
  retry?: AcpmuxTurnRetry;
  /// When the retries began (`retryAt`, conversation/turns.ts `withRetry`): the bound counts from then, else from the line's first sight of the retry.
  retryAt?: number;
  /// The live line hears chunks and events here without a draw (liveLinePulse.ts).
  pulse?: LiveLinePulse;
  /// What a look's thinking glyph plays (thinkingGlyphModel.ts `glyphTrigger`).
  glyphTrigger?: string;
} = {}) {
  const t = useT();
  const thinkingGlyph = useThinkingLook().glyph;
  const waiting = useContext(WaitingOnContext);
  const reconnecting = useContext(LiveReconnectingContext);
  const { jumpButton } = useThinkingLook();
  const startLook = starting && !waiting && !reconnecting ? experimentArm(agentStartLook) : "thinking";
  // A reply paused only a moment is still being written; one silent longer is the agent thinking, reading "Thinking" (Leo, 2026-11-03).
  const stillWriting = !useQuiet(liveState === "writing" ? quietKey : undefined, WRITING_MS, quietAt, now, pulse);
  // Once the reply stops, nothing is timed until the next step: "Thinking" with no clock or tokens (Leo, 2026-11-12: "the thinking timer is overstaying its welome after you
  // just replied!"). The next call, thought or reply restores the clock.
  const replied = liveState === "writing" && !stillWriting;
  // The turn's time runs from the prompt across steps, never restarting at a call (Leo, 2026-11-01: "it should just keep going").
  const from = untimed || replied ? undefined : since;
  const timed = !waiting && !reconnecting && from !== undefined;
  // The clock also runs on a line with no time of its own (liveTurnClock.experiment.ts `top`) so it can say "Waiting".
  const listening = !waiting && !reconnecting && turnTotal && heardAt !== undefined && doing === undefined;
  const time = useTicking(timed || listening, now);
  const statusVerbConfig = useStatusVerbConfig();
  const thinkingVerbs = useContext(ThinkingVerbsContext);
  const verbs = useMemo(
    () => thinkingVerbs ?? statusVerbLabels(t, statusVerbConfig),
    [t, statusVerbConfig, thinkingVerbs],
  );
  const agentNames = useContext(AgentNamesContext);
  const sendName =
    useSubsessionInfo(sendSession)?.name ?? (sendSession ? agentNames.get(sendSession) : undefined) ?? sendTo;
  const waitsOnAgents = liveState === "subagents" && liveAgents > 0;
  const writing = liveState === "writing" && stillWriting;
  // A compaction has its own clock, never "Thinking" or a token count (Leo, 2026-11-07: "You're not thinking during this time. So it shouldn't be
  // labeled as thinking"). The look's arm sets it (compactingLine.experiment.ts).
  const compacting = doing === undefined && liveState === "compacting";
  const compactLook = compacting ? experimentArm(compactingLine) : undefined;
  const elapsedMs = timed ? Math.max(0, time - from) : 0;
  const turnVerb = thinkingVerb(thinkingVerbs, verbKey);
  // State is read live on the page's clock each second, not from the last event's kind: a turn past its first step silent for SILENT_MS says "Waiting" with time since last heard, never a stale "Thinking 683ms" (Leo,
  // 2026-11-12: "the whatever ms gets stuck and becomes false really quickly.... or else gets
  // stale?"). Last heard is the rows' latest dated moment or when a new event reached the line.
  const heardChanged = useChangedAt(
    heardKey,
    now,
    pulse && ((key) => (key !== undefined && pulse.line()?.heardKey === key ? (pulse.heard() ?? null) : undefined)),
  );
  const heardPulse = useHeardPulse(pulse);
  const heard = heardAt === undefined ? undefined : Math.max(heardAt, heardChanged ?? heardAt, heardPulse ?? heardAt);
  const thinkingNow = doing === undefined && !waitsOnAgents && !writing && !compacting;
  const silent = thinkingNow && listening && heard !== undefined && time - heard >= SILENT_MS;
  // How long it has heard nothing: the one time on a waiting line.
  const silentFor = silent && heard !== undefined ? formatDuration(Math.max(0, time - heard)) : undefined;
  // This stretch of thinking began when the rows say (`phaseAt`), or later when the line itself turned to Thinking.
  const stateChanged = useChangedAt(
    silent ? "waiting" : thinkingNow ? "thinking" : waitsOnAgents ? "subagents" : "other",
    now,
  );
  const thinkingFrom = phaseAt === undefined ? stateChanged : Math.max(phaseAt, stateChanged ?? phaseAt);
  // The subagent wait's own start: the turn's rows say when it began (`waitAt`), or later, when the
  // line itself turned to the wait. Never the prompt: a turn that worked 5m before it waited 2m reads
  // "Waiting on 1 subagent 2m" (Leo, 2026-11-20, on "waiting on one sub-agent for seven minutes and
  // 39 seconds").
  const waitFrom = waitAt === undefined ? stateChanged : Math.max(waitAt, stateChanged ?? waitAt);
  const decorative = thinkingNow && !silent;
  const idleLabel = compacting
    ? t(
        liveCompaction?.reason === "account_switch"
          ? "compaction.runningAccountSwitch"
          : liveCompaction?.reason === CACHE_EXPIRY_REASON
            ? "compaction.runningCacheExpiry"
            : "turn.live.compacting",
      )
    : waitsOnAgents
      ? subagentsLabel(t, liveAgents, liveAgentNames)
      : writing
        ? t("turn.live.writing")
        : silent
          ? waitingLabel(t, liveWait)
          : (turnVerb ??
            (statusVerbConfig.mode === "custom" ? statusVerbAt(elapsedMs, { mode: "custom", verbs }) : t("thinking")));
  const agentsTooltip =
    doing === undefined && !compacting && waitsOnAgents && liveAgentNames?.length
      ? liveAgentNames.join(", ")
      : undefined;
  const label =
    doing === undefined
      ? idleLabel
      : sendName !== undefined
        ? t("send.sending", { target: sendName })
        : doingShell
          ? doing
            ? done
              ? t("tools.ranCommand", { command: doing })
              : doing
            : draft
              ? t("tools.writingCommand")
              : done
                ? t("tools.ranUnnamed")
                : idleLabel
          : doing;
  const lead = doing === undefined ? undefined : liveLead(label, verbLeads(t), !doingShell && sendName === undefined);
  // A retry shows once it has lasted acpmux's bound (`retryQuietMs`); until then the line is unchanged.
  const retrying = useConnectionQuietFrom(retry !== undefined, retryAt, now, retry && retryQuietMs(retry));
  // A retry, reconnect or start look replaces the line's words: coming back rolls nothing.
  const away = waiting !== undefined || reconnecting !== undefined || retrying || startLook !== "thinking";
  const sameCall = call !== undefined && doing !== undefined && experimentArm(oneRowPerCall) === "morph";
  const turnTime = timed ? formatDuration(Math.max(0, time - from)) : undefined;
  // Past the first step a finished step's own time stands beside the label, and the turn's clock
  // follows it after a dot: "Ran grep -n x 2s · 15s" (Leo, 2026-11-03: "i think the "thinking"
  // accounting is also off pretty frequently"). With no own time the turn's clock stands beside the
  // label alone, "Waiting on 2 subagents 1h 24m", never after a dot, and no line says "total" (Leo,
  // 2026-11-04: "the total is redundant", "there's no point to say total", and on the dot's gap:
  // "same here it's annoying to look at"). The turn's clock stays its own element (`cv-worked__time`)
  // that keeps ticking from the prompt.
  const total = turnTotal && turnTime !== undefined;
  // Beside the label, never a clock restarting at a call (Leo, 2026-11-01:
  // "it should just keep going"): a finished step's start to end, time since this thinking began, or since a silent turn last heard ("Waiting 12s").
  const compactMs = compacting && timed && doingAt !== undefined ? Math.max(0, time - doingAt) : undefined;
  const ownMs = compacting
    ? compactLook === "turn"
      ? compactMs
      : undefined
    : doing === undefined
      ? silent && heard !== undefined
        ? Math.max(0, time - heard)
        : waitsOnAgents
          ? // A wait from the turn's start has the turn's clock alone, which is already the wait's.
            from === undefined || waitFrom === undefined || waitFrom - from < 1_000
            ? undefined
            : Math.max(0, time - waitFrom)
          : writing ||
              from === undefined ||
              thinkingFrom === undefined ||
              thinkingFrom - from < 1_000 ||
              time - thinkingFrom < 1_000
            ? undefined
            : time - thinkingFrom
      : done
        ? doneMs
        : undefined;
  // A finished step under a second shows milliseconds like its row ("856ms"), never "0s"; live clocks tick in whole seconds. Two bare durations are named: "step 3s · turn 21s" (Leo's capture,
  // 2026-11-07, of "python3 - <<'EOF' 3s · 21s · 549 tokens"; liveLineTimes.experiment.ts).
  const timesLook = experimentArm(liveLineTimes);
  const ownTime =
    timesLook !== "turn" && total && ownMs !== undefined
      ? compacting || doing === undefined
        ? formatDuration(ownMs)
        : spanDuration(t, ownMs)
      : undefined;
  // Only a finished step's time is named "step"; thinking and compaction clocks already read as theirs.
  const own =
    ownTime && timesLook === "labelled" && doing !== undefined ? t("turn.live.stepTime", { time: ownTime }) : ownTime;
  // "Thinking" with no own time stands beside the turn's clock alone, unnamed: "Thinking 1m 24s", never
  // "Thinking · turn 1m 24s" (Leo, 2026-11-09: "when thinking dont add the turn ... jsut remove the turn").
  // The turn's clock after an own time: named when labelled, only in the step time's tooltip on hover.
  const turnClock =
    own && turnTime && timesLook === "labelled" ? t("turn.live.turnTime", { time: turnTime }) : turnTime;
  const turnTitle = own && turnTime && timesLook === "hover" ? t("turn.live.turnTime", { time: turnTime }) : undefined;
  // The compaction's own clock alone (`own` arm), never the turn's.
  const elapsed = compacting
    ? compactLook === "own" && compactMs !== undefined
      ? formatDuration(compactMs)
      : compactLook === "turn"
        ? (own ?? turnTime)
        : undefined
    : silentFor !== undefined && own === undefined
      ? silentFor
      : waitsOnAgents && own === undefined && ownMs !== undefined
        ? // One clock (the `turn` look): beside "Waiting on 1 subagent" it is the wait's, not the turn's, which read 7m 39s for a two-minute wait (Leo, 2026-11-20).
          formatDuration(ownMs)
        : (own ?? turnTime);
  // What follows the time; the tray counts the running work.
  const counts = useContext(WorkingCountsContext);
  // The turn's tokens after its time when the look asks (liveLineTokens.ts): one count ("47.4K tokens") or output and input apart. Never on a wait.
  const tokensLook = useLiveLineTokens();
  const language = usePaneLanguage();
  const liveTokens = tokensLook !== "off" && !waiting && counts?.tokens ? counts.tokens : undefined;
  const liveSplit = tokensLook === "split" && liveTokens !== undefined ? counts?.split : undefined;
  // The chat's dot signature (appearance.agentSignature): undefined while off.
  const signature = useAgentSignature();
  const parts = counts && !waiting ? workingParts(counts) : [];
  // What follows the words, as text, for the old line's copy to roll out with them (`useRoll`).
  const tail = [
    elapsed,
    own && !waiting && timesLook !== "hover" ? turnClock : undefined,
    liveTokens !== undefined ? workingTokens(t, language, liveTokens) : undefined,
    ...parts.map((part) => part.label),
  ]
    .filter(Boolean)
    .join(" · ");
  const roll = useRoll(away ? undefined : decorative ? "" : sameCall ? `\u0000${call}` : label, label, lead, tail);
  const lineRef = useRef<HTMLDivElement>(null);
  // Every status here shimmers like "Thinking", waits and compaction looks too, no white special case (Leo, 2026-11-22: "the "waiting" also
  // shouldnt be special cased as white. all in the "thinking" spot should glimmer like that").
  // Below: everything that sizes or places the line's words; a streamed chunk changes none of it (`quietKey`, `heardKey` only time it).
  const moved = useLineMoved(lineRef, [
    below,
    waiting,
    decorative,
    compacting,
    label,
    lead?.lead,
    lead?.rest,
    verbs,
    elapsed,
    own,
    turnClock,
    timesLook,
    liveTokens,
    liveSplit?.output,
    tail,
    roll.out?.tail,
    command && !done && doing !== undefined ? doingAt : undefined,
  ]);
  useRollOutWidth(lineRef, roll.turns, moved);
  useCountGlide(lineRef, roll.turns, moved);
  // The question card already asks above the composer. Under a "Working for" header (`headed`, turns.ts) that already says what the chat waits on (WorkingFor.tsx), so the line omits it (Lucas,
  // 2026-11-28). With no header the line keeps the words. "Reconnecting…" likewise: the header says it (WorkingFor.tsx), so the line under it stays out.
  if (waiting === "question" || ((waiting || reconnecting) && headed)) return null;
  // The pane is not live-attached to the machine (kept mid-turn tail awaiting attach or a dropped
  // link): say "Reconnecting…" in the same box instead of ticking a fake "Waiting on the model"
  // timer. Waiting on the person still comes first.
  if (reconnecting && !waiting) {
    return (
      <div
        className={`cv-worked cv-worked--live${below ? " is-below" : ""}`}
        data-find-skip
        data-lead-slot
        data-reconnecting=""
      >
        <LiveLinkLine label={reconnecting} className="cv-thinking" />
      </div>
    );
  }
  // An unreachable model: one calm line in the line's own box so nothing moves when it starts or ends (Leo, 2026-11-03), unchanged between retries; failure, count and raw error are its tooltip (`retryParts`). Waiting on the person still comes first.
  if (retry && !waiting && retrying) {
    const parts = retryParts(t, retry);
    return (
      <div
        className={`cv-worked cv-worked--live${below ? " is-below" : ""}`}
        data-find-skip
        data-lead-slot
        data-retrying=""
        title={parts.detail}
      >
        <output className={`cv-thinking ${SHIMMER_CLASS} cv-retrying`}>
          <span className="cv-shimmer__row">
            <LiveShimmer label={parts.label} />
          </span>
        </output>
      </div>
    );
  }
  // The `silent` and `spinner` start looks keep the line's box (`.cv-worked`'s height) with no words.
  if (startLook !== "thinking")
    return (
      <div
        className={`cv-worked${below ? " is-below" : ""}${startLook === "silent" ? " is-quiet" : ""}`}
        data-find-skip
      >
        {startLook === "spinner" && <Spinner size={14} loading />}
      </div>
    );
  return (
    // `cv-worked--live`: words start on the icon column, no icon slot (conversation.css).
    <div
      ref={lineRef}
      className={`cv-worked cv-worked--live${below ? " is-below" : ""}`}
      data-find-skip
      data-compacting={compacting && !waiting ? "" : undefined}
      // The tail rolls with the words (conversation.css `cv-roll-*`) via the shared text roll (ui/motion/TextRoll.tsx, motion.css `data-text-roll`).
      data-roll={waiting || roll.turns === 0 ? undefined : roll.turns % 2 ? "odd" : "even"}
      data-text-roll-host=""
      data-text-roll={waiting || roll.turns === 0 ? undefined : roll.turns % 2 ? "odd" : "even"}
    >
      {waiting ? (
        <WaitingWords waiting={waiting} />
      ) : (
        <span className="cv-shimmer__row">
          {/* A look's thinking dots before the words (thinkingLook.ts `glyph`, unset by default). */}
          {thinkingGlyph && <ThinkingGlyph className="cv-thinking-glyph" doc={thinkingGlyph} trigger={glyphTrigger} />}
          {activityDots && jumpButton === "dots" && !done && <JumpDots inline />}
          {/* The words before, rolling out above: drawn from attributes, so no reader, Find or copy
              meets them twice (conversation.css `cv-roll-out`); keyed by the change, so each rolls. */}
          {roll.out && (
            <span
              key={roll.turns}
              className="cv-roll-out"
              aria-hidden="true"
              inert
              data-lead={roll.out.lead?.lead}
              data-text={roll.out.lead ? roll.out.lead.rest : roll.out.label}
              // Marks a copy whose time and counts roll out beside it (`cv-roll-out__tail`).
              data-tail={roll.out.tail ? `\u2002${roll.out.tail}` : undefined}
            />
          )}
          {roll.out?.tail && (
            // The old line's time and counts, placed after its words' drawn width.
            <span
              key={`tail-${roll.turns}`}
              className="cv-roll-out__tail"
              aria-hidden="true"
              inert
              data-tail={`\u2002${roll.out.tail}`}
            />
          )}
          {signature && <AgentSignature glyph={signature} />}
          {/* tooltip-allow: names the subagents when the line summarizes their count. */}
          <Tooltip label={agentsTooltip} disabled={!agentsTooltip}>
            <output
              className={`cv-thinking ${SHIMMER_CLASS}`}
              data-roll={roll.turns === 0 ? undefined : roll.turns % 2 ? "odd" : "even"}
              aria-label={decorative ? t("thinking") : undefined}
              aria-live={decorative ? "off" : undefined}
            >
              <LiveWords
                decorative={decorative}
                label={label}
                lead={lead}
                verbs={verbs}
                elapsed={elapsed}
                elapsedMs={elapsedMs}
              />
            </output>
          </Tooltip>
          {elapsed && (
            // tooltip-allow: a time; the tooltip is the one place the whole turn's time shows.
            <span className={own ? "cv-worked__own" : "cv-worked__time"} title={turnTitle}>
              {elapsed}
            </span>
          )}
          {/* With the turn's clock over the work ("Working for"), the line has no time of its own: a
              call running there counts how long it has run, from a few seconds on (RunningTime.tsx). */}
          {untimed && !elapsed && !done && !waiting && doing !== undefined && <RunningTime startedAt={doingAt} local />}
        </span>
      )}
      {own && !waiting && timesLook !== "hover" && (
        <span className="cv-worked__count cv-worked__total">
          <span className="cv-worked__sep" aria-hidden="true">
            ·
          </span>
          <span className="cv-worked__time">{turnClock}</span>
        </span>
      )}
      {liveTokens !== undefined && (
        <span className="cv-worked__count cv-worked__live-tokens">
          <span className="cv-worked__sep" aria-hidden="true">
            ·
          </span>
          <TurnTokens total={liveTokens} split={liveSplit} />
        </span>
      )}
      {parts.map((part) => (
        <span key={part.key} className="cv-worked__count">
          <span className="cv-worked__sep" aria-hidden="true">
            ·
          </span>
          <button type="button" className="cv-worked__open" onClick={part.open}>
            {part.label}
          </button>
        </span>
      ))}
      {/* Keyed by the call, so each command's hint waits its moment again. */}
      {command && !done && !waiting && doing !== undefined && <BackgroundHint key={doingAt} />}
    </div>
  );
}
