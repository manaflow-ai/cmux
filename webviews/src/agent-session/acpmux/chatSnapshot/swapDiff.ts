// What the swap from the drawn copy to the live page changed on screen, read once in the swap's task,
// when both are laid out (the live root under the copy at opacity 0): the composer, its chips, the
// header, the transcript's last rows and the bottom stack's parts, in each. Then, for a few seconds,
// each change of the live bottom stack's height and what it holds. For `debug.agent_pane
// layout_watch` (layoutWatch.ts) and the relaunch-shift bench, which ask after the swap may be over.
// Leo, 2026-11-14: "too much render shift when the thing restarts to update".

import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden } from "../../../ui/visibleInterval";
import { SNAPSHOT_CHROME_ONLY_ATTRIBUTE } from "./shared";

type Box = { x: number; y: number; w: number; h: number };

const ROWS = ".cv-message, .cv-worked, .cv-tool, .cv-turn-actions";
/// How long the live stack's changes are kept after the swap.
const AFTER_MS = 4_000;
const MAX_CHANGES = 8;
const hasOwn = Object.prototype.hasOwnProperty;

function firstToken(node: Element): string {
  const cls = node.getAttribute("class");
  if (!cls) return node.tagName.toLowerCase();
  const space = cls.indexOf(" ");
  return space < 0 ? cls : cls.slice(0, space);
}

function boxOf(node: Element | null | undefined): Box | undefined {
  const rect = node?.getBoundingClientRect();
  if (!rect || rect.width <= 0 || rect.height <= 0) return undefined;
  return { x: Math.round(rect.x), y: Math.round(rect.y), w: Math.round(rect.width), h: Math.round(rect.height) };
}

/// The bottom stack's parts: each child's first class and height, in order.
function stackParts(dock: Element | null | undefined): string[] {
  if (!dock) return [];
  const children = dock.children;
  const out: string[] = [];
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    out.push(`${firstToken(child)} h${Math.round(child.getBoundingClientRect().height)}`);
  }
  return out;
}

function formatAskNode(node: Element): string {
  const style = getComputedStyle(node);
  const name = firstToken(node);
  const h = Math.round(node.getBoundingClientRect().height * 10) / 10;
  return `${name} h${h} m${style.marginTop}/${style.marginBottom} p${style.paddingTop}/${style.paddingBottom} f${style.fontFamily.slice(0, 24)} ${style.fontSize}/${style.lineHeight} w${style.whiteSpace}`;
}

/// The asks stack and what it holds, each with its height, margins, padding and font: what differs when
/// the stack does between the copy and the live page.
function askParts(scope: ParentNode): string[] {
  const stack = scope.querySelector(".acpmux-dock > .acpmux-asks-stack");
  if (!stack) return [];
  const out: string[] = [formatAskNode(stack)];
  const nodes = stack.querySelectorAll("*");
  const limit = Math.min(nodes.length, 23);
  for (let i = 0; i < limit; i += 1) {
    out.push(formatAskNode(nodes[i]!));
  }
  return out;
}

/// The type-scale variables where they decide the ask's size: on the page's root, the copy's root
/// stand-in, and each side's ask detail line.
const SCALE_VARS = ["--text-detail", "--cmux-interface-scale", "--acpmux-density-text", "--text-body"];
function scaleVars(node: Element | null | undefined): string {
  if (!node) return "none";
  const style = getComputedStyle(node);
  const parts: string[] = [];
  for (let i = 0; i < SCALE_VARS.length; i += 1) {
    const name = SCALE_VARS[i]!;
    parts.push(`${name}=${style.getPropertyValue(name).trim() || "unset"}`);
  }
  return parts.join(" ");
}

function boxesIn(scope: ParentNode): Record<string, Box> {
  const boxes: Record<string, Box> = {};
  const add = (name: string, node: Element | null | undefined) => {
    const box = boxOf(node);
    if (box) boxes[name] = box;
  };
  add("composer", scope.querySelector(".acpmux-composer"));
  add("dock", scope.querySelector(".acpmux-dock"));
  add("header", scope.querySelector("header, [role=banner]"));
  const chips = scope.querySelectorAll<HTMLElement>("button[data-menu]");
  for (let i = 0; i < chips.length; i += 1) {
    const chip = chips[i]!;
    add(`chip:${chip.dataset.menu}`, chip);
  }
  // A chrome-only copy hides its old-width rows with `visibility: hidden`, which still reports
  // non-zero bounding rects at the old width; comparing them against the live new-width rows would
  // fail every check and stall `swapChatSnapshot` for the full `SWAP_MATCH_MS` (600 ms).
  if (!scope.querySelector(`[${SNAPSHOT_CHROME_ONLY_ATTRIBUTE}]`)) {
    const rows = scope.querySelectorAll(ROWS);
    const total = rows.length;
    const start = Math.max(0, total - 3);
    const count = total - start;
    for (let i = 0; i < count; i += 1) {
      add(`row-${count - i}`, rows[start + i]);
    }
  }
  // The scroll rail and its first and last drawn ticks. A chat's ticks draw the frame after its first
  // paint (ThreadMinimap `ticksDrawn`), its list one spacer as tall until then: the rail's box was the
  // same, so the swap took that frame and the rail the copy drew whole went empty for about 120 ms,
  // then filled, on every relaunch (bench/first-load-after-restart.bench.ts TRACE=1 "rail rows 120 -> 0";
  // Leo, 2026-11-11: "this is so wack idk what happened after restarting the loading is so wack").
  const rail = scope.querySelector(".acpmux-minimap__rail");
  add("rail", rail);
  const ticks = rail?.querySelectorAll("[data-tick]");
  if (ticks?.length) {
    add("tick-first", ticks[0]);
    add("tick-last", ticks[ticks.length - 1]);
  }
  return boxes;
}

/// Whether the live page lays out what the copy shows: every part the copy has (the bottom stack, the
/// composer and its chips, the header, the last rows) is in the live page within a pixel. The swap waits
/// for it (live.ts `swapChatSnapshot`): a bottom ask the host answers after the chat is read (a folder's
/// trust) came into the stack 50 ms after the swap and drew every row up by its height.
export function liveMatchesCopy(copy: ParentNode, live: ParentNode): boolean {
  const a = boxesIn(copy);
  const b = boxesIn(live);
  for (const name in a) {
    if (!hasOwn.call(a, name)) continue;
    const x = a[name]!;
    const y = hasOwn.call(b, name) ? b[name] : undefined;
    if (!y || Math.max(Math.abs(x.x - y.x), Math.abs(x.y - y.y), Math.abs(x.w - y.w), Math.abs(x.h - y.h)) > 1)
      return false;
  }
  return true;
}

export type SwapDiff = {
  /// Elements whose box differs by more than a pixel, or that only one side has.
  changed: Record<string, { copy?: Box; live?: Box }>;
  copyStack: string[];
  liveStack: string[];
  copyAsk: string[];
  liveAsk: string[];
  vars: Record<string, string>;
  /// How long the swap waited for the live page to match the copy (``liveMatchesCopy``), and whether it did.
  held_ms?: number;
  matched?: boolean;
  /// The live stack's height changes after the swap, ms after it.
  after: { at_ms: number; h: number; parts: string[] }[];
};

let last: SwapDiff | undefined;

export function swapDiff(): SwapDiff | undefined {
  return last;
}

/// Reads both sides; called in the swap's task before the copy goes.
export function noteSwap(
  copy: ParentNode,
  live: ParentNode,
  view: Window,
  held?: { ms: number; matched: boolean },
): void {
  try {
    const a = boxesIn(copy);
    const b = boxesIn(live);
    const changed: SwapDiff["changed"] = {};
    for (const name in a) {
      if (!hasOwn.call(a, name)) continue;
      const x = a[name]!;
      const y = hasOwn.call(b, name) ? b[name] : undefined;
      if (!y || Math.max(Math.abs(x.x - y.x), Math.abs(x.y - y.y), Math.abs(x.w - y.w), Math.abs(x.h - y.h)) > 1) {
        changed[name] = y ? { copy: x, live: y } : { copy: x };
      }
    }
    for (const name in b) {
      if (!hasOwn.call(b, name) || hasOwn.call(a, name)) continue;
      changed[name] = { live: b[name]! };
    }
    const dock = live.querySelector(".acpmux-dock");
    const copyRootNode = copy.querySelector(".cmux-snapshot-root");
    const diff: SwapDiff = {
      changed,
      copyStack: stackParts(copy.querySelector(".acpmux-dock")),
      liveStack: stackParts(dock),
      copyAsk: askParts(copy),
      liveAsk: askParts(live),
      vars: {
        page: scaleVars(view.document.documentElement),
        pageStyle: (view.document.documentElement.getAttribute("style") ?? "").slice(0, 400),
        copyRoot: scaleVars(copyRootNode ?? copy.firstElementChild),
        copyRootStyle: (copyRootNode?.getAttribute("style") ?? "").slice(0, 400),
        copyDetail: scaleVars(copy.querySelector(".acpmux-trust-ask-detail")),
        liveDock: scaleVars(dock),
      },
      after: [],
    };
    if (held) {
      diff.held_ms = Math.round(held.ms);
      diff.matched = held.matched;
    }
    last = diff;
    if (!dock) return;
    const start = view.performance.now();
    let height = Math.round(dock.getBoundingClientRect().height);
    let stopped = false;
    let stopResize: () => void = () => {};
    let timer: ReturnType<typeof view.setTimeout> | undefined;
    const stopAll = () => {
      if (stopped) return;
      stopped = true;
      if (timer !== undefined) {
        view.clearTimeout(timer);
        timer = undefined;
      }
      stopResize();
    };
    stopResize = observeElementResize(dock, () => {
      const at = view.performance.now() - start;
      if (at > AFTER_MS || diff.after.length >= MAX_CHANGES) {
        stopAll();
        return;
      }
      if (isPageHidden(view.document)) return;
      const now = Math.round(dock.getBoundingClientRect().height);
      if (now === height) return;
      height = now;
      diff.after.push({ at_ms: Math.round(at), h: now, parts: stackParts(dock) });
      // The live ask once it came: its parts and the scale where it draws, against the copy's.
      if (diff.liveAsk.length === 0 && dock.querySelector(".acpmux-asks-stack")) {
        diff.liveAsk = askParts(live);
        diff.vars.liveDetail = scaleVars(live.querySelector(".acpmux-trust-ask-detail"));
      }
    });
    timer = view.setTimeout(stopAll, AFTER_MS);
  } catch {
    // A report only: the swap goes on.
  }
}
