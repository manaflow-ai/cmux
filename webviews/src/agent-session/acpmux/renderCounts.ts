// `cmux app chat perf`'s rerenders and layout shifts: which components React rendered again during a
// capture window, and what moved on screen with no input to explain it. Leo, 2026-11-30 01:06Z: "yeah
// this will likewise help with detecting layout shifts or rerenders and what the most frequent callers
// of things are plus hot paths and whatnot" (RFD 0242, goal 2).
//
// Rerenders: react-dom (production too) registers with `__REACT_DEVTOOLS_GLOBAL_HOOK__` once, when its
// module first runs, and then calls `onCommitFiberRoot` after every commit. So the hook must exist before
// react-dom loads: main.tsx imports this module first. Between captures the hook's whole cost is one
// boolean read per commit (`counting`); during a capture each commit walks only the part of the fiber
// tree React touched, as React DevTools does (a subtree whose parent kept its child list bailed out and is
// skipped whole). A component counts when its function ran this commit (React's PerformedWork flag) or it
// mounted. When a hook is already there (React DevTools, or the dev server's perf budgets,
// devkit/perfBudgets.ts), the commit is passed on to it.
//
// The shipped pane is minified, so a component's function name is one or two letters. Each row then also
// names the first DOM element the component draws by its first class (`y <div.acpmux-row>`), which is how
// a person finds it in the source; the dev server keeps the real names.
//
// Layout shifts: WebKit (the chat page's engine) has no `layout-shift` PerformanceObserver entry, so the
// capture's layout_shift read 0 there no matter what moved. While a capture runs, `ShiftSampler` reads
// the top of each visible transcript row (by `data-row-id`, in the scroller's content coordinates, so a
// scroll is not a shift) and of each `data-perf-still` surface (the composer and its hat, on screen) once
// per frame, and counts a move of `SHIFT_PX` or more with no key, pointer or wheel input in the last
// `INPUT_GRACE_MS`. That is at most `MAX_TRACKED` rect reads per frame, only inside the window: cheaper
// than a MutationObserver over the transcript, and it sees what a person sees (a row that moved), where
// a mutation count says only that something changed. A row that newly appeared is not a shift.

/** Components the report names, most rendered first; the rest add up in `other`. */
export const TOP_COMPONENTS = 20;
/** The most distinct component names one capture keeps. */
const MAX_NAMES = 400;
/** A move smaller than this is sub-pixel or rounding noise (perfBudgets' layoutShiftPx). */
export const SHIFT_PX = 8;
/** A move this soon after a key, pointer or wheel event is the person's doing, as Chromium's hadRecentInput. */
export const INPUT_GRACE_MS = 500;
/** The most elements read per frame. */
export const MAX_TRACKED = 64;

type Fiber = {
  tag: number;
  type: unknown;
  elementType: unknown;
  flags: number;
  child: Fiber | null;
  sibling: Fiber | null;
  alternate: Fiber | null;
  stateNode?: unknown;
};

// React's fiber tags (ReactWorkTags.js) and flags (ReactFiberFlags.js), stable since React 17.
const FunctionComponent = 0;
const ClassComponent = 1;
const HostComponent = 5;
const ForwardRef = 11;
const SimpleMemoComponent = 15;
const PerformedWork = 1;
function isComponentTag(tag: number): boolean {
  return tag === FunctionComponent || tag === ClassComponent || tag === ForwardRef || tag === SimpleMemoComponent;
}

export type RenderReport = {
  commits: number;
  renders: number;
  mounts: number;
  /** Re-renders (renders that were not mounts) by component, most first, at most TOP_COMPONENTS. */
  top: { component: string; renders: number; mounts: number }[];
  /** Renders of the components past the top list. */
  other: number;
  /** Whether component names look minified (the shipped pane): rows then carry the element they draw. */
  minified: boolean;
};

type Tally = { renders: number; mounts: number };

/** Counts one capture's commits; `walk` is what the hook calls per commit while counting. */
export class RenderTally {
  commits = 0;
  renders = 0;
  mounts = 0;
  private byName = new Map<string, Tally>();
  private overflow = 0;
  private shortNames = 0;
  private names = new WeakMap<object, string>();
  private walkStack: (Fiber | undefined)[] = [];

  /** One commit: `current` is the root's new tree. */
  commit(current: Fiber | null | undefined): void {
    this.commits += 1;
    if (current?.child) this.walk(current.child);
  }

  private walk(start: Fiber): void {
    // Iterative, sibling-first: a deep tree must not grow the stack.
    const stack = this.walkStack;
    let top = 0;
    stack[top++] = start;
    while (top > 0) {
      const fiber = stack[--top]!;
      stack[top] = undefined;
      if (fiber.sibling) stack[top++] = fiber.sibling;
      const before = fiber.alternate;
      const mount = before === null;
      if (isComponentTag(fiber.tag) && (mount || (fiber.flags & PerformedWork) !== 0)) this.count(fiber, mount);
      // A subtree whose fiber kept its child list bailed out: nothing under it rendered. That holds for
      // a memo wrapper too (memo(fn, compare), a MemoComponent fiber): one that draws, or whose inner
      // component has its own update, hands down a new inner fiber; one that bailed out keeps the inner
      // fiber it mounted, whose `alternate` stays null until it draws again, so walking into it read the
      // whole row as mounted on every commit.
      if (fiber.child && (mount || fiber.child !== before!.child)) stack[top++] = fiber.child;
    }
  }

  private count(fiber: Fiber, mount: boolean): void {
    const name = this.nameOf(fiber);
    this.renders += 1;
    if (mount) this.mounts += 1;
    let tally = this.byName.get(name);
    if (!tally) {
      if (this.byName.size >= MAX_NAMES) {
        this.overflow += 1;
        return;
      }
      tally = { renders: 0, mounts: 0 };
      this.byName.set(name, tally);
    }
    tally.renders += 1;
    if (mount) tally.mounts += 1;
  }

  private nameOf(fiber: Fiber): string {
    let type = fiber.type as { displayName?: string; name?: string; render?: unknown; type?: unknown } | null;
    if (fiber.tag === SimpleMemoComponent) type = (fiber.elementType as { type?: typeof type })?.type ?? type;
    if (type && fiber.tag === ForwardRef && typeof type.render === "function") type = type.render as typeof type;
    const key = type && (typeof type === "object" || typeof type === "function") ? (type as object) : null;
    const known = key ? this.names.get(key) : undefined;
    if (known) return known;
    const base = (type && (type.displayName || type.name)) || "(anonymous)";
    let name = base;
    if (base.length <= 2) {
      this.shortNames += 1;
      const element = firstElement(fiber);
      if (element) name = `${base} <${element}>`;
    }
    if (key) this.names.set(key, name);
    return name;
  }

  report(): RenderReport {
    const rows: { component: string; renders: number; mounts: number }[] = [];
    for (const [component, tally] of this.byName) {
      rows.push({ component, renders: tally.renders, mounts: tally.mounts });
    }
    rows.sort((a, b) => b.renders - b.mounts - (a.renders - a.mounts) || b.renders - a.renders);
    let other = this.overflow;
    if (rows.length > TOP_COMPONENTS) {
      for (let index = TOP_COMPONENTS; index < rows.length; index += 1) other += rows[index]!.renders;
      rows.length = TOP_COMPONENTS;
    }
    return {
      commits: this.commits,
      renders: this.renders,
      mounts: this.mounts,
      top: rows,
      other,
      minified: this.byName.size > 0 && this.shortNames * 2 > this.byName.size,
    };
  }
}

const WHITESPACE_RE = /\s+/;

function firstClassToken(raw: string | null | undefined): string {
  if (!raw) return "";
  const len = raw.length;
  let start = 0;
  while (start < len) {
    const code = raw.charCodeAt(start);
    if (code === 32 || code === 9 || code === 10 || code === 13 || code === 12) {
      start += 1;
      continue;
    }
    if (code >= 128) return raw.trim().split(WHITESPACE_RE)[0] ?? "";
    break;
  }
  if (start === len) return "";
  let end = start + 1;
  while (end < len) {
    const code = raw.charCodeAt(end);
    if (code === 32 || code === 9 || code === 10 || code === 13 || code === 12) break;
    if (code >= 128) return raw.trim().split(WHITESPACE_RE)[0] ?? "";
    end += 1;
  }
  return start === 0 && end === len ? raw : raw.slice(start, end);
}

/** The first host element under a component, as `tag.firstClass`, within a few levels; else null. */
function firstElement(fiber: Fiber): string | null {
  let node = fiber.child;
  for (let depth = 0; node && depth < 12; depth += 1) {
    if (node.tag === HostComponent) {
      const element = node.stateNode as { tagName?: string; getAttribute?(name: string): string | null } | null;
      const tag = (element?.tagName ?? String(node.type ?? "")).toLowerCase();
      const cls = firstClassToken(element?.getAttribute?.("class"));
      return cls ? `${tag}.${cls}` : tag;
    }
    node = node.child;
  }
  return null;
}

type Hook = {
  supportsFiber?: boolean;
  isDisabled?: boolean;
  renderers?: Map<number, unknown>;
  inject?: (renderer: unknown) => number;
  onCommitFiberRoot?: (id: number, root: { current?: Fiber }, ...rest: unknown[]) => void;
  onCommitFiberUnmount?: (...args: unknown[]) => void;
  onPostCommitFiberRoot?: (...args: unknown[]) => void;
  checkDCE?: () => void;
  [key: string]: unknown;
};

let tally: RenderTally | null = null;
let installed = false;

/** Puts the commit hook in place, once, chaining any hook already there. Must run before react-dom loads. */
export function installRenderHook(scope: Record<string, unknown> = globalThis as Record<string, unknown>): void {
  if (installed) return;
  installed = true;
  const existing = scope.__REACT_DEVTOOLS_GLOBAL_HOOK__ as Hook | undefined;
  if (existing && typeof existing === "object") {
    const next = existing.onCommitFiberRoot;
    existing.onCommitFiberRoot = function (id, root, ...rest) {
      if (tally) tally.commit(root?.current);
      if (typeof next === "function") next.call(this, id, root, ...rest);
    };
    return;
  }
  let ids = 0;
  const hook: Hook = {
    supportsFiber: true,
    renderers: new Map(),
    inject(renderer) {
      ids += 1;
      hook.renderers!.set(ids, renderer);
      return ids;
    },
    onCommitFiberRoot(_id, root) {
      if (tally) tally.commit(root?.current);
    },
    onCommitFiberUnmount() {},
    onPostCommitFiberRoot() {},
    checkDCE() {},
  };
  scope.__REACT_DEVTOOLS_GLOBAL_HOOK__ = hook;
}

/** Starts counting commits for one capture; `stop` ends it and returns the counts. */
export function startRenderCounts(): { stop(): RenderReport; installed: boolean } {
  const own = new RenderTally();
  tally = own;
  return {
    installed,
    stop() {
      if (tally === own) tally = null;
      return own.report();
    },
  };
}

export type ShiftReport = {
  /** `sampled`: this file's per-frame reads (WebKit); the capture says `observer` for Chromium's entries. */
  source: "sampled";
  count: number;
  /** The largest move, in CSS px. */
  max_px: number;
  /** Frames in which anything moved. */
  frames: number;
  /** What moved most often: a row's kind (its first class) or a still surface's name. */
  top: { what: string; count: number; max_px: number }[];
};

/** What the sampler reads; tests pass a fake. */
export type ShiftEnv = {
  now(): number;
  /** Each tracked element's key, label and top, in coordinates a scroll does not change. */
  positions(): { key: string; what: string; top: number }[];
  /** Calls `listener` on any key, pointer or wheel input; returns the undo. */
  onInput(listener: () => void): () => void;
};

export class ShiftSampler {
  private prevKeys: string[] = [];
  private prevTops: number[] = [];
  private prevLen = 0;
  private currKeys: string[] = [];
  private currTops: number[] = [];
  private inputAt = -Infinity;
  private count = 0;
  private maxPx = 0;
  private frames = 0;
  private byWhat = new Map<string, { count: number; max_px: number }>();
  private undo: () => void;

  constructor(private env: ShiftEnv) {
    this.undo = env.onInput(() => {
      this.inputAt = env.now();
    });
  }

  /** One frame: reads every tracked element and counts what moved since the last frame. */
  frame(): void {
    const now = this.env.now();
    const recentInput = now - this.inputAt < INPUT_GRACE_MS;
    const positions = this.env.positions();
    const len = positions.length;
    const prevKeys = this.prevKeys;
    const prevTops = this.prevTops;
    const prevLen = this.prevLen;
    const currKeys = this.currKeys;
    const currTops = this.currTops;
    let moved = false;
    let prevMap: Map<string, number> | undefined;
    for (let index = 0; index < len; index += 1) {
      const entry = positions[index]!;
      const key = entry.key;
      const top = entry.top;
      currKeys[index] = key;
      currTops[index] = top;
      if (recentInput || prevLen === 0) continue;
      let before: number | undefined;
      if (prevMap === undefined && index < prevLen && prevKeys[index] === key) {
        before = prevTops[index];
      } else {
        if (prevMap === undefined) {
          prevMap = new Map<string, number>();
          for (let j = 0; j < prevLen; j += 1) prevMap.set(prevKeys[j]!, prevTops[j]!);
        }
        before = prevMap.get(key);
      }
      if (before === undefined) continue;
      const px = Math.abs(top - before);
      if (px < SHIFT_PX) continue;
      moved = true;
      this.count += 1;
      if (px > this.maxPx) this.maxPx = px;
      let row = this.byWhat.get(entry.what);
      if (row === undefined) {
        row = { count: 1, max_px: px };
        this.byWhat.set(entry.what, row);
      } else {
        row.count += 1;
        if (px > row.max_px) row.max_px = px;
      }
    }
    if (moved) this.frames += 1;
    this.prevKeys = currKeys;
    this.prevTops = currTops;
    this.prevLen = len;
    this.currKeys = prevKeys;
    this.currTops = prevTops;
  }

  stop(): ShiftReport {
    this.undo();
    const top: { what: string; count: number; max_px: number }[] = [];
    for (const [what, row] of this.byWhat) {
      top.push({ what, count: row.count, max_px: Math.round(row.max_px) });
    }
    top.sort((a, b) => b.count - a.count);
    if (top.length > 10) top.length = 10;
    return { source: "sampled", count: this.count, max_px: Math.round(this.maxPx), frames: this.frames, top };
  }
}

/** The page's tracked elements: visible transcript rows in the scroller's content, and the still surfaces. */
export function browserShiftEnv(): ShiftEnv {
  return {
    now: () => performance.now(),
    positions() {
      const out: { key: string; what: string; top: number }[] = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      if (scroller) {
        const box = scroller.getBoundingClientRect();
        for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")) {
          if (out.length >= MAX_TRACKED) break;
          const rect = row.getBoundingClientRect();
          if (rect.bottom < box.top || rect.top > box.bottom) continue;
          let kind = "acpmux-row";
          const classes = row.classList;
          for (let index = 0; index < classes.length; index += 1) {
            const name = classes[index]!;
            if (name !== "acpmux-row") {
              kind = name;
              break;
            }
          }
          out.push({ key: `row:${row.dataset.rowId}`, what: kind, top: rect.top - box.top + scroller.scrollTop });
        }
      }
      for (const still of document.querySelectorAll<HTMLElement>("[data-perf-still]")) {
        if (out.length >= MAX_TRACKED) break;
        const name = still.dataset.perfStill ?? "still";
        out.push({ key: `still:${name}`, what: name, top: still.getBoundingClientRect().top });
      }
      return out;
    },
    onInput(listener) {
      const types = ["keydown", "pointerdown", "wheel", "touchstart"] as const;
      for (const type of types) window.addEventListener(type, listener, { capture: true, passive: true });
      return () => {
        for (const type of types) window.removeEventListener(type, listener, { capture: true });
      };
    },
  };
}
