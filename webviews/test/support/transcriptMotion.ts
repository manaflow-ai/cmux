// The transcript's one motion detector (hq#18554 ask 3). Leo, 2026-11-22: "IT JUMPS ... DON'T JUMP / FIX
// THE ANIMATIONS / FIX THE LOGIC / AND / WHEN A TURN BY AN AGENT END / STOP ADDING DINGLEBERRIES OF TOOL
// CALLS ... THAT SHIFTS POORLY. IF IT NEEDS TO SHIFT, IT SHIFTS GRACEFULLY. THAT'S THE GOAL. / AND I
// SHOULDN'T HAVE TO KEEP IDENTIFYING THIS / MATHEMATICALLY, ALL OF THESE SHOULD BE FLAGGABLE".
//
// Page side (`defineTranscriptMotion`): every painted frame records the drawn box of each tracked element
// in view (rows, composer card, bottom dock, fold card), the scroller offset, running geometry animations
// (easing, length) and which elements were touched. Touched = DOM inside changed (node added/removed,
// text, non-`style` attribute) or it mounted. Like the popup recorder's attribution (popupStill.ts,
// cmux#49879) per element: input excuses only what it was given to, a step only the elements it changed.
// A move made by writing `style` from script is no touch; it is judged as a move. Inline `translate` or
// `transform` written by script on 3+ frames running is a script animation (the follow chase,
// followChase.ts): held elements count as animated, and the run is judged (`off-curve` if it turns back).
// A one-frame write (placement jump) is no animation.
//
// Node side (`transcriptMoves`, pure) flags, per frame:
// - `move`: an untouched element (this frame and the previous) with no animation drawn >1 px from its
//   previous position, after taking out the reader's own scroll (input).
// - `resize`: the same element's box changed >1 px in height or width.
// - `off-curve`: a geometry animation (transform, translate, height, clip) off the house easings
//   (motion/scale.generated.ts) or longer than MOTION_MS.large; or a script animation that turns back.
// - `offscreen-start`: any animation (transition, CSS animation, WAAPI, FLIP) started on a row whose path
//   (drawn to landing; a container's: its rows') misses the view. Seen later it is a half-state
//   (cmuxterm-hq docs/design/transcript-animation-rules.md, rule 1).
// - `scroll-start`: an animation started on a row while the reader scrolled (input within SCROLL_START_MS,
//   view moved), with no press/key on it and no new data: rows that mount, re-measure or are placed as
//   they scroll in draw in place (rules 2-4).
//   Leo, 2026-11-22: "i scroll down, some bullshit ABOVE folds...? and plays an animation!?"
// Each flag names the steps just before it (marks) and what grew beside it (cause).
//
// The layout-motion contract (handbook undeclared-layout-move; cmux#48683) is the same idea with declared
// moves; its judge is unmerged. Here no declaration is needed: every move is the touched element's own or
// rides a house-curve animation.
import { MAIN_DOCK } from "../../src/agent-session/acpmux/composerSelectors";
import { MOTION_EASE_OUT, MOTION_MS, MOTION_SETTLE, MOTION_SPRING } from "../../src/motion/scale.generated";
import { ARRIVAL_EASE } from "../../src/agent-session/acpmux/conversation/followChase";

/** A move or resize under this (px) in one frame is layout rounding. */
export const STILL_PX = 1;
/** A touch excuses its frame and the next (React commits, then layout reads it). */
export const TOUCH_FRAMES = 2;
/** The reader's input excuses their scroll this long (ms): wheel momentum, programmatic jump. */
export const INPUT_MS = 250;
/** The house curves (normalized): every geometry animation uses one. */
export const HOUSE_EASINGS = [MOTION_SETTLE, MOTION_EASE_OUT, MOTION_SPRING, ARRIVAL_EASE];
/** Ceiling of any house move (ms): "no house move outlasts the large step" (scale.generated.ts). */
export const HOUSE_MAX_MS = MOTION_MS.large;
/** Consecutive frames of script translate writes before it counts as an animation. */
export const SCRIPT_RUN_FRAMES = 3;

export type Box = [x: number, y: number, w: number, h: number];
export type MotionFrameRecord = {
  /** ms since recording started. */
  t: number;
  scrollTop: number;
  scrollHeight: number;
  clientHeight: number;
  /** Each tracked element drawn in view: key -> [box, kind]. */
  els: Record<string, [box: Box, kind: string]>;
  /** Keys touched since the last frame (DOM changed or mounted). */
  touched: string[];
  /** Keys a running geometry animation moves (itself or a holder). */
  animated: string[];
  /** Marks (steps, input) since the last frame. */
  marks: string[];
  /** Elements whose inline translate/transform script wrote since the last frame: id -> [y offset (px),
   * tracked keys it holds in view]. */
  driven?: Record<string, [y: number, keys: string[]]>;
};
/** Every animation that started inside the scroller, any property (the stray-motion judge). */
export type AnimationStart = {
  /** The tracked element holding the target (`row:ID`, or a fold copy's key), or `tag.class`. */
  target: string;
  /** `waapi` (Element.animate, a FLIP), `transition` or `css-animation`. */
  type: "waapi" | "transition" | "css-animation";
  /** Transition property, animation name, or keyframe properties. */
  what: string;
  /** The span the motion covers against the view's top (see `startSpan`), and the view's height (px). */
  top: number;
  bottom: number;
  view: number;
  frame: number;
  t: number;
  /** The holder mounted earlier in this recording, left, and is drawn again (virtualized remount). */
  remount?: boolean;
  /** Class of the animated element, when not the holder. */
  part?: string;
  /** Where `Element.animate` was called (first stack frames). */
  stack?: string;
};
export type AnimationSeen = {
  /** The animated element: a tracked key, or `tag.class` for a container (thread, stack). */
  target: string;
  properties: string[];
  duration: number;
  easing: string;
  /** Frame index first seen running. */
  frame: number;
};
export type MotionRecord = {
  frames: MotionFrameRecord[];
  animations: AnimationSeen[];
  inputs: number[];
  /** Every animation start inside the scroller (older records have none). */
  starts?: AnimationStart[];
  /** Presses and keys with the tracked element they hit: [t, key]. */
  aimed?: [t: number, key: string][];
  /** When each row's data last came or changed, from the harness's `rows(list)`: key -> t. */
  arrived?: Record<string, number>;
};

export type TranscriptMotionOptions = {
  scroller: string;
  /** Selectors of tracked elements; each match is keyed by `data-row-id` or a stable id. */
  tracked: { selector: string; kind: string; key?: string }[];
};

/** What the transcript tracks: rows, composer card and dock, fold card. */
export const TRANSCRIPT_MOTION: TranscriptMotionOptions = {
  scroller: ".acpmux-scroll",
  tracked: [
    { selector: ".acpmux-thread > .acpmux-row", kind: "row" },
    { selector: ".acpmux-thread > .acpmux-fold-card", kind: "fold-card", key: "fold-card" },
    { selector: MAIN_DOCK, kind: "dock", key: "dock" },
    { selector: ".acpmux-composer-box", kind: "composer", key: "composer" },
  ],
};

declare global {
  interface Window {
    __transcriptMotion?: {
      start(): void;
      stop(): MotionRecord;
      /** A step landed, or reader input (`input`, `input:...`). */
      mark(label: string): void;
      /** Row ids the chat has after a step, so a row's data arrival is known. */
      rows?(list: readonly (string | readonly [id: string, signature: string])[]): void;
      count(): number;
    };
  }
}

/** The page side; closes over nothing, so a test can inject it (`page.addInitScript`) or a harness call it. */
export function defineTranscriptMotion(options: TranscriptMotionOptions) {
  if (window.__transcriptMotion) return;
  const GEOMETRY =
    /^(transform|translate|scale|rotate|top|left|right|bottom|height|width|min-height|max-height|margin.*|padding.*|clip-path|inset.*|grid-template-rows|offset.*)$/;
  const camel = (name: string) => name.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
  const ids = new WeakMap<Element, string>();
  const animIds = new WeakMap<Animation, number>();
  let nextId = 0;
  let nextAnim = 0;
  const selectorAll = options.tracked.map((entry) => entry.selector).join(", ");
  const entryOf = (element: Element) => options.tracked.find((entry) => element.matches(entry.selector));
  const keyOf = (element: Element): string => {
    let key = ids.get(element);
    if (key) return key;
    const entry = entryOf(element);
    const rowId = (element as HTMLElement).dataset?.rowId;
    key = entry?.key ?? (rowId ? `row:${rowId}` : `${entry?.kind ?? "el"}#${(nextId += 1)}`);
    ids.set(element, key);
    return key;
  };
  /** The tracked element holding `node`, if any (a container holds none). */
  const holder = (node: Node | null): Element | null => {
    const element = node instanceof Element ? node : (node?.parentElement ?? null);
    return element?.closest(selectorAll) ?? null;
  };
  let recording = false;
  let origin = 0;
  let frames: MotionFrameRecord[] = [];
  let animations: AnimationSeen[] = [];
  let inputs: number[] = [];
  let starts: AnimationStart[] = [];
  let aimed: [number, string][] = [];
  let arrived: Record<string, number> = {};
  const signatures = new Map<string, string>();
  /** Keys drawn last frame, and every key drawn in this recording. */
  let drawnLast = new Set<string>();
  let drawnEver = new Set<string>();
  const startSeen = new WeakSet<Animation>();
  const stacks = new WeakMap<Animation, string>();
  const nativeAnimate = Element.prototype.animate;
  Element.prototype.animate = function (this: Element, ...args: Parameters<Element["animate"]>) {
    const animation = nativeAnimate.apply(this, args);
    if (recording) {
      const stack = new Error().stack
        ?.split("\n")
        .slice(2, 7)
        .map((line) => line.trim())
        .join(" | ");
      if (stack) stacks.set(animation, stack);
    }
    return animation;
  } as Element["animate"];
  let touched = new Set<string>();
  let marks: string[] = [];
  let styled = new Set<Element>();
  const driverIds = new WeakMap<Element, string>();
  const driverOf = (element: Element) => {
    let id = driverIds.get(element);
    if (!id) {
      id = element.matches(selectorAll)
        ? keyOf(element)
        : `${element.tagName.toLowerCase()}.${[...element.classList].slice(0, 2).join(".")}#${(nextId += 1)}`;
      driverIds.set(element, id);
    }
    return id;
  };
  const observer = new MutationObserver((list) => {
    if (!recording) return;
    for (const mutation of list) {
      if (mutation.type === "attributes" && mutation.attributeName === "style") {
        if (mutation.target instanceof Element) styled.add(mutation.target);
        continue;
      }
      const owner = holder(mutation.target);
      if (owner) touched.add(keyOf(owner));
      for (const node of mutation.addedNodes) {
        if (!(node instanceof Element)) continue;
        if (node.matches(selectorAll)) touched.add(keyOf(node));
        for (const inner of node.querySelectorAll(selectorAll)) touched.add(keyOf(inner));
      }
    }
  });
  const onInput = (event: Event) => {
    if (!recording) return;
    const at = performance.now() - origin;
    inputs.push(at);
    if (event.type === "wheel" || event.type === "touchstart") return;
    const target = event.type === "keydown" ? document.activeElement : (event.target as Element | null);
    const owner = target instanceof Element ? holder(target) : null;
    if (owner) aimed.push([at, keyOf(owner)]);
  };
  for (const kind of ["wheel", "keydown", "pointerdown", "touchstart"])
    addEventListener(kind, onInput, { capture: true, passive: true });
  /**
   * The span a starting motion covers, in page coordinates, for `offscreen-start`: where the moved boxes
   * are drawn and where they land (the rule tailGlide.ts `missesView` applies). Fixes two misjudgments from
   * the element's own box (transcript-fold-above-view-browser, run 45579324266):
   * - a row gliding up from just below the view (drawn 794..838 of 772) lands in it: only a path missing
   *   the view plays for no one;
   * - a container with absolutely placed rows (`.acpmux-thread`, own box only 32 px of padding) moves its
   *   rows: its span is the mounted rows'.
   */
  function startSpan(element: Element, box: DOMRect, rows: ArrayLike<Element>): { top: number; bottom: number } {
    let top = box.top;
    let bottom = box.bottom;
    if (rows.length) {
      top = Infinity;
      bottom = -Infinity;
      for (let index = 0; index < rows.length; index += 1) {
        const row = rows[index]!.getBoundingClientRect();
        if (row.width === 0 && row.height === 0) continue;
        top = Math.min(top, row.top);
        bottom = Math.max(bottom, row.bottom);
      }
      if (top > bottom) return { top: box.top, bottom: box.bottom };
    }
    // Landing: drawn less its own `translate` (the glide offset; a transform is not read, no transcript
    // motion moves rows by one).
    const value = element.ownerDocument.defaultView?.getComputedStyle(element).translate ?? "";
    const y = value && value !== "none" ? Number.parseFloat(value.split(" ")[1] ?? "") : 0;
    if (Number.isFinite(y) && y !== 0) {
      top = Math.min(top, top - y);
      bottom = Math.max(bottom, bottom - y);
    }
    return { top, bottom };
  }

  const round = (value: number) => Math.round(value * 10) / 10;
  /**
   * Starts seen this frame, judged at the next sample: a gate in the page (offscreenMotion.ts) may end a
   * motion in this same frame's animation callbacks, after this loop's callback ran and before the frame
   * is drawn, so the reader never sees it start (cmux#65331 moved that gate's judgment into the frame,
   * and this recorder began counting what it ends: 2 -> 73 `offscreen-start` over seeds 2,7,8,10,14).
   * A start that has finished or been cancelled well before its own end time by then was never drawn
   * mid-motion and is no start; every other one counts, as before. `stop` keeps the ones left.
   */
  let pendingStarts: { animation: Animation; at: number; end: number; start: AnimationStart }[] = [];
  const settleStarts = (keepAll: boolean) => {
    if (pendingStarts.length === 0) return;
    const now = performance.now();
    for (const { animation, at, end, start } of pendingStarts) {
      const ended = animation.playState === "finished" || animation.playState === "idle";
      if (!keepAll && ended && Number.isFinite(end) && now - at < end - 1) continue;
      starts.push(start);
    }
    pendingStarts = [];
  };
  /** Every animation started since the last frame inside the scroller (any property, any kind). */
  const sampleStarts = (scroller: HTMLElement | null, view: DOMRect | undefined) => {
    settleStarts(false);
    if (!scroller || !view) return;
    for (const animation of document.getAnimations()) {
      if (startSeen.has(animation)) continue;
      startSeen.add(animation);
      const effect = animation.effect;
      if (!(effect instanceof KeyframeEffect) || !effect.target) continue;
      const target = effect.target;
      if (!scroller.contains(target)) continue;
      const timing = effect.getComputedTiming();
      // Ambient loops (spinner, shimmer) and zero-length steps are no motion.
      if (timing.iterations === Infinity || !(Number(timing.activeDuration) > 0)) continue;
      // The running line's shimmer sweeps once per cadence (shimmerCadence.ts), only while seen: ambient.
      if (animation instanceof CSSAnimation && animation.animationName.startsWith("cmux-cadenced-shimmer")) continue;
      if (animation.playState === "finished") continue;
      const owner = target.matches(selectorAll) ? target : holder(target);
      const box = (owner ?? target).getBoundingClientRect();
      if (box.width === 0 && box.height === 0) continue;
      const span = startSpan(owner ?? target, box, owner ? [] : target.querySelectorAll(selectorAll));
      const key = owner
        ? keyOf(owner)
        : `${target.tagName.toLowerCase()}.${[...target.classList].slice(0, 2).join(".")}`;
      const type =
        animation instanceof CSSTransition
          ? "transition"
          : animation instanceof CSSAnimation
            ? "css-animation"
            : "waapi";
      const what =
        animation instanceof CSSTransition
          ? camel(animation.transitionProperty)
          : animation instanceof CSSAnimation
            ? animation.animationName
            : [
                ...new Set(
                  effect
                    .getKeyframes()
                    .flatMap((frame) =>
                      Object.keys(frame).filter(
                        (name) => !["offset", "computedOffset", "easing", "composite"].includes(name),
                      ),
                    )
                    .map(camel),
                ),
              ].join("+");
      const stack = stacks.get(animation);
      pendingStarts.push({
        animation,
        at: performance.now(),
        end: Number(timing.endTime),
        start: {
          target: key,
          type,
          what,
          top: round(span.top - view.top),
          bottom: round(span.bottom - view.top),
          view: round(view.height),
          frame: frames.length,
          t: round(performance.now() - origin),
          ...(owner && drawnEver.has(key) && !drawnLast.has(key) && { remount: true }),
          ...(owner &&
            owner !== target && { part: [...target.classList].slice(0, 2).join(".") || target.tagName.toLowerCase() }),
          ...(stack && { stack }),
        },
      });
    }
  };
  const sample = () => {
    const scroller = document.querySelector<HTMLElement>(options.scroller);
    const view = scroller?.getBoundingClientRect();
    sampleStarts(scroller, view);
    const running = document
      .getAnimations()
      .filter((animation) => animation.playState === "running" && animation.effect instanceof KeyframeEffect);
    const movers: Element[] = [];
    for (const animation of running) {
      const effect = animation.effect as KeyframeEffect;
      const target = effect.target;
      if (!target) continue;
      const keyframes = effect.getKeyframes();
      const properties = [
        ...new Set(
          keyframes.flatMap((frame) =>
            Object.keys(frame)
              .filter((name) => !["offset", "computedOffset", "easing", "composite"].includes(name))
              .map(camel),
          ),
        ),
      ];
      if (animation instanceof CSSTransition) properties.push(camel(animation.transitionProperty));
      const geometry = properties.filter((name) => GEOMETRY.test(name));
      if (!geometry.length) continue;
      const timing = effect.getComputedTiming();
      if (!Number.isFinite(Number(timing.endTime))) continue;
      movers.push(target);
      if (animIds.has(animation)) continue;
      animIds.set(animation, (nextAnim += 1));
      const own = effect.getTiming().easing ?? "linear";
      const easing =
        own !== "linear" ? own : (keyframes.find((frame) => frame.easing && frame.easing !== "linear")?.easing ?? own);
      const tracked = target.matches(selectorAll) ? keyOf(target) : undefined;
      animations.push({
        target: tracked ?? `${target.tagName.toLowerCase()}.${[...target.classList].slice(0, 2).join(".")}`,
        properties: geometry,
        duration: round(Number(timing.duration) || 0),
        easing,
        frame: frames.length,
      });
    }
    const els: MotionFrameRecord["els"] = {};
    const inView: [string, Element][] = [];
    const animated: string[] = [];
    const drawnNow = new Set<string>();
    for (const element of document.querySelectorAll<HTMLElement>(selectorAll)) {
      drawnNow.add(keyOf(element));
      const box = element.getBoundingClientRect();
      if (box.height === 0 && box.width === 0) continue;
      const entry = entryOf(element)!;
      // Rows count while any part is in view; the dock and composer always.
      if (entry.kind === "row" && view && (box.bottom <= view.top || box.top >= view.bottom)) continue;
      const key = keyOf(element);
      inView.push([key, element]);
      els[key] = [[round(box.left), round(box.top), round(box.width), round(box.height)], entry.kind];
      if (movers.some((mover) => mover === element || mover.contains(element))) animated.push(key);
    }
    // Script's own moves: inline translate/transform written this frame, and what it holds.
    const driven: NonNullable<MotionFrameRecord["driven"]> = {};
    for (const element of styled) {
      const style = (element as HTMLElement).style;
      if (!style || (!style.translate && !style.transform && !driverIds.has(element))) continue;
      const y = Number.parseFloat((style.translate || "0 0").split(" ")[1] ?? "0") || 0;
      const call = /translate(Y|3d)?\(([^)]*)\)/.exec(style.transform);
      const args = call?.[2]?.split(",") ?? [];
      const ty = Number.parseFloat((call?.[1] === "Y" ? args[0] : args[1]) ?? "0") || 0;
      const keys = inView.filter(([, held]) => held === element || element.contains(held)).map(([key]) => key);
      driven[driverOf(element)] = [round(y + ty), keys];
    }
    styled = new Set();
    for (const key of drawnNow) drawnEver.add(key);
    drawnLast = drawnNow;
    frames.push({
      t: round(performance.now() - origin),
      scrollTop: round(scroller?.scrollTop ?? 0),
      scrollHeight: scroller?.scrollHeight ?? 0,
      clientHeight: scroller?.clientHeight ?? 0,
      els,
      touched: [...touched],
      animated,
      marks,
      ...(Object.keys(driven).length && { driven }),
    });
    touched = new Set();
    marks = [];
  };
  const loop = () => {
    if (!recording) return;
    sample();
    requestAnimationFrame(loop);
  };
  window.__transcriptMotion = {
    start() {
      frames = [];
      animations = [];
      inputs = [];
      starts = [];
      pendingStarts = [];
      aimed = [];
      arrived = {};
      signatures.clear();
      touched = new Set();
      marks = [];
      origin = performance.now();
      // What is drawn now predates the recording: a row of it that leaves and returns remounts.
      drawnEver = new Set([...document.querySelectorAll(selectorAll)].map(keyOf));
      drawnLast = new Set(drawnEver);
      // Animations already running predate the recording: not its starts.
      for (const animation of document.getAnimations()) startSeen.add(animation);
      if (!recording) {
        recording = true;
        observer.observe(document.documentElement, {
          subtree: true,
          childList: true,
          characterData: true,
          attributes: true,
        });
        requestAnimationFrame(loop);
      }
    },
    stop() {
      recording = false;
      settleStarts(true);
      observer.disconnect();
      return { frames, animations, inputs, starts, aimed, arrived };
    },
    mark(label: string) {
      if (!recording) return;
      marks.push(label);
      if (label.startsWith("input")) inputs.push(performance.now() - origin);
    },
    rows(list: readonly (string | readonly [id: string, signature: string])[]) {
      if (!recording) return;
      const at = round(performance.now() - origin);
      for (const entry of list) {
        const [id, signature] = typeof entry === "string" ? [entry, ""] : entry;
        const key = `row:${id}`;
        // New data: a new row, or one whose content changed (Thinking words, tool done).
        if (key in arrived && signatures.get(key) === signature) continue;
        arrived[key] = at;
        signatures.set(key, signature);
      }
    },
    count: () => frames.length,
  };
}

export type MotionFlagKind = "move" | "resize" | "off-curve" | "offscreen-start" | "scroll-start";
export type MotionFlag = {
  kind: MotionFlagKind;
  /** The element key, or for `off-curve` the animated target. */
  key: string;
  /** Its kind: row, composer, dock, fold-card. */
  of: string;
  frame: number;
  t: number;
  /** Largest delta (px), or the animation's length (ms) for `off-curve`. */
  px: number;
  /** The marks (steps) of this frame and the two before. */
  after: string[];
  /** Touched elements that resized in the same frame: what pushed it (empty: nothing seen). */
  cause: string[];
  detail?: string;
};

const normalize = (easing: string) =>
  easing
    .replace(/\s+/g, "")
    .replace(/^ease-out$/, MOTION_EASE_OUT.replace(/\s+/g, ""))
    .replace(/(\d*\.\d+|\d+)/g, (n) => String(Number(n)));
const HOUSE = new Set(HOUSE_EASINGS.map(normalize));

/** Whether an animation's easing and length are the house's. */
export function onHouseCurve(animation: Pick<AnimationSeen, "easing" | "duration">): boolean {
  return HOUSE.has(normalize(animation.easing)) && animation.duration <= HOUSE_MAX_MS + 0.5;
}

/** Every flag in `record`, in frame order. */
export function transcriptMoves(record: MotionRecord): MotionFlag[] {
  const flags: MotionFlag[] = [];
  const { frames } = record;
  const recentMarks = (index: number) =>
    frames.slice(Math.max(0, index - 2), index + 1).flatMap((frame) => frame.marks);
  const { animatedAt, bounces } = scriptRuns(frames);
  for (const bounce of bounces)
    flags.push({
      kind: "off-curve",
      key: bounce.driver,
      of: "script",
      frame: bounce.frame,
      t: frames[bounce.frame]?.t ?? 0,
      px: bounce.px,
      after: recentMarks(bounce.frame),
      cause: [],
      detail: `script translate run of ${bounce.ms} ms turned back ${bounce.px} px (${bounce.row})`,
    });
  for (let index = 1; index < frames.length; index += 1) {
    const was = frames[index - 1]!;
    const now = frames[index]!;
    const touched = new Set([...was.touched, ...now.touched]);
    const animated = new Set([...was.animated, ...now.animated, ...(animatedAt.get(index) ?? [])]);
    // The reader's scroll carries the rows, so it is taken out of their move.
    const input = record.inputs.some((at) => at <= now.t && now.t - at <= INPUT_MS);
    const scrolled = input ? now.scrollTop - was.scrollTop : 0;
    const cause = Object.entries(now.els)
      .filter(([key, [box]]) => touched.has(key) && was.els[key] && Math.abs(box[3] - was.els[key]![0][3]) > STILL_PX)
      .map(
        ([key, [box]]) =>
          `${key} ${box[3] > was.els[key]![0][3] ? "+" : ""}${Math.round(box[3] - was.els[key]![0][3])}`,
      );
    for (const [key, [box, of]] of Object.entries(now.els)) {
      const before = was.els[key];
      if (!before || touched.has(key) || animated.has(key)) continue;
      const ride = of === "row" ? scrolled : 0;
      const [x, y, w, h] = box;
      const [x0, y0, w0, h0] = before[0];
      const dy = y - y0 + ride;
      const dx = x - x0;
      const moved = Math.max(Math.abs(dx), Math.abs(dy));
      const sized = Math.max(Math.abs(w - w0), Math.abs(h - h0));
      const base = { key, of, frame: index, t: now.t, after: recentMarks(index), cause };
      if (moved > STILL_PX)
        flags.push({
          ...base,
          kind: "move",
          px: Math.round(moved * 10) / 10,
          detail: `dx ${Math.round(dx)} dy ${Math.round(dy)}`,
        });
      if (sized > STILL_PX)
        flags.push({ ...base, kind: "resize", px: Math.round(sized * 10) / 10, detail: `${w0}x${h0} -> ${w}x${h}` });
    }
  }
  for (const animation of record.animations) {
    if (onHouseCurve(animation)) continue;
    const frame = frames[animation.frame];
    flags.push({
      kind: "off-curve",
      key: animation.target,
      of: animation.target.startsWith("row:") ? "row" : animation.target,
      frame: animation.frame,
      t: frame?.t ?? 0,
      px: animation.duration,
      after: recentMarks(animation.frame),
      cause: [],
      detail: `${animation.properties.join(",")} ${animation.duration} ms ${animation.easing}`,
    });
  }
  flags.push(...strayStarts(record));
  return flags.sort((a, b) => a.frame - b.frame);
}

/** Scrolled this recently (ms; input and view moved): a start then is the scroll's. */
export const SCROLL_START_MS = 200;
/** A press or key on a row this recently makes its motion the reader's (ms). */
export const AIMED_MS = 1_000;
/** A row whose data came this recently is new: its entrance is a change the reader watches (ms). */
export const FRESH_MS = 600;
/** A box this far past the view's edge (px) still counts as in it. */
const EDGE_PX = 1;

/** Starts that break docs/design/transcript-animation-rules.md: `offscreen-start`, `scroll-start`. */
export function strayStarts(record: MotionRecord): MotionFlag[] {
  const { frames } = record;
  const flags: MotionFlag[] = [];
  const recentMarks = (index: number) =>
    frames.slice(Math.max(0, index - 2), index + 1).flatMap((frame) => frame.marks);
  // The view moved under input: offset changed within INPUT_MS of input.
  const scrolledAt: number[] = [];
  for (let index = 1; index < frames.length; index += 1) {
    const now = frames[index]!;
    if (Math.abs(now.scrollTop - frames[index - 1]!.scrollTop) <= 0.5) continue;
    if (record.inputs.some((at) => at <= now.t && now.t - at <= INPUT_MS)) scrolledAt.push(now.t);
  }
  for (const start of record.starts ?? []) {
    const base = {
      key: start.target,
      of: start.target.startsWith("row:") ? "row" : start.target,
      frame: start.frame,
      t: start.t,
      px: Math.round(start.top),
      after: recentMarks(start.frame),
      cause: [],
      detail: `${start.type} ${start.what}${start.part ? ` on .${start.part}` : ""} at ${start.top}..${start.bottom} of ${start.view}${start.remount ? ", remount" : ""}${start.stack ? ` @ ${start.stack}` : ""}`,
    };
    if (start.bottom <= EDGE_PX || start.top >= start.view - EDGE_PX) {
      flags.push({ ...base, kind: "offscreen-start" });
      continue;
    }
    const scrolling = scrolledAt.some((at) => at <= start.t + 17 && start.t - at <= SCROLL_START_MS);
    if (!scrolling) continue;
    const aimed = (record.aimed ?? []).some(
      ([at, key]) => key === start.target && start.t - at <= AIMED_MS && at <= start.t,
    );
    const came = record.arrived?.[start.target];
    const fresh = came !== undefined && start.t - came <= FRESH_MS;
    if (!aimed && !fresh) flags.push({ ...base, kind: "scroll-start" });
  }
  return flags;
}

/** Script animations: each element script wrote a translate on for SCRIPT_RUN_FRAMES frames running (a
 *  one-frame gap continues a run). Held elements count as animated from the frame before to the frame
 *  after; a held row whose drawn top turns back by more than STILL_PX is a bounce. */
export function scriptRuns(frames: readonly MotionFrameRecord[]) {
  const seen = new Map<string, number[]>();
  frames.forEach((frame, index) => {
    for (const driver of Object.keys(frame.driven ?? {})) seen.set(driver, [...(seen.get(driver) ?? []), index]);
  });
  const animatedAt = new Map<number, Set<string>>();
  const bounces: { driver: string; frame: number; px: number; ms: number; row: string }[] = [];
  for (const [driver, indices] of seen) {
    const runs: number[][] = [];
    for (const index of indices) {
      const run = runs.at(-1);
      if (run && index - run.at(-1)! <= 2) run.push(index);
      else runs.push([index]);
    }
    for (const run of runs) {
      if (run.length < SCRIPT_RUN_FRAMES) continue;
      const first = run[0]!;
      const last = run.at(-1)!;
      const keys = new Set(run.flatMap((index) => frames[index]!.driven![driver]![1]));
      for (let index = Math.max(0, first - 1); index <= Math.min(frames.length - 1, last + 1); index += 1) {
        const set = animatedAt.get(index) ?? new Set<string>();
        for (const key of keys) set.add(key);
        animatedAt.set(index, set);
      }
      // The drawn top of a row held throughout the run must go one way.
      const row = [...keys].find((key) => run.every((index) => frames[index]!.els[key]));
      if (!row) continue;
      let direction = 0;
      let turn = 0;
      let at = first;
      for (let i = 1; i < run.length; i += 1) {
        const delta = frames[run[i]!]!.els[row]![0][1] - frames[run[i - 1]!]!.els[row]![0][1];
        if (Math.abs(delta) <= STILL_PX) continue;
        const sign = Math.sign(delta);
        if (direction && sign !== direction && Math.abs(delta) > turn) {
          turn = Math.abs(delta);
          at = run[i]!;
        }
        direction = sign;
      }
      if (turn > STILL_PX)
        bounces.push({
          driver,
          frame: at,
          px: Math.round(turn * 10) / 10,
          ms: Math.round(frames[last]!.t - frames[first]!.t),
          row,
        });
    }
  }
  return { animatedAt, bounces };
}

/** The step a flag came after, as a table class: turn end, stream, steer, send, notice, ... */
export function stepClass(flag: Pick<MotionFlag, "after">): string {
  const labels = flag.after.join(" ");
  if (/turn_end|turn_result|status ready/.test(labels)) return "turn-end";
  if (/compaction/.test(labels)) return "compaction";
  if (/steer/.test(labels)) return "steer";
  if (/prompt:|send/.test(labels)) return "send";
  if (/incoming/.test(labels)) return "notice";
  if (/tool start|tool completed|tool failed/.test(labels)) return "tool";
  if (/assistant delta|thought delta/.test(labels)) return "stream";
  if (/input|reader/.test(labels)) return "scroll";
  if (/subagent|background/.test(labels)) return "subagent";
  return labels ? "other" : "no step";
}

/** Counts by kind, for a seed or a run. */
export function countFlags(flags: readonly MotionFlag[]) {
  const counts: Record<MotionFlagKind, number> = {
    move: 0,
    resize: 0,
    "off-curve": 0,
    "offscreen-start": 0,
    "scroll-start": 0,
  };
  for (const flag of flags) counts[flag.kind] += 1;
  return counts;
}
