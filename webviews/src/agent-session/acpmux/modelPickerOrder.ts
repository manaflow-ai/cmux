// The order of the model picker's harness tabs (QuickModelColumns.tsx, QuickModelMenu.tsx; Lucas
// 2026-11-25: "make it so that the harnesses are re-arrangeable in the model picker (excluding
// star)"). A drag of a tab on the rail writes it; Starred always stays first. It is the viewer's
// order for every composer, kept in cmux-next.json as `agentPane.display.modelPickerOrder`, which
// the host sends with the chat's keys (chatDisplay.ts) and writes when a drag changes it
// (`pane.setDisplay`), as the model chip's logo choice is (modelChipIcon.ts). localStorage is only
// this launch's copy: the agent pages' store ends with the launch. Until the host's value comes,
// the launch's copy shows; once it came, it wins.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  changeChatDisplay,
  MODEL_PICKER_ORDER_KEY,
  notePickedElsewhere,
  pickedDisplayValue,
  subscribeChatDisplay,
} from "./chatDisplay";

const STORAGE_KEY = "cmux.acpmux.modelPickerOrder";
const EMPTY: readonly string[] = [];

function readList(value: unknown): readonly string[] {
  if (!Array.isArray(value) || value.length === 0) return EMPTY;
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string" && item !== "") out.push(item);
  }
  return out.length === 0 ? EMPTY : out;
}

function matchesFiltered(raw: readonly unknown[], target: readonly string[]): boolean {
  let idx = 0;
  for (let i = 0; i < raw.length; i += 1) {
    const item = raw[i];
    if (typeof item === "string" && item !== "") {
      if (idx >= target.length || target[idx] !== item) return false;
      idx += 1;
    }
  }
  return idx === target.length;
}

let cachedStored: { raw: string | null; list: readonly string[] } | undefined;

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

/// This launch's copy in storage.
function stored(): readonly string[] {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedStored && cachedStored.raw === raw) return cachedStored.list;
    if (raw === null) {
      cachedStored = { raw: null, list: EMPTY };
      return EMPTY;
    }
    let list: readonly string[] = EMPTY;
    try {
      list = readList(JSON.parse(raw));
    } catch {
      list = EMPTY;
    }
    cachedStored = { raw, list };
    return list;
  } catch {
    return EMPTY;
  }
}

/// The page's copy, for a page whose storage is blocked.
let local = stored();
/// The last answer, by content: `useSyncExternalStore` needs the same array while nothing changed.
let shown: readonly string[] = EMPTY;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}
let storageAttached = false;
let stopVisibility: (() => void) | undefined;
let hiddenRaw: string | null | undefined;

function same(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/** The tab keys in the person's order, first to last: the host's value once it came, else this launch's. */
export function modelPickerOrder(): readonly string[] {
  const kept = pickedDisplayValue(MODEL_PICKER_ORDER_KEY);
  if (kept === undefined) {
    if (!same(local, shown)) shown = local;
    return shown;
  }
  if (!Array.isArray(kept)) {
    if (shown.length !== 0) shown = EMPTY;
    return shown;
  }
  if (!matchesFiltered(kept, shown)) shown = readList(kept);
  return shown;
}

/** Keeps `order` (tab keys, first to last) for the picker in every composer; empty goes back to the default. */
export function setModelPickerOrder(order: readonly string[]) {
  const next = readList(order);
  if (same(next, modelPickerOrder())) return;
  local = next;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      if (next.length === 0) {
        storage.removeItem(STORAGE_KEY);
        cachedStored = { raw: null, list: EMPTY };
        if (hiddenRaw !== undefined) hiddenRaw = null;
      } else {
        const serialized = JSON.stringify(next);
        storage.setItem(STORAGE_KEY, serialized);
        cachedStored = { raw: serialized, list: next };
        if (hiddenRaw !== undefined) hiddenRaw = serialized;
      }
    }
  } catch {
    // A blocked store keeps the order for this page only.
  }
  // The default order is empty: the file keeps only a person's order.
  changeChatDisplay(MODEL_PICKER_ORDER_KEY, next.length === 0 ? null : next.slice());
  notifyListeners();
}

// One shared storage listener across all mounted subscribers so cross-tab changes parse JSON once.
function onStorage(event: StorageEvent) {
  if (event.key !== STORAGE_KEY && event.key !== null) return;
  local = stored();
  // Another page's order is the newest: it stands over the host's last value until the host's push.
  if (event.key === STORAGE_KEY) notePickedElsewhere(MODEL_PICKER_ORDER_KEY, local.length ? local.slice() : null);
  notifyListeners();
}

function attachStorage() {
  if (storageAttached) return;
  globalThis.addEventListener?.("storage", onStorage);
  storageAttached = true;
}

function detachStorage() {
  if (!storageAttached) return;
  globalThis.removeEventListener?.("storage", onStorage);
  storageAttached = false;
}

function subscribe(listener: () => void) {
  if (listeners.size === 0) {
    const doc = typeof document === "undefined" ? undefined : document;
    if (isPageHidden(doc)) {
      hiddenRaw = readRaw();
    } else {
      attachStorage();
    }
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detachStorage();
        hiddenRaw = readRaw();
      } else {
        attachStorage();
        const nextRaw = readRaw();
        if (nextRaw !== hiddenRaw) {
          hiddenRaw = undefined;
          cachedStored = undefined;
          local = stored();
          notePickedElsewhere(MODEL_PICKER_ORDER_KEY, local.length ? local.slice() : null);
          notifyListeners();
        } else {
          hiddenRaw = undefined;
        }
      }
    }, doc);
  }
  listeners.add(listener);
  listenersSnapshot = null;
  // The host's value came or changed.
  const unfollow = subscribeChatDisplay(listener);
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) {
      detachStorage();
      stopVisibility?.();
      stopVisibility = undefined;
      hiddenRaw = undefined;
    }
    unfollow();
  };
}

/** The person's tab order, re-rendering when a drag here or on another page, or the host, changes it. */
export function useModelPickerOrder(): readonly string[] {
  return useSyncExternalStore(subscribe, modelPickerOrder, modelPickerOrder);
}

/** `tabs` in the person's `order`: Starred first, then the tabs `order` names in its order, then the
 *  rest in their own (default) order. */
export function orderTabs<T extends { key: string; starred?: boolean }>(
  tabs: readonly T[],
  order: readonly string[],
): T[] {
  if (order.length === 0) return tabs.slice();
  const rank = new Map<string, number>();
  for (let i = 0; i < order.length; i += 1) rank.set(order[i]!, i);
  const starred: T[] = [];
  const named: T[] = [];
  const rest: T[] = [];
  for (let i = 0; i < tabs.length; i += 1) {
    const tab = tabs[i]!;
    if (tab.starred) starred.push(tab);
    else if (rank.has(tab.key)) named.push(tab);
    else rest.push(tab);
  }
  if (named.length > 1) named.sort((a, b) => rank.get(a.key)! - rank.get(b.key)!);
  const out = starred;
  for (let i = 0; i < named.length; i += 1) out.push(named[i]!);
  for (let i = 0; i < rest.length; i += 1) out.push(rest[i]!);
  return out;
}

/** The order after a drag moved the tab `key` to `to` among the movable tabs `keys` (Starred never
 *  among them), kept whole so a tab added later lands after them. */
export function movedOrder(keys: readonly string[], key: string, to: number): string[] {
  const from = keys.indexOf(key);
  if (from < 0) return keys.slice();
  const next: string[] = [];
  for (let i = 0; i < keys.length; i += 1) {
    const item = keys[i]!;
    if (item !== key) next.push(item);
  }
  next.splice(Math.max(0, Math.min(to, next.length)), 0, key);
  return next;
}

/** The saved order after a drag moved the tab `key` to `to` among the rail's movable tabs `shown`.
 *  A rail can show only some harnesses (a started chat lists its own and those it can continue in):
 *  a harness the order names that this rail does not show keeps its place, and the shown ones take
 *  the slots the shown ones had, in their new order. */
export function droppedOrder(saved: readonly string[], shown: readonly string[], key: string, to: number): string[] {
  const next = movedOrder(shown, key, to);
  if (saved.length === 0) return next;
  const visible = new Set(shown);
  const savedSet = new Set(saved);
  const out: string[] = [];
  let at = 0;
  for (let i = 0; i < saved.length; i += 1) {
    const item = saved[i]!;
    out.push(visible.has(item) ? next[at++]! : item);
  }
  for (let i = 0; i < shown.length; i += 1) {
    const item = shown[i]!;
    if (!savedSet.has(item)) out.push(next[at++]!);
  }
  return out;
}
