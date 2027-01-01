// Runs a scene node's declared motion on its element (cmux-app-host js/ABI.md "Motion"): value
// animations from the value on screen when an animatable prop changes. Each is one Web Animation
// started in a layout effect after the commit that changed the prop, so the browser (Core
// Animation in WebKit) runs every frame and React renders once per change, never per frame.
import { useLayoutEffect, useRef, type RefObject } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { parseMotion, sceneMotionEnv, sceneTiming, type SceneMotionEnv, type SceneTiming } from "./motionProps";
import { offsetInTransform, sceneNumber, sceneRecord } from "./sceneStyle";
import type { SceneNode, SceneProps } from "./store";

/** The computed property read, and the keyframe property it animates (border colors read one side). */
const KEYFRAME_NAME: Record<string, string> = {
  "background-color": "backgroundColor",
  "border-top-color": "borderColor",
  "stroke-dasharray": "strokeDasharray",
  "stroke-dashoffset": "strokeDashoffset",
};

/** Every computed property a node's own element may animate. */
const TRACKED = [
  "opacity",
  "rotate",
  "scale",
  "translate",
  "transform",
  "filter",
  "width",
  "height",
  "color",
  "background-color",
  "border-top-color",
] as const;

/** The element's computed properties each animatable prop drives. */
export function animatedProperties(props: SceneProps): string[] {
  const out: string[] = [];
  // `breathe` runs opacity itself.
  if (props.opacity !== undefined && sceneRecord(props.loop).effect !== "breathe") out.push("opacity");
  if (offsetInTransform(props)) out.push("transform");
  else {
    if (props.rotation !== undefined) out.push("rotate");
    if (props.offset !== undefined) out.push("translate");
  }
  if (props.scale !== undefined) out.push("scale");
  if (props.blur !== undefined || props.glow !== undefined) out.push("filter");
  const frame = sceneRecord(props.frame);
  if (sceneNumber(frame.width) !== undefined) out.push("width");
  if (sceneNumber(frame.height) !== undefined) out.push("height");
  if (props.color !== undefined) out.push("color");
  if (props.fill !== undefined || props.background !== undefined) out.push("background-color");
  if (props.borderColor !== undefined || props.stroke !== undefined) out.push("border-top-color");
  return out;
}

const FILTER_FN_RE = /[a-z-]+\(/g;
const EMPTY_PROPS: readonly string[] = [];

function filterNames(value: string): string {
  const matches = value.match(FILTER_FN_RE);
  if (!matches) return "";
  let out = "";
  for (let i = 0; i < matches.length; i += 1) out += matches[i]!;
  return out;
}

/** Whether two computed `filter` lists interpolate (the same functions in the same order, or none). */
export function filtersMatch(a: string, b: string): boolean {
  if (!a || a === "none" || !b || b === "none") return true;
  const left = filterNames(a);
  if (left === "") return true;
  const right = filterNames(b);
  return right === "" || left === right;
}

function mergedAnimatedProperties(prev: SceneProps | null, next: SceneProps): string[] {
  const out = animatedProperties(next);
  if (!prev) return out;
  const prior = animatedProperties(prev);
  for (let i = 0; i < prior.length; i += 1) {
    const prop = prior[i]!;
    if (!out.includes(prop)) out.push(prop);
  }
  return out;
}

function read(element: Element, properties: readonly string[]): Record<string, string> {
  const view = element.ownerDocument.defaultView;
  const out: Record<string, string> = {};
  if (!view) return out;
  const style = view.getComputedStyle(element);
  for (const property of properties) out[property] = style.getPropertyValue(property);
  return out;
}

const canAnimate = (element: Element | null | undefined): element is Element =>
  !!element && typeof (element as Element & { animate?: unknown }).animate === "function";

/** One element's value animation: where its props were at the last commit, and the animation in flight. */
export class MotionTrack {
  private target: Record<string, string> | null = null;
  private running: Animation | null = null;
  private runningProps: string[] = [];
  private stopVisibility: (() => void) | undefined;

  /** After a commit: animate each of `properties` that changed from where it is on screen to its
   * new value. `tracked` is every property the element may animate, read on each commit so a
   * property the app sets for the first time starts from the value it had. */
  update(
    element: Element | null | undefined,
    properties: readonly string[],
    timing: SceneTiming | null,
    tracked: readonly string[] = properties,
  ): void {
    const doc = element?.ownerDocument;
    if (!canAnimate(element) || tracked.length === 0 || isPageHidden(doc)) {
      this.cancel();
      this.target = null;
      return;
    }
    let before = this.target;
    // Mid-flight: the animated properties start from their in-flight values (a retarget).
    if (this.running && this.running.playState !== "finished" && this.running.playState !== "idle") {
      before = { ...before, ...read(element, this.runningProps) };
    }
    this.cancel();
    const target = read(element, tracked);
    this.target = target;
    if (!before || !timing || !(timing.duration > 0)) return;
    const from: Record<string, string> = {};
    const to: Record<string, string> = {};
    const moved: string[] = [];
    for (const property of properties) {
      const a = before[property];
      const b = target[property];
      if (a === undefined || b === undefined || a === b || a === "" || b === "") continue;
      if (property === "filter" && !filtersMatch(a, b)) continue;
      const name = KEYFRAME_NAME[property] ?? property;
      from[name] = a;
      to[name] = b;
      moved.push(property);
    }
    if (moved.length === 0) return;
    // motion: allow gated upstream: `timing` is null (returned above) unless sceneTiming read full motion.
    const animation = element.animate([from, to], { duration: timing.duration, easing: timing.easing });
    this.running = animation;
    this.runningProps = moved;
    const settle = () => {
      if (this.running !== animation) return;
      this.stopVisibility?.();
      this.stopVisibility = undefined;
      this.running = null;
      this.runningProps = [];
    };
    animation.onfinish = settle;
    animation.oncancel = settle;
    if (typeof doc?.addEventListener === "function") {
      this.stopVisibility = onPageVisibilityChange((hidden) => {
        if (!hidden) return;
        this.cancel();
        this.target = null;
      }, doc);
    }
  }

  cancel(): void {
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    const running = this.running;
    this.running = null;
    this.runningProps = [];
    running?.cancel();
  }
}

// The scene's motion switch and speed, read at most every 250 ms (a batch of node commits shares one read).
let cachedEnv: { doc: Document; at: number; env: SceneMotionEnv } | undefined;
const ENV_TTL_MS = 250;
export function currentMotionEnv(
  doc: Document,
  now = typeof performance === "undefined" ? Date.now() : performance.now(),
): SceneMotionEnv {
  if (cachedEnv && cachedEnv.doc === doc && now - cachedEnv.at < ENV_TTL_MS) return cachedEnv.env;
  const env = sceneMotionEnv(doc);
  cachedEnv = { doc, at: now, env };
  return env;
}
/** Tests switch motion mid-file. */
export const resetMotionEnvCache = () => {
  cachedEnv = undefined;
};

/** A node's part that moves on its own element: a trimmed shape's outline, an animated progress fill. */
export type MotionPart = { ref: RefObject<Element | null>; properties: readonly string[] };

type MotionState = {
  track: MotionTrack;
  partTrack: MotionTrack;
  props: SceneProps | null;
};

const newMotionState = (): MotionState => ({
  track: new MotionTrack(),
  partTrack: new MotionTrack(),
  props: null,
});

/**
 * Runs the node's `animation` when it is a motion token other than the motion scale's CSS steps
 * (`smooth`, `snappy`, `none`, which scene.css runs as transitions), a spring or a timed curve.
 * Entering and leaving (`transition`) are sceneMotion.tsx's, in CSS.
 */
export function useSceneMotion(
  ref: RefObject<HTMLElement | null>,
  node: SceneNode | undefined,
  part?: MotionPart,
): void {
  // One mutable record per mounted node, made in its first effect (nothing reads or writes it in render).
  const state = useRef<MotionState | null>(null);

  useLayoutEffect(() => {
    if (!state.current) state.current = newMotionState();
    const s = state.current;
    const element = ref.current;
    if (!node || !element) return;
    if (isPageHidden(element.ownerDocument)) {
      s.track.update(null, EMPTY_PROPS, null);
      s.partTrack.update(null, EMPTY_PROPS, null);
      s.props = node.props;
      return;
    }
    if (parseMotion(node.props.animation)) {
      const timing = sceneTiming(node.props.animation, currentMotionEnv(element.ownerDocument), element.ownerDocument);
      // A prop the app just cleared (a glow set to null) animates back too.
      const properties = mergedAnimatedProperties(s.props, node.props);
      s.track.update(element, properties, timing, TRACKED);
      if (part) s.partTrack.update(part.ref.current, part.properties, timing);
    } else {
      s.track.update(null, EMPTY_PROPS, null);
      s.partTrack.update(null, EMPTY_PROPS, null);
    }
    s.props = node.props;
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- a node snapshot is immutable: a new one is the only change; the refs are fixed
  }, [node]);

  useLayoutEffect(
    () => () => {
      state.current?.track.cancel();
      state.current?.partTrack.cancel();
    },
    [],
  );
}
