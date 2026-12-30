// Draws the sync motion model (syncMotion.ts) on a DOM list. One hook per list:
//
//   const motion = useSyncListMotion(listRef, rows, { snapshot });
//   motion.items.map(({ key, row, exiting }) =>
//     <li key={key} data-sync-id={row.id} data-sync-exiting={exiting || undefined}>…</li>)
//
// - Moves: FLIP. Each row's layout place (relative to the list, without its running slide) is
//   kept between commits; after a commit a row that changed place starts from where it is DRAWN
//   (old place plus the running slide) and springs to its new place on `move`. Only `transform`
//   animates, as Web Animations sampled from the spring, so the compositor runs it.
// - Inserts: the rows under it slide down to make room (their FLIP); the new row fades in on
//   `appear` where it lands.
// - Removals: the row leaves the flow at once (absolutely placed where it was), so the rows under
//   it slide up together, and it fades out on `disappear`; it unmounts when the fade ends.
// - Off screen: a row outside the list's scroll viewport both before and after does not animate; a
//   row entering or leaving the viewport starts or ends just past the visible edge, so a long jump
//   never streaks across the list.
// - Retarget: a change during a slide cancels it after reading the drawn transform; nothing jumps.
import { prefersReducedMotion } from "../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { type RefObject, useCallback, useLayoutEffect, useMemo, useRef, useState } from "react";
import { isAgentMotionOff } from "../agent-session/shared/motion";
import { planSyncChange, springSamples, SYNC_FADES, SYNC_SPRINGS, type SyncPlan, type SyncRow } from "./syncMotion";

type Place = { x: number; y: number; width: number; height: number };

/** `key` is the React key: a fading copy of a row has its own, so a row that comes back while its
 * old copy fades out mounts fresh instead of reusing the fading node. */
export type SyncListItem<R extends SyncRow> = { key: string; row: R; exiting: boolean };

const exitKey = (id: string) => `${id}\u0000exit`;
const ZERO_SHIFT = { x: 0, y: 0 };
const EMPTY_RENAME_SET: ReadonlySet<string> = new Set();
const EMPTY_OPTIONS: SyncListOptions = {};
const EMPTY_EXITING_MAP: ReadonlyMap<string, { row: never; index: number; place: Place }> = new Map();
const FADE_IN_KEYFRAMES: Keyframe[] = [{ opacity: 0 }, { opacity: 1 }];
const FADE_OUT_KEYFRAMES: Keyframe[] = [{ opacity: 1 }, { opacity: 0 }];

export type SyncListMotion<R extends SyncRow> = {
  /** The rows to draw, in order, with rows that are fading out still in place. */
  items: SyncListItem<R>[];
  /** The plan of the change this render draws. */
  plan: SyncPlan;
  /** Whether the row's rename crossfades in this render (SyncTitle `animate`). */
  renames(id: string): boolean;
};

export type SyncListOptions = {
  /** The change replaced the state (resync, reconnect, a gap): no motion. */
  snapshot?: boolean;
  /** This client's own direct manipulation, already on screen (SyncPlanInput.direct). */
  direct?: boolean;
  /** The element that scrolls the list (default: the nearest scrolling ancestor, else the list). */
  viewport?: RefObject<HTMLElement | null>;
};

function reducedMotion(): boolean {
  return prefersReducedMotion();
}

function drawnShift(element: HTMLElement): { x: number; y: number } {
  const transform = getComputedStyle(element).transform;
  if (!transform || transform === "none") return ZERO_SHIFT;
  const matrix = new DOMMatrixReadOnly(transform);
  return { x: matrix.m41, y: matrix.m42 };
}

function scrollerOf(element: HTMLElement): HTMLElement {
  for (let node: HTMLElement | null = element; node; node = node.parentElement) {
    const overflow = getComputedStyle(node).overflowY;
    if ((overflow === "auto" || overflow === "scroll") && node.scrollHeight > node.clientHeight) return node;
  }
  return element;
}

type CachedSpring = ReturnType<typeof springSamples> & {
  offsets: readonly number[];
  factors: readonly number[];
};

const springCache: Partial<Record<keyof typeof SYNC_SPRINGS, CachedSpring>> = {};
function spring(key: keyof typeof SYNC_SPRINGS): CachedSpring {
  const cached = springCache[key];
  if (cached) return cached;
  const sampled = springSamples(SYNC_SPRINGS[key]);
  const len = sampled.progress.length;
  const denom = Math.max(1, len - 1);
  const offsets: number[] = [];
  const factors: number[] = [];
  for (let i = 0; i < len; i += 1) {
    offsets.push(i / denom);
    factors.push(1 - sampled.progress[i]!);
  }
  const entry: CachedSpring = { ...sampled, offsets, factors };
  springCache[key] = entry;
  return entry;
}

export function useSyncListMotion<R extends SyncRow>(
  list: RefObject<HTMLElement | null>,
  rows: readonly R[],
  options: SyncListOptions = EMPTY_OPTIONS,
): SyncListMotion<R> {
  // What the last commit drew: rows (for the plan) and layout places (for FLIP).
  const drawnRows = useRef<readonly R[] | undefined>(undefined);
  const places = useRef<Map<string, Place> | null>(null);
  const running = useRef<Map<string, Animation> | null>(null);
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  const clearVisibility = () => {
    stopVisibility.current?.();
    stopVisibility.current = undefined;
  };
  const cancelAllRunning = () => {
    clearVisibility();
    const map = running.current;
    if (!map || map.size === 0) return;
    if (map.size === 1) {
      const only = map.values().next().value!;
      map.clear();
      only.cancel();
      return;
    }
    const active = Array.from(map.values());
    map.clear();
    for (let i = 0; i < active.length; i += 1) active[i]!.cancel();
  };
  // Rows fading out, with their place and index at removal.
  const [exiting, setExiting] = useState<ReadonlyMap<string, { row: R; index: number; place: Place }>>(
    EMPTY_EXITING_MAP as ReadonlyMap<string, { row: R; index: number; place: Place }>,
  );
  const reduced = reducedMotion();
  const motionOff = isAgentMotionOff();
  let signature = "";
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (i > 0) signature += "\u0001";
    signature += `${row.id}\u0000${row.title}`;
  }

  // The plan is pure: what is drawn now against the new rows (rows off screen are filtered in
  // the layout pass, where they can be measured).
  const plan = useMemo(
    () =>
      planSyncChange({
        before: drawnRows.current,
        after: rows,
        snapshot: options.snapshot,
        direct: options.direct,
        reduced,
        motionOff,
      }),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `rows` is represented by its signature.
    [signature, options.snapshot, options.direct, reduced, motionOff],
  );

  const items = useMemo(() => {
    const out: SyncListItem<R>[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      out.push({ key: row.id, row, exiting: false });
    }
    if (exiting.size === 0) return out;
    const live = new Set<string>();
    for (let i = 0; i < rows.length; i += 1) live.add(rows[i]!.id);
    const ordered: [string, { row: R; index: number; place: Place }][] = [];
    for (const entry of exiting) {
      if (!live.has(entry[0])) ordered.push(entry);
    }
    if (ordered.length > 1) ordered.sort((a, b) => a[1].index - b[1].index);
    for (let i = 0; i < ordered.length; i += 1) {
      const [id, gone] = ordered[i]!;
      out.splice(Math.min(gone.index, out.length), 0, { key: exitKey(id), row: gone.row, exiting: true });
    }
    return out;
  }, [rows, exiting]);

  const drawnPlan = useRef<SyncPlan | undefined>(undefined);
  const pageHidden = isPageHidden(typeof document === "undefined" ? undefined : document);
  useLayoutEffect(() => {
    const root = list.current;
    if (!root) return;
    const doc = root.ownerDocument;
    if (isPageHidden(doc)) {
      cancelAllRunning();
      places.current?.clear();
      drawnPlan.current = undefined;
      drawnRows.current = undefined;
      if (exiting.size > 0) {
        setExiting(EMPTY_EXITING_MAP as ReadonlyMap<string, { row: R; index: number; place: Place }>);
      }
      return;
    }
    if (getComputedStyle(root).position === "static") root.style.position = "relative";
    // Live rows by id, fading copies by their exit key.
    const elements = new Map<string, HTMLElement>();
    const syncNodes = root.querySelectorAll<HTMLElement>("[data-sync-id]");
    for (let i = 0; i < syncNodes.length; i += 1) {
      const element = syncNodes[i]!;
      if (element.closest("[data-sync-list]") !== root) continue;
      const id = element.dataset.syncId ?? "";
      elements.set(element.dataset.syncExiting === "true" ? exitKey(id) : id, element);
    }
    // A row that came back while its old copy faded out: the copy is gone (items drops it), so
    // its fade and its exit entry go too.
    if (exiting.size > 0) {
      let back: string[] | undefined;
      for (let i = 0; i < rows.length; i += 1) {
        const id = rows[i]!.id;
        if (exiting.has(id)) {
          back ??= [];
          back.push(id);
        }
      }
      if (back) {
        const runningMap = running.current;
        if (runningMap) {
          for (let i = 0; i < back.length; i += 1) {
            const key = exitKey(back[i]!);
            runningMap.get(key)?.cancel();
            runningMap.delete(key);
          }
        }
        const returned = back;
        setExiting((current) => {
          const next = new Map(current);
          for (let i = 0; i < returned.length; i += 1) next.delete(returned[i]!);
          return next;
        });
      }
    }
    // Fading copies mounted by the last exit state start their fade in every render.
    startExits(elements, doc);
    // A render that only adds or drops a fading row (the exit state) does nothing else: the
    // slides of the change itself keep running.
    if (drawnPlan.current === plan) return;
    drawnPlan.current = plan;
    const previousRows = drawnRows.current;
    drawnRows.current = rows;
    const viewport = options.viewport?.current ?? scrollerOf(root);
    // Places are in the list's content box: what `position: absolute` in the list means, so a
    // fading copy lands where its row was, scrolled or not, border or not.
    const box = root.getBoundingClientRect();
    const originLeft = box.left + root.clientLeft - root.scrollLeft;
    const originTop = box.top + root.clientTop - root.scrollTop;
    const clip = viewport.getBoundingClientRect();
    // Reads first: drawn shifts, then layout places (drawn box less its running slide).
    let shifts: Map<string, { x: number; y: number }> | undefined;
    for (const [id, element] of elements) {
      const shift = drawnShift(element);
      if (shift !== ZERO_SHIFT) {
        shifts ??= new Map();
        shifts.set(id, shift);
      }
    }
    const after = new Map<string, Place>();
    for (const [id, element] of elements) {
      if (element.dataset.syncExiting === "true") continue;
      const rect = element.getBoundingClientRect();
      const shift = shifts?.get(id) ?? ZERO_SHIFT;
      after.set(id, {
        x: rect.left - originLeft - shift.x,
        y: rect.top - originTop - shift.y,
        width: rect.width,
        height: rect.height,
      });
    }
    const activeRunning = running.current;
    if (activeRunning) {
      for (const [id, animation] of activeRunning) {
        if (elements.get(id)?.dataset.syncExiting === "true") continue;
        animation.cancel();
        activeRunning.delete(id);
      }
    }
    const before = places.current;
    places.current = after;
    const onScreenRange = (y: number, height: number) =>
      originTop + y + height > clip.top && originTop + y < clip.bottom;
    let animates: Set<string> | undefined;
    for (let i = 0; i < plan.rows.length; i += 1) {
      const row = plan.rows[i]!;
      if (row.animate) {
        animates ??= new Set<string>();
        animates.add(row.id);
      }
    }

    // Removals: hold the row where it was and fade it out (or drop it at once).
    if (previousRows && before && animates) {
      let leaving: Map<string, { row: R; index: number; place: Place }> | undefined;
      let previousIndexById: Map<string, number> | undefined;
      for (let i = 0; i < plan.rows.length; i += 1) {
        const planned = plan.rows[i]!;
        if (!planned.kinds.includes("remove") || !animates.has(planned.id)) continue;
        const place = before.get(planned.id);
        if (!place || !onScreenRange(place.y, place.height)) continue;
        if (!previousIndexById) {
          previousIndexById = new Map();
          for (let j = 0; j < previousRows.length; j += 1) previousIndexById.set(previousRows[j]!.id, j);
        }
        const index = previousIndexById.get(planned.id);
        if (index !== undefined) {
          leaving ??= new Map();
          leaving.set(planned.id, { row: previousRows[index]!, index, place });
        }
      }
      if (leaving) {
        const added = leaving;
        setExiting((current) => {
          const next = new Map(current);
          for (const [id, entry] of added) next.set(id, entry);
          return next;
        });
      }
    }
    if (!previousRows || plan.still !== undefined || reduced || motionOff) return;

    // Moves and pushes: every surviving row that changed place slides from where it is drawn.
    const move = spring("move");
    const { offsets, factors } = move;
    const progressLen = factors.length;
    for (const [id, is] of after) {
      const element = elements.get(id);
      const was = before?.get(id);
      if (!element) continue;
      if (!was) {
        if (animates?.has(id) && onScreenRange(is.y, is.height))
          track(id, element.animate(FADE_IN_KEYFRAMES, { duration: SYNC_FADES.fadeIn, easing: "ease-out" }), doc);
        continue;
      }
      const shift = shifts?.get(id) ?? ZERO_SHIFT;
      let dy = was.y + shift.y - is.y;
      const dx = was.x + shift.x - is.x;
      if (Math.abs(dx) < 0.5 && Math.abs(dy) < 0.5) continue;
      const seenBefore = onScreenRange(was.y + shift.y, was.height);
      if (!seenBefore && !onScreenRange(is.y, is.height)) continue;
      // Entering from off screen: start just past the visible edge.
      if (!seenBefore) {
        const top = clip.top - originTop;
        const bottom = clip.bottom - originTop;
        dy = was.y < top ? top - is.height - is.y : bottom - is.y;
      }
      const frames: Keyframe[] = [];
      for (let index = 0; index < progressLen; index += 1) {
        const factor = factors[index]!;
        frames.push({
          offset: offsets[index]!,
          transform: `translate(${(dx * factor).toFixed(2)}px, ${(dy * factor).toFixed(2)}px)`,
        });
      }
      track(id, element.animate(frames, { duration: move.durationMs }), doc);
    }
    ensureVisibilityWatch(doc);
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `rows` is represented by `plan`.
  }, [list, plan, items, pageHidden]);

  function ensureVisibilityWatch(doc: Document | null | undefined) {
    if (stopVisibility.current || !running.current?.size || typeof doc?.addEventListener !== "function") return;
    stopVisibility.current = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      cancelAllRunning();
      places.current?.clear();
      drawnPlan.current = undefined;
      drawnRows.current = undefined;
      setExiting((current) =>
        current.size > 0
          ? (EMPTY_EXITING_MAP as ReadonlyMap<string, { row: R; index: number; place: Place }>)
          : current,
      );
    }, doc);
  }

  function track(id: string, animation: Animation, doc?: Document | null) {
    const map = (running.current ??= new Map());
    map.set(id, animation);
    const done = () => {
      const active = running.current;
      if (active?.get(id) === animation) active.delete(id);
      if (!active || active.size === 0) clearVisibility();
    };
    animation.onfinish = done;
    animation.oncancel = done;
    if (doc) ensureVisibilityWatch(doc);
  }

  function startExits(elements: Map<string, HTMLElement>, doc: Document | null | undefined) {
    if (exiting.size === 0) return;
    for (const [id, gone] of exiting) {
      const key = exitKey(id);
      const element = elements.get(key);
      if (!element || running.current?.has(key)) continue;
      Object.assign(element.style, {
        position: "absolute",
        left: `${gone.place.x}px`,
        top: `${gone.place.y}px`,
        width: `${gone.place.width}px`,
        pointerEvents: "none",
      });
      const fade = element.animate(FADE_OUT_KEYFRAMES, {
        duration: spring("disappear").durationMs,
        easing: "ease-out",
        fill: "forwards",
      });
      track(key, fade, doc);
      fade.onfinish = () => {
        const active = running.current;
        if (active?.get(key) === fade) active.delete(key);
        if (!active || active.size === 0) clearVisibility();
        setExiting((current) => {
          if (!current.has(id)) return current;
          if (current.size === 1) {
            return EMPTY_EXITING_MAP as ReadonlyMap<string, { row: R; index: number; place: Place }>;
          }
          const next = new Map(current);
          next.delete(id);
          return next;
        });
      };
    }
  }

  useLayoutEffect(
    () => () => {
      cancelAllRunning();
    },
    [],
  );

  const renameSet = useMemo(() => {
    let set: Set<string> | undefined;
    for (let i = 0; i < plan.rows.length; i += 1) {
      const row = plan.rows[i]!;
      if (row.animate && row.kinds.includes("rename")) {
        set ??= new Set();
        set.add(row.id);
      }
    }
    return set ?? EMPTY_RENAME_SET;
  }, [plan]);
  const renames = useCallback((id: string) => renameSet.has(id), [renameSet]);
  return useMemo(() => ({ items, plan, renames }), [items, plan, renames]);
}
