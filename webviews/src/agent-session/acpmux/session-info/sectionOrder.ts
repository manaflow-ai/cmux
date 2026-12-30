// The order of Session Info's sections (SessionInfo.tsx): the person drags a section by its
// six-dot handle (SessionInfoGroup.tsx) anywhere in the panel, and the order stays (Leo, 2026-10-29:
// "Literally be the exact same situtaion as before but now you can fclick and drag to
// REARRANGE"; 2026-10-31: "The click drag" ... "Where is my parity"). Until a drag, the panel
// keeps its default order, so it is the one it was. The order is the person's, not a chat's: one
// localStorage key every pane reads, and a pane follows another's drag through the `storage` event.
// With no storage (a private window, a test) the page's own copy holds it.
//
// Stored shape: one array of section ids, top to bottom. The first version (#27291) stored an
// object of three per-block arrays (`{ about, made, running }`); it is read as those blocks one
// after another, each in the person's order, so nobody loses the order they made. An older pane
// reading the array finds no blocks in it and shows the default order; it never breaks.
import { useMemo, useSyncExternalStore } from "react";
import type { SessionInfoSectionId } from "./sessionInfoState";

export type SessionInfoGroupId = "about" | "made" | "running";

/// Each block's sections: where it runs, what it made, what it runs. A section's block draws the
/// hairlines (SessionInfoGroup.tsx): a hairline sits wherever two adjacent sections come from
/// different blocks. The order of the #27291 per-block format (parseOrder) is this one.
export const GROUP_SECTIONS: Readonly<Record<SessionInfoGroupId, readonly SessionInfoSectionId[]>> = {
  about: ["environment", "context", "usage", "connectors"],
  made: ["changes", "sources", "outputs"],
  running: ["subagents", "tasks"],
};

const GROUPS = Object.keys(GROUP_SECTIONS) as SessionInfoGroupId[];

/// The panel's Show more line, kept in the order as an item of its own: the sections above it are in
/// view, the ones under it fold away behind it until the person opens it. A drag across it pins a
/// section into view or tucks it away, and the order keeps where the line is (Lucas, 2026-11-05,
/// Session Info lab "Proposal"). An older pane reading the order drops the id it does not know.
export const MORE_LINE = "more" satisfies SessionInfoSectionId;

/// Every section in its default place, top to bottom: the machine (Cloud or this Mac), Context, what
/// it runs, then Sources and Outputs (Leo, 2026-11-03: "1. Machines
/// showing up so I know if it's cloud or not 2. context 3. Subagents/background tasks running 4.
/// Sources"). Under the Show more line: pull requests, Usage and Connectors. A person's saved order
/// (a drag) still wins over this one.
export const DEFAULT_ORDER: readonly SessionInfoSectionId[] = [
  "environment",
  "context",
  "subagents",
  "tasks",
  "sources",
  "outputs",
  MORE_LINE,
  "changes",
  "usage",
  "connectors",
];

/// Environment heads the panel and never moves: it is what the chat runs on, as ChatGPT's and Codex's
/// panels start with it, and its rows start with their own icons, so a grip beside it read as a stray
/// icon (Lucas, 2026-11-06: "the re order icon feels a bit weird here"). No grip; nothing drops above it.
export const PINNED_TOP: SessionInfoSectionId = "environment";

/// Whether section `id` has a grip (every one but the pinned head).
export const movable = (id: SessionInfoSectionId) => id !== PINNED_TOP;

/// The sections in view by default: every one above the Show more line.
export const PRIORITY_SECTIONS: readonly SessionInfoSectionId[] = DEFAULT_ORDER.slice(
  0,
  DEFAULT_ORDER.indexOf(MORE_LINE),
);

/// The sections under the Show more line by default.
export const MORE_SECTIONS: readonly SessionInfoSectionId[] = DEFAULT_ORDER.slice(DEFAULT_ORDER.indexOf(MORE_LINE) + 1);

const EMPTY_SECTION_IDS: readonly SessionInfoSectionId[] = [];
const MORE_SET: ReadonlySet<SessionInfoSectionId> = new Set(MORE_SECTIONS);
const DEFAULT_ORDER_SET: ReadonlySet<unknown> = new Set(DEFAULT_ORDER);
const SOURCES_INSERT_AT = DEFAULT_ORDER.indexOf("sources") + 1;
const GROUP_SECTION_SETS: Readonly<Record<SessionInfoGroupId, ReadonlySet<unknown>>> = {
  about: new Set(GROUP_SECTIONS.about),
  made: new Set(GROUP_SECTIONS.made),
  running: new Set(GROUP_SECTIONS.running),
};

/// The sections of `shown` that the panel's Show more hides while it is closed: every one under the
/// Show more line in `order`, the panel's whole order (sectionOrder). None is ever dropped: Show more
/// lists them all, and a reveal (a running line's count, the header's chip) opens it.
export function tuckedSections(
  shown: readonly SessionInfoSectionId[],
  order: readonly SessionInfoSectionId[] = shown,
): SessionInfoSectionId[] {
  const line = order.indexOf(MORE_LINE);
  if (line < 0 || line >= order.length - 1) return [];
  const afterLine = new Set<SessionInfoSectionId>();
  for (let i = line + 1; i < order.length; i += 1) afterLine.add(order[i]!);
  for (let i = 0; i <= line; i += 1) afterLine.delete(order[i]!);
  const out: SessionInfoSectionId[] = [];
  for (let i = 0; i < shown.length; i += 1) {
    const id = shown[i]!;
    if (id !== MORE_LINE && afterLine.has(id)) out.push(id);
  }
  return out;
}

export const ORDER_KEY = "cmux.agentPane.inspector.order";

type Order = readonly SessionInfoSectionId[];

const EMPTY_ORDER: Order = Object.freeze([]);
let page: Order = EMPTY_ORDER;
/// The storage text `page` was read from (undefined: not read yet).
let pageRaw: string | null | undefined;
/// The page's order is newer than storage's: storage is missing or refused the last write.
let unsaved = false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners() {
  if (listeners.size === 0) return;
  if (listenersSnapshot === null) {
    const snap: (() => void)[] = [];
    for (const listener of listeners) snap.push(listener);
    listenersSnapshot = snap;
  }
  const snap = listenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!();
}

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage ?? undefined;
  } catch {
    return undefined;
  }
}

function storedText(): string | null {
  try {
    return storage()?.getItem(ORDER_KEY) ?? null;
  } catch {
    return null;
  }
}

/// The known ids of `ids`, each once, in the order given.
function knownFromSet(ids: readonly unknown[], among: ReadonlySet<unknown>): SessionInfoSectionId[] {
  const seen = new Set<SessionInfoSectionId>();
  const out: SessionInfoSectionId[] = [];
  for (let i = 0; i < ids.length; i += 1) {
    const id = ids[i];
    if (among.has(id) && !seen.has(id as SessionInfoSectionId)) {
      seen.add(id as SessionInfoSectionId);
      out.push(id as SessionInfoSectionId);
    }
  }
  return out;
}

/// `order` with every id of `defaults` it lacks put after the one it follows by default.
function fill(
  order: readonly SessionInfoSectionId[],
  defaults: readonly SessionInfoSectionId[],
): SessionInfoSectionId[] {
  if (order.length === 0 && defaults === DEFAULT_ORDER) return DEFAULT_ORDER.slice();
  if (defaults === DEFAULT_ORDER && order.length === DEFAULT_ORDER.length) {
    let same = true;
    for (let i = 0; i < order.length; i += 1) {
      if (order[i] !== DEFAULT_ORDER[i]) {
        same = false;
        break;
      }
    }
    if (same) return order.slice();
  }
  const next = order.slice();
  const present = new Set<SessionInfoSectionId>(next);
  for (let at = 0; at < defaults.length; at += 1) {
    const id = defaults[at]!;
    if (present.has(id)) continue;
    let insertAt = 0;
    for (let p = at - 1; p >= 0; p -= 1) {
      const prior = defaults[p]!;
      if (present.has(prior)) {
        insertAt = next.indexOf(prior) + 1;
        break;
      }
    }
    next.splice(insertAt, 0, id);
    present.add(id);
  }
  return next;
}

export const isAppId = (id: unknown): id is `app:${string}#${string}` => {
  if (typeof id !== "string" || id.length < 7 || !id.startsWith("app:")) return false;
  const hash = id.indexOf("#", 4);
  return hash > 4 && hash < id.length - 1 && id.indexOf("#", hash + 1) < 0;
};

export function parseOrder(raw: string | null | undefined): Order {
  let value: unknown;
  try {
    value = raw ? JSON.parse(raw) : undefined;
  } catch {
    return [];
  }
  if (Array.isArray(value)) {
    const seen = new Set<SessionInfoSectionId>();
    const out: SessionInfoSectionId[] = [];
    for (let i = 0; i < value.length; i += 1) {
      const id = value[i];
      if ((DEFAULT_ORDER_SET.has(id) || isAppId(id)) && !seen.has(id as SessionInfoSectionId)) {
        seen.add(id as SessionInfoSectionId);
        out.push(id as SessionInfoSectionId);
      }
    }
    return out;
  }
  if (!value || typeof value !== "object") return [];
  // The per-block order of #27291: the blocks one after another, a block nobody dragged in its
  // default order.
  const blocks = value as Record<string, unknown>;
  const draggedByGroup: SessionInfoSectionId[][] = [];
  let anyDragged = false;
  for (let g = 0; g < GROUPS.length; g += 1) {
    const group = GROUPS[g]!;
    const rawGroup = blocks[group];
    const items = Array.isArray(rawGroup) ? knownFromSet(rawGroup, GROUP_SECTION_SETS[group]) : [];
    if (items.length > 0) anyDragged = true;
    draggedByGroup.push(items);
  }
  if (!anyDragged) return [];
  const out: SessionInfoSectionId[] = [];
  for (let g = 0; g < GROUPS.length; g += 1) {
    const filled = fill(draggedByGroup[g]!, GROUP_SECTIONS[GROUPS[g]!]);
    for (let i = 0; i < filled.length; i += 1) out.push(filled[i]!);
  }
  return out;
}

/// The order: storage's, read again whenever its text changed (another pane's drag, even one made
/// while no panel here listened), unless the page holds an order storage never took.
function read(): Order {
  if (unsaved) return page;
  const raw = storedText();
  if (raw !== pageRaw) {
    pageRaw = raw;
    page = parseOrder(raw);
  }
  return page;
}

function onStorage(event: StorageEvent) {
  if (event.key !== ORDER_KEY && event.key !== null) return;
  unsaved = false;
  notifyListeners();
}

function subscribe(listener: () => void) {
  if (listeners.size === 0) globalThis.addEventListener?.("storage", onStorage);
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) globalThis.removeEventListener?.("storage", onStorage);
  };
}

/// Every section in the person's order. A section the saved order lacks (new since the drag) takes
/// the place after the one it follows by default.
export function sectionOrder(
  order: Order = read(),
  apps: readonly SessionInfoSectionId[] = [],
): SessionInfoSectionId[] {
  // An order saved before the Show more line was an item has none: its less-used sections go under
  // the line, each in the person's order, so they stay folded away as they were.
  if (order.length > 0 && !order.includes(MORE_LINE)) {
    const above: SessionInfoSectionId[] = [];
    const below: SessionInfoSectionId[] = [];
    for (let i = 0; i < order.length; i += 1) {
      const id = order[i]!;
      if (MORE_SET.has(id)) below.push(id);
      else above.push(id);
    }
    above.push(MORE_LINE);
    for (let i = 0; i < below.length; i += 1) above.push(below[i]!);
    order = above;
  }
  let defaults: readonly SessionInfoSectionId[] = DEFAULT_ORDER;
  if (apps.length > 0) {
    let validApps: SessionInfoSectionId[] | undefined;
    for (let i = 0; i < apps.length; i += 1) {
      const app = apps[i]!;
      if (isAppId(app)) {
        if (validApps === undefined) validApps = [];
        validApps.push(app);
      }
    }
    if (validApps) {
      // Keep the built-in order unchanged. With Show more closed, installed app sections follow
      // Leo's four; with it open they still follow Sources. Saved positions always win.
      const merged = DEFAULT_ORDER.slice();
      merged.splice(SOURCES_INSERT_AT, 0, ...validApps);
      defaults = merged;
    }
  }
  const filled = fill(order, defaults);
  // An order saved before Environment was pinned may have moved it: it heads the list again.
  if (filled[0] === PINNED_TOP) return filled;
  const out: SessionInfoSectionId[] = [PINNED_TOP];
  for (let i = 0; i < filled.length; i += 1) {
    const id = filled[i]!;
    if (id !== PINNED_TOP) out.push(id);
  }
  return out;
}

export function useSectionOrder(apps: readonly SessionInfoSectionId[] = EMPTY_SECTION_IDS): SessionInfoSectionId[] {
  const order = useSyncExternalStore(subscribe, read, read);
  return useMemo(() => sectionOrder(order, apps), [order, apps]);
}

/// `shown` with `id` moved to index `to` of it.
export function moveTo(
  shown: readonly SessionInfoSectionId[],
  id: SessionInfoSectionId,
  to: number,
): SessionInfoSectionId[] {
  if (!movable(id)) return shown.slice();
  const next: SessionInfoSectionId[] = [];
  for (let i = 0; i < shown.length; i += 1) {
    const other = shown[i]!;
    if (other !== id) next.push(other);
  }
  // Nothing drops above the pinned head.
  const floor = next[0] === PINNED_TOP ? 1 : 0;
  next.splice(Math.max(floor, Math.min(to, next.length)), 0, id);
  return next;
}

/// The full order from the order of the shown sections: the hidden ones keep their slots.
export function mergeShown(full: readonly SessionInfoSectionId[], shown: readonly SessionInfoSectionId[]) {
  const shownSet = new Set(shown);
  const out: SessionInfoSectionId[] = [];
  let q = 0;
  for (let i = 0; i < full.length; i += 1) {
    const id = full[i]!;
    out.push(shownSet.has(id) ? (q < shown.length ? shown[q++]! : id) : id);
  }
  return out;
}

/// Saves the order from the order of the shown sections: the hidden ones keep their slots.
export function setSectionOrder(shown: readonly SessionInfoSectionId[], full?: readonly SessionInfoSectionId[]) {
  // A pointer drag can outlive a catalog refresh or another pane's storage write. Read that
  // write now, including uninstalled app IDs, and fill in every app the latest rendered list
  // knows (or the drop itself shows). Never let a drag-start snapshot erase a newer saved slot.
  const apps: SessionInfoSectionId[] = [];
  if (full) {
    for (let i = 0; i < full.length; i += 1) {
      const id = full[i]!;
      if (isAppId(id)) apps.push(id);
    }
  }
  for (let i = 0; i < shown.length; i += 1) {
    const id = shown[i]!;
    if (isAppId(id)) apps.push(id);
  }
  const latest = sectionOrder(read(), apps);
  const next = mergeShown(latest, shown);
  let identical = next.length === latest.length;
  if (identical) {
    for (let i = 0; i < next.length; i += 1) {
      if (next[i] !== latest[i]) {
        identical = false;
        break;
      }
    }
  }
  if (identical) return;
  page = next;
  const store = storage();
  try {
    const text = JSON.stringify(page);
    store?.setItem(ORDER_KEY, text);
    pageRaw = text;
    unsaved = !store;
  } catch {
    // Full or blocked storage: the page's copy holds it.
    unsaved = true;
  }
  notifyListeners();
}

/// Tests: forget the page's copy, so the next read is storage's.
export function resetSectionOrderForTests() {
  page = EMPTY_ORDER;
  pageRaw = undefined;
  unsaved = false;
}
