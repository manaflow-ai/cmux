// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A send and a fast streamed reply as the agent pane draws them (App.tsx), for the 120 Hz motion
// check (send-stream-motion.test.ts). Leo, 2026-11-07: "When it comes to sending messages, I feel
// like the jump, the jolt is a bit too jarring ... the way the messages actually stream through ...
// can be made a lot smoother ... what is satisfying at 120 hertz? That's what we want to aim at."
//
// The real VirtualTranscript over a chat's history, followed at its latest row, with a stand-in for
// the docked composer (as streaming-text.harness.tsx). `run()` plays one scripted turn on timers:
// the reader sends (the composer card shrinks from three lines to one in the same commit), acpmux's
// echo brings the prompt row and the live line, then a Markdown reply streams at 24 characters
// every 16 ms and the turn ends with its summary.
//
// The page draws only when the test begins a frame (Chromium BeginFrame, one per 8.33 ms), so its
// frames are a 120 Hz display's. Each frame is sampled after layout, before paint (a ResizeObserver
// on a sentinel). URL params: `?arm=` picks the follow motion's arm, `?motion=off` the host's motion
// switch, `?clock=frames` makes timers follow drawn frames (frameClock.ts).
import "./frameClock";
import { useState } from "react";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "../../src/agent-session/acpmux/App";
import { loadHighlightedCode } from "../../src/agent-session/acpmux/conversation/codeBlockModel";
import { nextFrame } from "../../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../../src/agent-session/acpmux/model";
import { LIVE_THINKING, turnView } from "../../src/agent-session/acpmux/conversation/turns";
import { history, REPLY } from "../../src/agent-session/acpmux/conversation/streamingTextFixture";
import {
  ARRIVAL_QUIET_MS,
  CARD_DRAFT,
  CARD_EMPTY,
  playScriptedTurn,
  SCRIPTED_ANSWER_ID as ANSWER_ID,
  SCRIPTED_PROMPT_ID,
  TOGGLE_CALL_ID,
  type ScriptedTurn,
} from "../../src/agent-session/acpmux/conversation/scriptedTurn";
import "../../src/pages/shared/desktop.css";
import "../../src/ui/popupSurface.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "katex/dist/katex.min.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";
import "../../src/agent-session/acpmux/chips/chips.css";
import "../../src/agent-session/acpmux/composerControls.css";
import "../../src/agent-session/acpmux/composerStates.css";
import "../../src/agent-session/acpmux/bottomStack.css";
import "../../src/agent-session/acpmux/markdownField.css";
import { TRANSCRIPT_ROW } from "../../src/agent-session/acpmux/transcriptSelectors";

const query = new URLSearchParams(location.search);
const arm = query.get("arm");
// `liveTurnWork=runs`: arm of live-turn-work for a finished run in a running turn
// (test/support/liveTurnRuns.ts). Read at load, before an init script can run.
const liveTurnWork = query.get("liveTurnWork");
if (arm || liveTurnWork)
  globalThis.cmuxExperiments = {
    ...(arm ? { "follow-motion": arm } : {}),
    ...(liveTurnWork ? { "live-turn-work": liveTurnWork } : {}),
  };
// Measure the motion itself: a loaded runner never turns minimal motion on (frameBudget.ts
// FULL_MOTION), unless `?budget=on` asks for the product's budget.
if (query.get("budget") !== "on") document.documentElement.setAttribute("data-chat-motion", "full");
else Object.assign(window, { cmuxFrameBudget: "on" });
if (query.get("motion") === "off") {
  document.documentElement.dataset.agentMotion = "off";
  document.documentElement.dataset.cmuxMotion = "off";
}

const expanded = new Set<string>();
/// `?family=claude`: the harness family, which picks how a finished turn folds (turnFoldStyle.ts).
const agentFamily = query.get("family") ?? undefined;
/// `?history=N`: N finished turns of history (three rows each), 7 by default.
const historyTurns = Number(query.get("history")) || undefined;

type PaneState = { rows: AcpmuxRow[]; working: boolean; sends: number; card: number };
let show: (next: Partial<PaneState>) => void = () => {};

function Pane() {
  const [state, setState] = useState<PaneState>({
    rows: history(historyTurns),
    working: false,
    sends: 0,
    card: CARD_DRAFT,
  });
  const [dock, setDock] = useState<HTMLElement | null>(null);
  show = (next) => setState((now) => ({ ...now, ...next }));
  return (
    <div className="acpmux-shell">
      <div className="acpmux-main" data-dock="float">
        <div className="acpmux-stage">
          <header className="acpmux-header" />
          <VirtualTranscript
            rows={turnView(state.rows, expanded, { working: state.working, agentFamily })}
            sessionId="send-stream-motion"
            working={state.working}
            sends={state.sends}
            jumpButton
            dock={dock}
            onToggleActivity={() => {}}
            expanded={expanded}
          />
        </div>
        <div ref={setDock} className="acpmux-dock">
          <form className="acpmux-composer" onSubmit={(event) => event.preventDefault()}>
            <div className="acpmux-composer-strip-placeholder" />
            <div className="acpmux-composer-box" style={{ height: state.card }} />
          </form>
        </div>
      </div>
    </div>
  );
}

const root = document.getElementById("root")!;
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
createRoot(root).render(<Pane />);

/// The step of the scripted turn a frame was drawn in.
export type Phase = string;
export type Sample = {
  /// The frame's time (rAF), ms.
  t: number;
  phase: Phase;
  /// The thread's visual top in the viewport, px (scroll and translate both move it).
  top: number;
  /// The follow motion's translate on the thread, px (how far drawn rows trail layout).
  lag: number;
  scrollTop: number;
  /// The live line's gap under the nearest drawn row above it, px (NaN: no live line drawn).
  liveGap?: number;
  liveRows?: string;
  /// Scroll offset's distance from the scroller's end, px.
  fromEnd: number;
  /// How far the reply's newest line ends over the composer card's top, px (negative: under).
  tail: number;
  /// The reply's drawn text this frame, in characters.
  length: number;
  /// With `?rows=1` (turn-transition-jumps.test.ts): every mounted row.
  rows?: RowSample[];
  /// With `?rows=1`: the composer card's top in the viewport, px.
  composer?: number;
  /// With `?rows=1`: the scroller's lower edge in the viewport, px.
  viewBottom?: number;
  /// With `?rows=1`, once the tool-toggle call is drawn: its line's top (px), whether it is open,
  /// and its details' top and height this frame (0 when none).
  line?: { top: number; open: boolean; bodyTop: number; body: number };
  /// When the frame's step began (the scripted event naming it, page clock), ms.
  eventAt: number;
  /// When the reader's scripted wheel landed (`run`'s `wheel`), ms.
  wheeledAt?: number;
  /// When the reader scrolled back to the latest row (`wheel.backMs`), ms.
  backAt?: number;
  /// Finite animations running this frame in the transcript (a looping shimmer is no motion).
  animations: number;
  /// Animations started since the run began (CSS and Web Animations), cumulative.
  started: number;
  /// The newest reply row's text box, by row id, and its top in the viewport as painted this
  /// frame (px). A fold above it moves it as a scroll does.
  reader?: { id: string; top: number };
};

/// One drawn row: its id, viewport box, ink opacity (row and presentation child) and whether an
/// animation runs on or inside it.
export type RowSample = {
  id: string;
  top: number;
  height: number;
  opacity: number;
  animating: boolean;
  /// Whether the row's box crosses the scroller's view.
  inView: boolean;
  /// Whether a finite animation runs on or inside it (a looping shimmer is not counted).
  moving: boolean;
  /// The row's first words, for the report.
  text: string;
  /// The row's top in the thread's layout, px, without translate.
  layoutTop?: number;
  /// How far a translate (a fold's or glide's) draws the row from its layout, px.
  offset?: number;
  /// How much of the row's foot a clip-path cuts (bottom inset), px; 0 with none.
  clip?: number;
};

/// The bottom inset of a computed `clip-path: inset(...)`, px (0 for none or another shape). The
/// computed value drops repeated sides: one to four lengths, as a margin has.
function bottomInset(clipPath: string): number {
  const inside = /^inset\(([^)]*)\)/.exec(clipPath)?.[1];
  if (!inside) return 0;
  const sides = inside.trim().split(/\s+/);
  return Math.max(0, Number.parseFloat(sides[2] ?? sides[0] ?? "") || 0);
}

const sampleRows = query.get("rows") === "1";
/// `?rows=end` (send-stream-motion.test.ts): rows only from the turn's end on, on the frame's one
/// sampler; the frame before the end gets its rows as the end step begins.
const rowsAtEnd = query.get("rows") === "end";
const endPhase = (name: string) => name === "end" || name === "after";
// `?tailGlide=`: how rows under a change move (tailGlide.ts looks).
const tailLook = query.get("tailGlide");
if (tailLook) document.documentElement.setAttribute("data-tail-glide", tailLook);
// `?liveSwap=`: how the live line hands its words to a call (conversation.css `data-live-swap`).
const liveSwap = query.get("liveSwap");
if (liveSwap) document.body.setAttribute("data-live-swap", liveSwap);
// `?liveEdge=`: where the live line clips its rolling words (conversation.css `data-live-edge`).
const liveEdge = query.get("liveEdge");
if (liveEdge) document.body.setAttribute("data-live-edge", liveEdge);
// `?foldLook=`: how a reader's toggle folds (fold.ts FoldLook).
const foldLookParam = query.get("foldLook");
if (foldLookParam) document.documentElement.setAttribute("data-fold-look", foldLookParam);

/// The rows mounted this frame (RowSample's fields).
function rowSamples(scroller: HTMLElement, thread: HTMLElement): RowSample[] {
  const view = scroller.getBoundingClientRect();
  const animated = new Set<Element>();
  const moving = new Set<Element>();
  for (const animation of document.getAnimations()) {
    if (animation.playState !== "running") continue;
    const target = (animation.effect as KeyframeEffect | null)?.target;
    const row = target instanceof Element ? target.closest(".acpmux-row") : null;
    if (!row) continue;
    animated.add(row);
    if (finite(animation)) moving.add(row);
  }
  const out: RowSample[] = [];
  for (const row of scroller.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)) {
    const box = row.getBoundingClientRect();
    if (box.height === 0) continue;
    const style = getComputedStyle(row);
    let opacity = Number.parseFloat(style.opacity);
    const offset = style.translate === "none" ? 0 : Number.parseFloat(style.translate.split(" ")[1] ?? "") || 0;
    const inner =
      row.querySelector<HTMLElement>(".acpmux-row__message-presentation") ?? row.firstElementChild?.nextElementSibling;
    if (inner instanceof HTMLElement) opacity *= Number.parseFloat(getComputedStyle(inner).opacity);
    out.push({
      id: row.dataset.rowId!,
      top: box.top,
      height: box.height,
      opacity,
      animating: animated.has(row),
      moving: moving.has(row),
      inView: box.bottom > view.top && box.top < view.bottom,
      text: (row.textContent ?? "").replace(/\s+/g, " ").trim().slice(0, 48),
      layoutTop: row.offsetTop - (row.offsetParent === thread ? 0 : thread.offsetTop),
      offset,
      clip: bottomInset(style.clipPath),
    });
  }
  return out;
}

/// The tool-toggle call line and its details this frame (Sample `line`).
function lineSample(): Sample["line"] {
  const line = document.querySelector<HTMLElement>(`[data-tool-id="${TOGGLE_CALL_ID}"][aria-expanded]`);
  if (!line) return undefined;
  const body = line.closest(".acpmux-row")?.querySelector<HTMLElement>(".cv-anchored-collapse");
  const box = body?.getBoundingClientRect();
  return {
    top: line.getBoundingClientRect().top,
    open: line.getAttribute("aria-expanded") === "true",
    bodyTop: box?.top ?? 0,
    body: box?.height ?? 0,
  };
}

/// Whether an animation ends on its own (a looping shimmer never does).
const finite = (animation: Animation) => Number.isFinite(animation.effect?.getComputedTiming().endTime ?? Infinity);
/// Animations started since the run began: CSS animations and Web Animations.
let started = 0;
document.addEventListener("animationstart", () => (started += 1), true);
const animate = Element.prototype.animate;
Element.prototype.animate = function (this: Element, ...args: Parameters<Element["animate"]>) {
  started += 1;
  return animate.apply(this, args);
};

const samples: Sample[] = [];
let phase: Phase = "idle";
let eventAt = 0;
/// When the reader's scripted wheel landed (`run`'s `wheel`), page clock.
let wheeledAt: number | undefined;
/// When the reader scrolled back to the latest row (`run`'s `wheel.backMs`).
let backAt: number | undefined;
let sampling = false;

// The frame callback resizes a sentinel; its ResizeObserver runs after layout and every other
// frame callback (React commits, follow step), before paint.
const sentinel = document.createElement("div");
Object.assign(sentinel.style, { position: "fixed", left: "0", top: "0", height: "1px", visibility: "hidden" });
document.body.append(sentinel);
let frameAt = 0;
let toggle = false;
const sampleFrame = () => {
  if (!sampling) return;
  const thread = document.querySelector<HTMLElement>(".acpmux-thread");
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  if (!thread || !scroller) return;
  const lag = Number.parseFloat(getComputedStyle(thread).translate.split(" ")[1] ?? "") || 0;
  let length = 0;
  for (const answer of document.querySelectorAll<HTMLElement>(`.acpmux-row[data-row-id^="${ANSWER_ID}"] .cv-md`))
    length += answer.textContent?.length ?? 0;
  // The reply's newest drawn line over the composer card's top (the strip's held room is clear):
  // its last text's last line box.
  let bottom = Number.NaN;
  const answers = document.querySelectorAll<HTMLElement>(`.acpmux-row[data-row-id^="${ANSWER_ID}"] .cv-md`);
  const newest = answers[answers.length - 1];
  if (newest) {
    const walker = document.createTreeWalker(newest, NodeFilter.SHOW_TEXT);
    let text: Text | undefined;
    for (let node = walker.nextNode(); node; node = walker.nextNode())
      if (node.textContent?.trim()) text = node as Text;
    if (text) {
      const range = document.createRange();
      range.selectNodeContents(text);
      bottom = [...range.getClientRects()].filter((rect) => rect.height > 0).at(-1)?.bottom ?? Number.NaN;
    }
  }
  const dock = document.querySelector<HTMLElement>(".acpmux-composer-box")?.getBoundingClientRect().top ?? 0;
  const readerRow = newest?.closest<HTMLElement>(".acpmux-row");
  let liveGap = Number.NaN;
  const liveRow = document.querySelector<HTMLElement>('.acpmux-row[data-row-id="thinking-live"]');
  const liveBox = liveRow?.getBoundingClientRect();
  if (liveRow && liveBox && liveBox.height > 0) {
    let aboveBottom = -Infinity;
    for (const candidate of document.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")) {
      if (candidate === liveRow) continue;
      const rect = candidate.getBoundingClientRect();
      if (rect.height <= 0 || rect.bottom > liveBox.top + 0.5) continue;
      if (rect.bottom > aboveBottom) aboveBottom = rect.bottom;
    }
    if (Number.isFinite(aboveBottom)) liveGap = Math.round((liveBox.top - aboveBottom) * 10) / 10;
  }
  let liveRows: string | undefined;
  if (Number.isFinite(liveGap) && liveGap > 24.5 && liveBox) {
    liveRows = [...document.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")]
      .map((row) => {
        const rect = row.getBoundingClientRect();
        return `${row.dataset.rowId}:${Math.round(rect.top)}-${Math.round(rect.bottom)}`;
      })
      .slice(-8)
      .join(" ");
  }
  samples.push({
    ...(liveRows ? { liveRows } : {}),
    ...(newest &&
      readerRow?.dataset.rowId && { reader: { id: readerRow.dataset.rowId, top: newest.getBoundingClientRect().top } }),
    tail: dock - bottom,
    t: frameAt,
    phase,
    top: thread.getBoundingClientRect().top,
    lag,
    scrollTop: scroller.scrollTop,
    liveGap,
    fromEnd: scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop,
    length,
    eventAt,
    ...(wheeledAt !== undefined && { wheeledAt }),
    ...(backAt !== undefined && { backAt }),
    animations: document.getAnimations().filter((animation) => animation.playState === "running" && finite(animation))
      .length,
    started,
    ...((sampleRows || (rowsAtEnd && endPhase(phase))) && {
      rows: rowSamples(scroller, thread),
      composer: dock,
      viewBottom: scroller.getBoundingClientRect().bottom,
      line: lineSample(),
    }),
  });
};
// Row samples read rows as painted: this observer follows the transcript's own (made at mount),
// which places rows under a row that grew this frame.
if (!sampleRows) new ResizeObserver(sampleFrame).observe(sentinel);
let lateSampler: ResizeObserver | undefined;
/// `?load=N`: each frame's callback holds the main thread N ms, as a heavily loaded page does:
/// frames miss their wall-clock slots.
const loadMs = Number(query.get("load")) || 0;
const tick = (t: number) => {
  frameAt = t;
  if (loadMs > 0) {
    const until = performance.now() + loadMs;
    while (performance.now() < until) {
      // busy: the load
    }
  }
  toggle = !toggle;
  sentinel.style.width = toggle ? "2px" : "1px";
  requestAnimationFrame(tick);
};
requestAnimationFrame(tick);

/// Click `target` at its middle: press, release, click, so the transcript's press and click
/// handlers both see it (`moved`: px the pointer travels between press and release).
export function clickLine(target: HTMLElement, moved = 0) {
  const box = target.getBoundingClientRect();
  const x = box.left + Math.min(40, box.width / 2);
  const y = box.top + box.height / 2;
  const at = (dx: number) => ({ clientX: x + dx, clientY: y, button: 0, buttons: 1, bubbles: true, cancelable: true });
  target.dispatchEvent(new PointerEvent("pointerdown", { ...at(0), pointerType: "mouse", isPrimary: true }));
  target.dispatchEvent(new MouseEvent("mousedown", { ...at(0), detail: 1 }));
  if (moved) target.dispatchEvent(new PointerEvent("pointermove", { ...at(moved), pointerType: "mouse" }));
  target.dispatchEvent(
    new PointerEvent("pointerup", { ...at(moved), buttons: 0, pointerType: "mouse", isPrimary: true }),
  );
  target.dispatchEvent(new MouseEvent("mouseup", { ...at(moved), buttons: 0, detail: 1 }));
  target.dispatchEvent(new MouseEvent("click", { ...at(moved), buttons: 0, detail: 1 }));
}

/// Click the tool-toggle call's line (scriptedTurn.ts TOGGLE_CALL_ID), or drag 12 px across it.
const act = (action: "toggle" | "drag") => {
  const line = document.querySelector<HTMLElement>(`[data-tool-id="${TOGGLE_CALL_ID}"][aria-expanded]`);
  if (line) clickLine(line, action === "drag" ? 12 : 0);
  else console.warn("send-stream-motion: no line to toggle");
};

// fixed-wait: the harness's own pauses, each named where it waits
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

export type Scenario = ScriptedTurn;

/// Plays one scripted turn (conversation/scriptedTurn.ts); resolves with every sampled frame once
/// the view settled.
async function run({
  scenario = "send",
  chars = 24,
  everyMs = 16,
  settleMs = 800,
  wheel,
}: {
  scenario?: Scenario;
  chars?: number;
  everyMs?: number;
  settleMs?: number;
  /// The reader wheels up `px` px, `afterMs` after step `at` begins (row-arrival-settle.test.ts):
  /// a wheel event then its scroll in one task, as an uncancelled wheel scrolls. With `backMs`,
  /// they wheel back down to the latest row that long after (chat-scroll-back-still.test.ts).
  wheel?: { at: string; afterMs: number; px: number; backMs?: number };
}) {
  await loadHighlightedCode();
  // fixed-wait: the history's rows measure over the first frames
  await wait(400);
  samples.length = 0;
  started = 0;
  wheeledAt = undefined;
  backAt = undefined;
  if (sampleRows && !lateSampler) (lateSampler = new ResizeObserver(sampleFrame)).observe(sentinel);
  sampling = true;
  // fixed-wait: the frames before the turn are sampled as its rest
  await wait(100);
  // fixed-wait: the scripted turn is a socket's events on its own clock; the frames sampled are the measurement
  await playScriptedTurn(scenario, {
    show,
    frame: nextFrame,
    step: (name) => {
      phase = name;
      if (rowsAtEnd && name === "end" && sampling) {
        const last = samples.at(-1);
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        const thread = document.querySelector<HTMLElement>(".acpmux-thread");
        if (last && scroller && thread) last.rows = rowSamples(scroller, thread);
      }
      // A capture driving the page frame by frame (turn-end-stills.test.ts) hears each step.
      (window as unknown as { __onStep?: (name: string) => void }).__onStep?.(name);
      eventAt = performance.now();
      if (wheel?.at === name)
        // fixed-wait: the reader's wheel lands at a scripted point in the step's motion
        setTimeout(() => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          scroller.dispatchEvent(
            new WheelEvent("wheel", { deltaY: -wheel.px, deltaMode: 0, bubbles: true, cancelable: true }),
          );
          scroller.scrollTop -= wheel.px;
          wheeledAt = performance.now();
          if (wheel.backMs !== undefined)
            // fixed-wait: the reader reads where they wheeled to, then wheels back down
            setTimeout(() => {
              const end = scroller.scrollHeight - scroller.clientHeight;
              scroller.dispatchEvent(
                new WheelEvent("wheel", {
                  deltaY: end - scroller.scrollTop,
                  deltaMode: 0,
                  bubbles: true,
                  cancelable: true,
                }),
              );
              scroller.scrollTop = end;
              backAt = performance.now();
            }, wheel.backMs);
        }, wheel.afterMs);
    },
    chars,
    everyMs,
    historyTurns,
    act,
  });
  // fixed-wait: the reveal drains (StreamReveal.finishMs) before the stream counts as drawn
  await wait(400);
  phase = "after";
  // fixed-wait: the settle window is sampled for any move after the stream
  await wait(settleMs);
  sampling = false;
  return samples;
}

/// What `heldFold` did besides its frames, for the test's report.
export type HeldFold = {
  samples: Sample[];
  /// How far up the reader wheeled, px, and when (page clock, ms).
  px: number;
  wheeledAt: number;
  /// When the reader clicked the run's line, and the line then: words, box, whether it was
  /// closed, and whether it is open at the end.
  clickedAt: number;
  line?: { text: string; top: number; bottom: number; closed: boolean; opened: boolean };
  /// The scroller's box and the composer card's top at the click, px.
  view: { top: number; bottom: number; composer: number };
  /// The turn's rows at the click, in thread order: id, top, height, first words.
  rows: string[];
};

/// How far under the view's end the wheel leaves the live line's foot, px: a small scroll up.
const HELD_FOOT_UNDER_PX = 24;

/// A reader opens a finished run while the running turn's live line is held (held-live-line-fold-
/// browser.test.ts). The turn arrives as socket events, as in scriptedTurn.ts (rows `put`, drawn
/// next frame, 24 characters every 16 ms): a reply streams, three calls run and finish in one row,
/// a longer reply streams, then after a rest one more call starts and, after another, finishes.
/// That call's row lands above the live line, so the follow chase draws the thread back and the
/// live line holds still (pinnedLiveLine.ts), as in chat-scroll-back-still's `arrive-tool`. 16 ms
/// into the chase the reader wheels up just far enough that the live line's foot goes under the
/// view's end, then clicks the first run's line, in view over the composer. No experiment arm is
/// set: the page draws the shipped look.
async function heldFold({ settleMs = 450 }: { settleMs?: number } = {}): Promise<HeldFold> {
  await loadHighlightedCode();
  // fixed-wait: the history's rows measure over the first frames
  await wait(400);
  samples.length = 0;
  started = 0;
  wheeledAt = undefined;
  backAt = undefined;
  if (sampleRows && !lateSampler) (lateSampler = new ResizeObserver(sampleFrame)).observe(sentinel);
  sampling = true;
  const base = history(historyTurns);
  // The turn happens after the chat was opened: a row from before the open never enters
  // (openBreakpoint.ts). Script times stay relative to its prompt at 100_000.
  const now = Date.now() - 100_000;
  const paragraphs = REPLY.split("\n\n");
  const prompt = {
    id: SCRIPTED_PROMPT_ID,
    version: 1,
    at: 100_000 + now,
    kind: "user",
    text: "Why does the relay fall over?",
  } as AcpmuxRow;
  /// The turn's rows after the prompt, by id in order; `emit` draws them next frame.
  const turn = new Map<string, AcpmuxRow>();
  let version = 0;
  let scheduled = false;
  const put = (row: Omit<AcpmuxRow, "version">) => {
    version += 1;
    turn.set(row.id, { ...row, at: row.at + now, version } as AcpmuxRow);
  };
  const emit = () => {
    if (scheduled) return;
    scheduled = true;
    nextFrame(() => {
      scheduled = false;
      show({ rows: [...base, prompt, ...turn.values()], working: true });
    });
  };
  const stream = async (id: string, at: number, source: string) => {
    for (let index = 0; index < source.length; index += 24) {
      put({ id, at, kind: "assistant", text: source.slice(0, index + 24), streaming: true });
      emit();
      // fixed-wait: the reply streams 24 characters every 16 ms, as `run`'s does
      await wait(16);
    }
    put({ id, at, kind: "assistant", text: source, streaming: false });
    emit();
  };
  type Call = { kind: "tool"; text: string; tool: { id: string; title: string; kind: string; status: string } };
  const call = (row: string, index: number, title: string, kind: string, status: string): Call => ({
    kind: "tool",
    text: title,
    tool: { id: `${row}-call-${index}`, title, kind, status },
  });
  const activity = (id: string, at: number, items: Call[]) =>
    ({
      id,
      at,
      kind: "activity",
      toolCount: items.length,
      items,
      streaming: items.some((item) => item.tool.status !== "completed"),
    }) as Omit<AcpmuxRow, "version">;
  const step = (name: string) => {
    phase = name;
    eventAt = performance.now();
  };
  // fixed-wait: the frames before the turn are sampled as its rest
  await wait(100);
  step("prompt");
  show({ rows: [...base, prompt], working: true, card: CARD_EMPTY });
  // fixed-wait: the scripted turn is a socket's events on its own clock; the frames sampled are the measurement
  await wait(300);
  step("stream");
  await stream(ANSWER_ID, 100_001, paragraphs[0]!);
  // The first run: each call starts, runs and finishes (scriptedTurn.ts `tool-group`).
  const first: [string, string][] = [
    ["Read relay.ts", "read"],
    ["Grep reconnect", "search"],
    ["Read socket.ts", "read"],
  ];
  const items: Call[] = [];
  for (const [index, [title, kind]] of first.entries()) {
    step(`call-${index + 1}`);
    items.push(call("held-run-a", index, title, kind, "in_progress"));
    put(activity("held-run-a", 100_002, [...items]));
    emit();
    // fixed-wait: the call runs
    await wait(200);
    items[index] = call("held-run-a", index, title, kind, "completed");
    put(activity("held-run-a", 100_002, [...items]));
    emit();
    // fixed-wait: the agent reads the result before its next call
    await wait(100);
  }
  // Two paragraphs: a reply to the reader, not a short note that joins neighboring runs
  // (turns.ts `mergeShortNotes`), and tall enough that the first run's line stays over the composer.
  step("segment");
  await stream(`${ANSWER_ID}-2`, 100_010, `${paragraphs[1]!}\n\n${paragraphs[0]!}`);
  // fixed-wait: every motion of the arrived rows ends before the next event, as an arrival turn's does
  await wait(ARRIVAL_QUIET_MS);
  step("begin");
  put(activity("held-run-b", 100_011, [call("held-run-b", 0, "Read retry.ts", "read", "in_progress")]));
  emit();
  // fixed-wait: the view rests before the call lands, as an arrival turn's does
  await wait(ARRIVAL_QUIET_MS);
  step("land");
  put(activity("held-run-b", 100_011, [call("held-run-b", 0, "Read retry.ts", "read", "completed")]));
  emit();
  // fixed-wait: the wheel lands 16 ms into the chase, as chat-scroll-back-still's does
  await wait(16);
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const live = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${LIVE_THINKING}"]`);
  const end = scroller.getBoundingClientRect().bottom;
  const px = Math.max(60, Math.ceil(end - (live?.getBoundingClientRect().bottom ?? end)) + HELD_FOOT_UNDER_PX);
  scroller.dispatchEvent(new WheelEvent("wheel", { deltaY: -px, deltaMode: 0, bubbles: true, cancelable: true }));
  scroller.scrollTop -= px;
  wheeledAt = performance.now();
  step("wheel");
  // fixed-wait: the reader reads before clicking; the click, fold and frames after it all come
  // before input goes quiet (userScroll.ts USER_SCROLL_INTENT_MS, 1 s)
  await wait(200);
  step("click");
  const view = scroller.getBoundingClientRect();
  // The topmost closed run line that the reader sees whole.
  const closed = [...document.querySelectorAll<HTMLElement>(".acpmux-row button[data-tool-run]")]
    .filter((each) => each.getAttribute("aria-expanded") === "false" && each.getBoundingClientRect().top >= view.top)
    .sort((a, b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top);
  const line = closed[0];
  const box = line?.getBoundingClientRect();
  const out: HeldFold = {
    samples,
    px,
    wheeledAt,
    clickedAt: performance.now(),
    ...(line &&
      box && {
        line: { text: (line.textContent ?? "").trim(), top: box.top, bottom: box.bottom, closed: true, opened: false },
      }),
    view: {
      top: view.top,
      bottom: view.bottom,
      composer: document.querySelector<HTMLElement>(".acpmux-composer-box")?.getBoundingClientRect().top ?? 0,
    },
    rows: [...scroller.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)]
      .map((row) => ({ row, at: row.getBoundingClientRect() }))
      .sort((a, b) => a.at.top - b.at.top)
      .slice(-8)
      .map(
        ({ row, at }) =>
          `${row.dataset.rowId} top ${at.top.toFixed(1)} height ${at.height.toFixed(1)} "${(row.textContent ?? "").replace(/\s+/g, " ").trim().slice(0, 32)}"`,
      ),
  };
  if (line) clickLine(line);
  // fixed-wait: the fold plays and the rows rest; the frames sampled are the measurement
  await wait(settleMs);
  step("after");
  // fixed-wait: the rest after the fold is sampled
  await wait(150);
  sampling = false;
  if (out.line && line) out.line.opened = line.isConnected && line.getAttribute("aria-expanded") === "true";
  return out;
}

(window as unknown as { __sendStream: { run: typeof run; heldFold: typeof heldFold } }).__sendStream = {
  run,
  heldFold,
};
