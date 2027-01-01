// `debug.agent_pane {action: "layout_watch"}` (DEBUG automation): what moved on the page after it
// first showed its content. The click-through check (scripts/cmux-next/clickthrough-live.py) calls
// it right after a chat or workspace switch. Every frame for `ms` it reads the frames of the
// composer, its chips, the header and the transcript's rows; once the composer and the transcript
// (or the empty chat) are drawn, that frame is the first paint, and any element that later moves
// or resizes by more than `tolerance` px, or appears only later, is reported. Leo 2026-10-18: "we
// know the final layout", so after first paint nothing may jump. A New Tab page has neither composer
// nor transcript: its own parts are read by name, and its first paint is the frame with its box and field.
// There are 2 New Tab pages, the Classic one (root `.acpmux-newtab`) and the default one (root `.nt-screen`,
// its box `.nt-box`, its field `.nt-field`): the reply names the page that it read (`new_tab_page`) and has
// the first frame in which that page's root has a box (`root_ms`). Each `_page_ms` is the same frame as a
// time from the page's own start (performance.now()), so a field that comes long after its root shows, also
// when the watch starts late. A frame here is a frame of the page's script, not a frame on the screen.

import { chatSnapshotReport } from "./chatSnapshot/live";
import { relaunchWatchReport } from "./relaunchWatch";
import { SNAPSHOT_HOST_TAG } from "./chatSnapshot/shared";

export type LayoutWatchOptions = { ms?: number; tolerance?: number };

type Box = { x: number; y: number; w: number; h: number };
type Frame = {
  at: number;
  boxes: Map<string, Box>;
  scrollTop: number;
  empty: boolean;
  copy: boolean;
  /// The transcript's scroll height and its last rows' names and heights: what grew when it grew.
  scrollHeight: number;
  tail: string[];
  /// The scroller's parts (each child's class and height, the rows' drawn translate, the stack under
  /// them): read only for frames the report keeps (the first, the swap, a height change).
  parts: () => Record<string, unknown>;
};

const ROWS = ".cv-message, .cv-worked, .cv-tool, .cv-turn-actions";
const MAX_ROWS = 40;
/// The New Tab page's parts inside `.acpmux-newtab` (NewTabPage.tsx), each class without its `acpmux-`: the
/// box with the field and the kinds, the line under them with the project's chip (ProjectChooser.tsx), the
/// footer, the suggestions, a failed open and the actions. A second node of a class is `NAME:1`. That page
/// has no composer and no transcript row.
const NEW_TAB_PARTS = [
  "newtab-box",
  "newtab-row",
  "newtab-field",
  "newtab-switch",
  "newtab-kind",
  "newtab-under",
  "newtab-context",
  "project-button",
  "newtab-chip",
  "send",
  "newtab-foot",
  "omni",
  "omni-row",
  "newtab-failed",
  "newtab-actions",
  "newtab-all",
];
/// The default New Tab page's parts inside `.nt-screen` (newtab/NewTabScreen.tsx and its blocks), each by its
/// class: the composer with the strip above its box, the box, the input, the field's slot, the field, the
/// pickers and the foot; the toolbar; the room that the composer keeps in the list layout; the stage with its
/// cards; the player, the open tabs, the chats with their cards, and the list of all chats. A
/// second node of a class is `NAME:1`. The list of suggestions (`nt-rows`) is drawn in a layer of the
/// document, outside the root (ui/Popover.tsx): it is read in the whole document while the root is there.
export const NEW_TAB_SCREEN_PARTS = [
  "nt-composer",
  "nt-above",
  "nt-location",
  "nt-box",
  "nt-input",
  "nt-field-slot",
  "nt-field",
  "nt-pickers",
  "nt-foot",
  "nt-toolbar",
  "nt-composer-room",
  "nt-stage",
  "nt-stage-cards",
  "nt-stage-card",
  "nt-player",
  "nt-open-tabs",
  "nt-chats",
  "nt-cards",
  "nt-card",
  "nt-all",
  "nt-rows",
];

/// Row names that match between the drawn copy and the live page (chatSnapshot/), so the swap from one
/// to the other scores as what the person sees: a row is its kind and text, counted from the
/// transcript's end among rows that read the same. The copy leaves out-of-view rows out and the live
/// page renders more above, so counting from the end keeps the names on screen the same in both.
const WHITESPACE_RE = /\s+/g;

function rowKind(row: Element): string {
  const classes = row.classList;
  for (let i = 0; i < ROW_KINDS.length; i += 1) {
    const name = ROW_KINDS[i]!;
    if (classes.contains(name)) return name;
  }
  return "row";
}

function rowNames(rows: ArrayLike<Element>, from = 0): string[] {
  const count = rows.length - from;
  if (count <= 0) return [];
  const seen = new Map<string, number>();
  const named: string[] = [];
  for (let index = rows.length - 1; index >= from; index -= 1) {
    const row = rows[index]!;
    const kind = rowKind(row);
    const text = (row.textContent ?? "").replace(WHITESPACE_RE, " ").trim().slice(0, 48);
    const key = `${kind}:${text}`;
    const next = (seen.get(key) ?? 0) + 1;
    seen.set(key, next);
    named[index - from] = next > 1 ? `row#${key}~${next}` : `row#${key}`;
  }
  return named;
}
const ROW_KINDS = ["cv-message", "cv-worked", "cv-tool", "cv-turn-actions"];

/// What the person sees: the drawn copy's shadow root while it shows (the live page under it is at
/// opacity 0 and lays out unseen), else the page.
function shownScope(): { scope: ParentNode; copy: boolean } {
  const host = document.querySelector<HTMLElement>(SNAPSHOT_HOST_TAG);
  const root = host?.shadowRoot;
  if (host && root && host.style.visibility !== "hidden") return { scope: root, copy: true };
  return { scope: document, copy: false };
}

function boxOf(node: Element): Box | undefined {
  const rect = node.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return undefined;
  return { x: Math.round(rect.x), y: Math.round(rect.y), w: Math.round(rect.width), h: Math.round(rect.height) };
}

/// The transcript's scroller: the tallest scrollable element holding a row.
function scroller(scope: ParentNode): Element | undefined {
  const row = scope.querySelector(ROWS);
  for (let node = row?.parentElement; node; node = node.parentElement) {
    if (node.scrollHeight > node.clientHeight + 1 && getComputedStyle(node).overflowY !== "visible") return node;
  }
  return undefined;
}

function read(start: number): Frame {
  const { scope, copy } = shownScope();
  const boxes = new Map<string, Box>();
  const add = (name: string, node: Element | null | undefined) => {
    const box = node && boxOf(node);
    if (box) boxes.set(name, box);
  };
  add("composer", scope.querySelector(".acpmux-composer"));
  for (const chip of scope.querySelectorAll<HTMLElement>("button[data-menu]")) add(`chip:${chip.dataset.menu}`, chip);
  add("header", scope.querySelector("header, [role=banner]"));
  const rows = scope.querySelectorAll(ROWS);
  // The newest rows are the ones on screen when a chat opens at its latest message.
  const from = Math.max(0, rows.length - MAX_ROWS);
  const named = rowNames(rows, from);
  for (let index = from; index < rows.length; index += 1) add(named[index - from]!, rows[index]);
  const list = scroller(scope);
  const tail: string[] = [];
  const tailStart = Math.max(from, rows.length - 3);
  for (let index = tailStart; index < rows.length; index += 1) {
    const name = named[index - from]!;
    const box = boxes.get(name);
    tail.push(`${name.slice(0, 40)} h${box ? box.h : 0}`);
  }
  const newTab = document.querySelector(".acpmux-newtab");
  add("newtab", newTab);
  if (newTab) {
    for (let i = 0; i < NEW_TAB_PARTS.length; i += 1) {
      const part = NEW_TAB_PARTS[i]!;
      const nodes = newTab.querySelectorAll(`.acpmux-${part}`);
      for (let index = 0; index < nodes.length; index += 1) add(index ? `${part}:${index}` : part, nodes[index]);
    }
  }
  const screen = document.querySelector(".nt-screen");
  add("nt-screen", screen);
  if (screen) {
    for (let i = 0; i < NEW_TAB_SCREEN_PARTS.length; i += 1) {
      const part = NEW_TAB_SCREEN_PARTS[i]!;
      const nodes = (part === "nt-rows" ? document : screen).querySelectorAll(`.${part}`);
      const limit = Math.min(nodes.length, MAX_ROWS);
      for (let index = 0; index < limit; index += 1) add(index ? `${part}:${index}` : part, nodes[index]);
    }
  }
  return {
    at: performance.now() - start,
    boxes,
    scrollTop: Math.round(list?.scrollTop ?? 0),
    empty: emptyChat(scope),
    copy,
    scrollHeight: Math.round(list?.scrollHeight ?? 0),
    tail,
    parts: partsOf(list, scope),
  };
}

/// A snapshot of the scroller's parts now, read when the report asks (the frame's own boxes are read at once).
function firstToken(value: string): string {
  const space = value.indexOf(" ");
  return space < 0 ? value : value.slice(0, space);
}

function partsOf(list: Element | undefined, scope: ParentNode): () => Record<string, unknown> {
  const children: string[] = [];
  if (list) {
    const count = Math.min(list.children.length, 6);
    for (let i = 0; i < count; i += 1) {
      const child = list.children[i]!;
      const style = getComputedStyle(child);
      const token = firstToken((child.className || child.tagName).toString());
      children.push(
        `${token} h${Math.round(child.getBoundingClientRect().height)} t${style.translate} p${style.paddingBottom}`,
      );
    }
  }
  const dock = scope.querySelector(".acpmux-composer")?.parentElement;
  const dockBox = dock && boxOf(dock);
  const view = list && boxOf(list);
  return () => ({ children, dock: dockBox, view });
}

function hasRowBox(boxes: ReadonlyMap<string, Box>): boolean {
  for (const name of boxes.keys()) {
    if (name.startsWith("row#")) return true;
  }
  return false;
}

function countRowBoxes(boxes: ReadonlyMap<string, Box>): number {
  let count = 0;
  for (const name of boxes.keys()) {
    if (name.startsWith("row#")) count += 1;
  }
  return count;
}

const shown = (frame: Frame) =>
  (frame.boxes.has("composer") && (frame.empty || hasRowBox(frame.boxes))) ||
  (frame.boxes.has("newtab-box") && frame.boxes.has("newtab-field")) ||
  (frame.boxes.has("nt-box") && frame.boxes.has("nt-field"));
const emptyChat = (scope: ParentNode) =>
  scope.querySelectorAll(ROWS).length === 0 && document.body.innerText.trim().length > 0;

export async function layoutWatch(options: LayoutWatchOptions = {}): Promise<Record<string, unknown>> {
  const ms = Math.max(100, Math.min(options.ms ?? 1500, 10_000));
  const tolerance = options.tolerance ?? 1;
  const start = performance.now();
  // When the watch began on the wall clock, so a caller times its frames from its own action: the call may
  // reach the page well after it was asked (a Chromium page still starting, PageWebView.callPageScript).
  // Date.now(), not timeOrigin + now(): a page that lived through a sleep has a monotonic clock behind the wall.
  const startedWallMs = Date.now();
  const frames: Frame[] = [];
  while (performance.now() - start < ms) {
    frames.push(read(start));
    await new Promise((resolve) => requestAnimationFrame(resolve));
  }
  // The first frame in which a New Tab page's root has a box, and which of the 2 pages it is (none on a
  // chat's page). `start` is the page's own time at the watch's start, so `start + at` is from the page's start.
  const rooted = frames.find((frame) => frame.boxes.has("newtab") || frame.boxes.has("nt-screen"));
  const root = {
    new_tab_page: !rooted ? null : rooted.boxes.has("newtab") ? "classic" : "default",
    root_ms: rooted ? Math.round(rooted.at) : null,
    root_page_ms: rooted ? Math.round(start + rooted.at) : null,
  };
  const first = frames.findIndex(shown);
  if (first < 0)
    return {
      frames: frames.length,
      started_wall_ms: startedWallMs,
      first_content_ms: null,
      first_content_page_ms: null,
      ...root,
      first_rows: 0,
      new_tab: null,
      shifts: [],
      appeared: [],
      scroll_jumps: [],
    };
  const base = frames[first]!;
  const shifts: Record<string, unknown>[] = [];
  const appeared: Record<string, unknown>[] = [];
  const seen = new Set(base.boxes.keys());
  const moved = new Set<string>();
  // A scroll offset compares within one document only: the copy's scroller and the live page's are two
  // elements, and their rows' boxes already score the swap.
  const scrollJumps: { at_ms: number; scroll_top: number }[] = [];
  // What the transcript's end was when its height changed: a row that came or grew late shows here.
  const grew: {
    at_ms: number;
    scroll_height: number;
    scroll_top: number;
    tail: string[];
    parts: Record<string, unknown>;
  }[] = [];
  let swappedFrame: Frame | undefined;
  let before = base;
  for (let i = first + 1; i < frames.length; i += 1) {
    const frame = frames[i]!;
    for (const [name, box] of frame.boxes) {
      const was = base.boxes.get(name);
      if (!was) {
        if (!seen.has(name)) {
          seen.add(name);
          appeared.push({ element: name, at_ms: Math.round(frame.at), box });
        }
        continue;
      }
      const delta = Math.max(
        Math.abs(box.x - was.x),
        Math.abs(box.y - was.y),
        Math.abs(box.w - was.w),
        Math.abs(box.h - was.h),
      );
      if (delta > tolerance && !moved.has(name)) {
        moved.add(name);
        shifts.push({ element: name, at_ms: Math.round(frame.at), from: was, to: box });
      }
    }
    if (before.copy === frame.copy) {
      if (Math.abs(frame.scrollTop - before.scrollTop) > tolerance) {
        scrollJumps.push({ at_ms: Math.round(frame.at), scroll_top: frame.scrollTop });
      }
      if (grew.length < 8 && Math.abs(frame.scrollHeight - before.scrollHeight) > tolerance) {
        grew.push({
          at_ms: Math.round(frame.at),
          scroll_height: frame.scrollHeight,
          scroll_top: frame.scrollTop,
          tail: frame.tail,
          parts: frame.parts(),
        });
      }
    } else if (!swappedFrame && before.copy && !frame.copy) {
      swappedFrame = frame;
    }
    before = frame;
  }
  return {
    frames: frames.length,
    started_wall_ms: startedWallMs,
    first_content_ms: Math.round(base.at),
    first_content_page_ms: Math.round(start + base.at),
    ...root,
    // The transcript rows the first paint drew: 0 when it was the empty chat (or a page still loading its
    // transcript, which reads the same), so a caller that opened a chat with messages can tell them apart.
    first_rows: countRowBoxes(base.boxes),
    elements: base.boxes.size,
    // A New Tab page's first paint: each part's box by name (null on a chat's page).
    new_tab: base.boxes.has("newtab-box") || base.boxes.has("nt-box") ? Object.fromEntries(base.boxes) : null,
    // The chat's drawn copy (chatSnapshot/): when it painted and when the live page took over, in
    // the page's own clock (ms since the document began), or why none drew, and the page's writes.
    snapshot: chatSnapshotReport(),
    first_from_copy: base.copy,
    swap_ms: swappedFrame ? Math.round(swappedFrame.at) : null,
    first_parts: { scroll_top: base.scrollTop, scroll_height: base.scrollHeight, ...base.parts() },
    swap_parts: swappedFrame
      ? { scroll_top: swappedFrame.scrollTop, scroll_height: swappedFrame.scrollHeight, ...swappedFrame.parts() }
      : null,
    shifts,
    appeared,
    scroll_jumps: scrollJumps,
    // What redid itself on the read chat since the bundle started (relaunchWatch.ts), or null with no launch harness.
    relaunch: relaunchWatchReport(),
    grew,
  };
}

/// The composer's chips as drawn: each shown `data-menu` button's visible label (a copy laid out
/// off screen to measure the row has no box and is skipped), and the access chip as `Mode`.
export function composerChips(): Record<string, string> {
  const chips: Record<string, string> = {};
  for (const chip of document.querySelectorAll<HTMLElement>("button[data-menu]")) {
    const name = chip.dataset.menu;
    if (!name || name in chips || !boxOf(chip)) continue;
    chips[name] = label(chip);
  }
  // The access chip (a menu, or its stand-in before the chat reports its modes) has no data-menu.
  if (!("Mode" in chips)) {
    const access = firstVisible(".acpmux-access-trigger");
    if (access) chips.Mode = label(access);
  }
  return chips;
}

function firstVisible(selector: string): HTMLElement | undefined {
  const nodes = document.querySelectorAll<HTMLElement>(selector);
  for (let i = 0; i < nodes.length; i += 1) {
    const node = nodes[i]!;
    if (boxOf(node)) return node;
  }
  return undefined;
}

/// The composer's controls' boxes as drawn (CSS pixels, rounded to a tenth): the model chip, the access (mode)
/// chip, the effort chip and the location strip's chips. A mode switch, a Cloud pick or a Cloud start must leave
/// the model chip where it was (cmux#53226: "make sure that the model picker doesn't move around").
export function composerFrames(): Record<string, { x: number; y: number; width: number; height: number }> {
  const frames: Record<string, { x: number; y: number; width: number; height: number }> = {};
  const round = (value: number) => Math.round(value * 10) / 10;
  const add = (name: string, selector: string) => {
    const node = firstVisible(selector);
    if (!node) return;
    const rect = node.getBoundingClientRect();
    frames[name] = { x: round(rect.left), y: round(rect.top), width: round(rect.width), height: round(rect.height) };
  };
  add("model", ".acpmux-model .acpmux-picker-button");
  add("access", ".acpmux-access-trigger");
  add("effort", ".acpmux-effort .acpmux-picker-button");
  add("folder", ".acpmux-composer-context .acpmux-location-leading");
  add("where", '.acpmux-location-picker[data-kind="computer"]');
  add("send", ".acpmux-send");
  return frames;
}

const label = (node: HTMLElement) =>
  (node.innerText || node.getAttribute("aria-label") || "").replace(WHITESPACE_RE, " ").trim();
