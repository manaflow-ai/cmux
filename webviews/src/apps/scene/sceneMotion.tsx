// Scene motion: the host side of the scene DSL's `transition`, `contentTransition` and
// `animation` props, so an extension animates a change with no timer of its own. A node with a
// `transition` fades, slides, scales or moves in when a render adds it (never on the first
// scene) and out when a render removes it: its parent keeps drawing the removed node, from its
// last props, until it has left. CSS draws every movement (scene.css) behind the motion gate:
// WebTheme's `data-cmux-motion` off draws the end state at once; reduced (Reduce Motion, calm
// motion) turns each movement into a crossfade.
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { createContext, useEffect, useMemo, useState, type ReactNode } from "react";
import { MOTION_MS } from "../../motion/scale.generated";
import { motionToken } from "../../ui/motion/motionTokens";
import { sceneMotionEnv, sceneTransitionKind, sceneTransitionLeaveMs, type SceneMotionEnv } from "./motionProps";
import type { SceneNode, SceneStore } from "./store";

/** How long a removed node stays to leave: the motion scale's `quick` step, as scene.css's leave animations. */
export const SCENE_LEAVE_MS = MOTION_MS.quick;

/** The leave's length now: `--cmux-motion-quick` as the page computes it (ui.animationSpeed scales it). */
function leaveMs(): number {
  try {
    const value = motionToken(document.documentElement, "--cmux-motion-quick", document);
    const number = Number.parseFloat(value);
    if (!Number.isFinite(number) || number < 0) return SCENE_LEAVE_MS;
    return value.endsWith("ms") ? number : value.endsWith("s") ? number * 1000 : number;
  } catch {
    return SCENE_LEAVE_MS;
  }
}

/** The leave of a leaving set: the longest of its nodes' own `{kind, motion}` timings, at least the
 * quick step, so no node is dropped before its exit ends. */
function leavingSetMs(store: SceneStore, leaving: ReadonlyMap<string, number>): number {
  let ms = leaveMs();
  if (typeof document === "undefined") return ms;
  let env: SceneMotionEnv | undefined;
  for (const id of leaving.keys()) {
    const transition = store.getDeparted(id)?.props.transition;
    if (transition === undefined || typeof transition === "string") continue;
    if (env === undefined) env = sceneMotionEnv(document);
    ms = Math.max(ms, sceneTransitionLeaveMs(transition, env, document) ?? 0);
  }
  return ms;
}

export type SceneMotion = "full" | "reduced" | "off";

/** The motion gate: the app's (`data-cmux-motion`, `data-agent-motion`), then the system's Reduce Motion. */
export function sceneMotion(): SceneMotion {
  if (typeof document === "undefined") return "full";
  const root = document.documentElement.dataset;
  if (root.cmuxMotion === "off" || root.agentMotion === "off") return "off";
  if (root.cmuxMotion === "reduced" || root.agentMotion === "reduced") return "reduced";
  if (prefersReducedMotion()) return "reduced";
  return "full";
}

/** True inside a node that is leaving: its subtree keeps drawing from its last props. */
export const SceneLeavingContext = createContext(false);

/**
 * Marks the scene's first frame drawn once it commits (per reset generation, which keys it):
 * nodes added after it animate in. The store holds the mark, so no node rerenders for it.
 */
export function SceneAppeared({
  store,
  generation,
  children,
}: {
  store: SceneStore;
  generation: number;
  children: ReactNode;
}) {
  useEffect(() => store.markDrawn(generation), [store, generation]);
  return <>{children}</>;
}

/** Whether the node animates in: it has a transition and came after the first frame. `added` false: this
 * mount did not come from a render adding the node (a windowed LazyVStack scrolled it in), so it does not. */
export function useSceneEntering(store: SceneStore, node: SceneNode | undefined, added = true): boolean {
  const [entering] = useState(
    () => added && store.hasDrawn() && sceneTransitionKind(node?.props.transition) !== undefined,
  );
  return entering;
}

export type SceneChild = { id: string; leaving: boolean };

type Seen = { ids: readonly string[]; leaving: ReadonlyMap<string, number> };
const NONE_LEAVING: ReadonlyMap<string, number> = new Map();
const NOOP = () => {};

/**
 * The children to draw: the node's own, plus each child a render just removed that has a
 * `transition` (the store keeps its last props as departed), kept at its old place for the
 * motion scale's quick step (none while motion is off).
 */
export function useSceneChildren(store: SceneStore, ids: readonly string[]): SceneChild[] {
  // Worked out in render from the previous render's state (React's "storing information from
  // previous renders"), so a removed child keeps its component and draws its last props.
  const [seen, setSeen] = useState<Seen>(() => ({ ids, leaving: NONE_LEAVING }));
  let current = seen;
  if (seen.ids !== ids) {
    const live = new Set<string>();
    for (let i = 0; i < ids.length; i += 1) live.add(ids[i]!);
    let leaving: Map<string, number> | undefined;
    if (seen.leaving.size > 0) {
      for (const [id, at] of seen.leaving) {
        if (!live.has(id)) {
          if (!leaving) leaving = new Map();
          leaving.set(id, at);
        }
      }
    }
    if (sceneMotion() !== "off") {
      const prevIds = seen.ids;
      for (let index = 0; index < prevIds.length; index += 1) {
        const id = prevIds[index]!;
        if (!live.has(id) && store.getDeparted(id)) {
          if (!leaving) leaving = new Map();
          leaving.set(id, index);
        }
      }
    }
    current = { ids, leaving: leaving ?? NONE_LEAVING };
    setSeen(current);
  }

  // One timer for the leaving set: every leave lasts the same quick step, so the set leaves together.
  // A set that changes (one more leaves, or one comes back) replaces the timer, so a child that comes
  // back is never dropped, and leaving again starts a fresh leave.
  const leavingNow = current.leaving;
  useEffect(() => {
    if (!leavingNow.size) return undefined;
    const totalMs = leavingSetMs(store, leavingNow);
    const start = Date.now();
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe = NOOP;
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      for (const id of leavingNow.keys()) store.forgetDeparted(id);
      setSeen((previous) => {
        let leaving: Map<string, number> | undefined;
        for (const [id, at] of previous.leaving) {
          if (leavingNow.has(id)) continue;
          if (!leaving) leaving = new Map();
          leaving.set(id, at);
        }
        return { ...previous, leaving: leaving ?? NONE_LEAVING };
      });
    };
    const arm = (now = Date.now()) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, totalMs - Math.max(0, now - start));
      if (remaining === 0) {
        finish();
        return;
      }
      // timeout: forget departed scene nodes once leave animation completes (hibernates while hidden)
      timer = setTimeout(() => {
        timer = undefined;
        if (!done && !isPageHidden()) finish();
      }, remaining);
    };
    arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
    return () => {
      done = true;
      unsubscribe();
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
  }, [leavingNow, store]);

  // One array per change of the children or the leaving set, so a windowed LazyVStack (which draws again per
  // scroll step) does no pass over all its children per step.
  return useMemo(() => {
    const out: SceneChild[] = [];
    for (let i = 0; i < ids.length; i += 1) out.push({ id: ids[i]!, leaving: false });
    if (leavingNow.size === 0) return out;
    if (leavingNow.size === 1) {
      const [id, at] = leavingNow.entries().next().value!;
      out.splice(Math.min(at, out.length), 0, { id, leaving: true });
      return out;
    }
    const ordered: Array<[string, number]> = [];
    for (const entry of leavingNow) ordered.push(entry);
    ordered.sort((a, b) => a[1] - b[1]);
    for (let i = 0; i < ordered.length; i += 1) {
      const [id, at] = ordered[i]!;
      out.splice(Math.min(at, out.length), 0, { id, leaving: true });
    }
    return out;
  }, [ids, leavingNow]);
}

type GraphemeSegmenter = { segment(input: string): Iterable<{ segment: string }> };
let cachedGraphemeSegmenter: GraphemeSegmenter | null | undefined;

function getGraphemeSegmenter(): GraphemeSegmenter | null {
  if (cachedGraphemeSegmenter !== undefined) return cachedGraphemeSegmenter;
  const Segmenter = (globalThis as { Intl?: typeof Intl }).Intl?.Segmenter;
  cachedGraphemeSegmenter =
    typeof Segmenter === "function" ? new Segmenter(undefined, { granularity: "grapheme" }) : null;
  return cachedGraphemeSegmenter;
}

/** `text`'s user-perceived characters (an emoji or accented letter stays whole). */
function graphemes(text: string): string[] {
  const len = text.length;
  if (len === 0) return [];
  // Printable ASCII (0x20..0x7E) always breaks between every code unit per UAX #29 (excludes CR/LF).
  let ascii = true;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 0x20 || c > 0x7e) {
      ascii = false;
      break;
    }
  }
  if (ascii) {
    const out: string[] = [];
    for (let i = 0; i < len; i += 1) out.push(text[i]!);
    return out;
  }
  const segmenter = getGraphemeSegmenter();
  if (segmenter) {
    const out: string[] = [];
    for (const part of segmenter.segment(text)) out.push(part.segment);
    return out;
  }
  return Array.from(text);
}

/**
 * A Text's content under `contentTransition`: `numericText` rolls each changed character in
 * (aligned from the end, as digits are), up when the number grew and down when it shrank;
 * `opacity` crossfades the whole text. Nothing rolls on the first draw.
 */
export function SceneTextContent({ text, transition }: { text: string; transition: unknown }) {
  // The text before the last change, kept in state so a rerender with the same text keeps its roll.
  const [shown, setShown] = useState<{ text: string; before: string | undefined }>(() => ({ text, before: undefined }));
  let current = shown;
  if (shown.text !== text) {
    current = { text, before: shown.text };
    setShown(current);
  }
  const before = current.before;
  if (transition !== "numericText" && transition !== "opacity") return <>{text}</>;
  const changed = before !== undefined && before !== text;
  if (transition === "opacity") {
    return (
      <span key={text} className="cmux-app-scene-content" data-roll={changed ? "fade" : undefined}>
        {text}
      </span>
    );
  }
  const direction = changed && numberOf(text) < numberOf(before ?? "") ? "down" : "up";
  const chars = graphemes(text);
  const old = changed ? graphemes(before) : undefined;
  return (
    <>
      {chars.map((char, index) => {
        const fromEnd = chars.length - 1 - index;
        const rolled = old !== undefined && old[old.length - 1 - fromEnd] !== char;
        return (
          <span key={`${fromEnd}:${char}`} className="cmux-app-scene-digit" data-roll={rolled ? direction : undefined}>
            {char}
          </span>
        );
      })}
    </>
  );
}

const NON_NUMBER_RE = /[^\d.-]/g;

function numberOf(text: string): number {
  const value = Number.parseFloat(text.replace(NON_NUMBER_RE, ""));
  return Number.isFinite(value) ? value : 0;
}
