// Each conversation's place on the chat detail ladder, the same four levels the agent chat's menu
// has (agent-session/acpmux/chatDetail.ts): Messages, Normal, Thinking, Verbose. Home Channels starts
// at Messages; a pick is this conversation's only (localStorage `cmux.home.detail`). The old
// Messages | Transcript choice (`cmux.home.presentation:<id>`) still reads: Transcript is Normal.
import { useSyncExternalStore } from "react";
import { CHAT_DETAILS, isChatDetail, type ChatDetail } from "../../agent-session/acpmux/chatDetail";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";

export type { ChatDetail } from "../../agent-session/acpmux/chatDetail";

const STORAGE_KEY = "cmux.home.detail";
const LEGACY_PREFIX = "cmux.home.presentation:";
/// The conversations whose own level is kept; the oldest choice goes first.
const LIMIT = 200;
/// Home Channels is the Chief's minimalist surface: it starts at Messages.
const DEFAULT_DETAIL: ChatDetail = "messages";

const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// Choices storage refused: this page keeps them for its lifetime, bounded to `LIMIT` in LRU order.
const fallback = new Map<string, ChatDetail>();
let storedCache: { raw: string | null; map: Record<string, unknown> } | undefined;
let storageAttached = false;
let stopVisibility: (() => void) | undefined;
let hiddenRaw: string | null | undefined;

function readRaw(): string | null {
  try {
    return typeof window === "undefined" ? null : window.localStorage.getItem(STORAGE_KEY);
  } catch {
    return null;
  }
}

function rememberFallback(conversation: string, level: ChatDetail): void {
  fallback.delete(conversation);
  fallback.set(conversation, level);
  while (fallback.size > LIMIT) {
    const oldest = fallback.keys().next().value;
    if (oldest === undefined) break;
    fallback.delete(oldest);
  }
}

function storedMap(): Record<string, unknown> {
  const raw = window.localStorage.getItem(STORAGE_KEY);
  if (storedCache && storedCache.raw === raw) return storedCache.map;
  const value = JSON.parse(raw ?? "null") as unknown;
  const map = value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
  storedCache = { raw, map };
  return map;
}

export function readDetail(conversation?: string): ChatDetail {
  if (!conversation) return DEFAULT_DETAIL;
  const kept = fallback.get(conversation);
  if (kept) {
    fallback.delete(conversation);
    fallback.set(conversation, kept);
    return kept;
  }
  try {
    if (typeof window === "undefined") return DEFAULT_DETAIL;
    const map = storedMap();
    const own = Object.hasOwn(map, conversation) ? map[conversation] : undefined;
    if (isChatDetail(own)) return own;
    return window.localStorage.getItem(LEGACY_PREFIX + conversation) === "transcript" ? "normal" : DEFAULT_DETAIL;
  } catch {
    return DEFAULT_DETAIL;
  }
}

export function setDetail(conversation: string, level: ChatDetail): void {
  try {
    const map = { ...storedMap() };
    delete map[conversation];
    map[conversation] = level;
    let count = 0;
    for (const key in map) {
      if (Object.hasOwn(map, key)) count += 1;
    }
    if (count > LIMIT) {
      let excess = count - LIMIT;
      for (const key in map) {
        if (!Object.hasOwn(map, key)) continue;
        delete map[key];
        excess -= 1;
        if (excess === 0) break;
      }
    }
    const raw = JSON.stringify(map);
    if (window.localStorage.getItem(STORAGE_KEY) !== raw) window.localStorage.setItem(STORAGE_KEY, raw);
    storedCache = { raw, map };
    if (hiddenRaw !== undefined) hiddenRaw = raw;
    // The new map wins; the old key is no longer needed.
    const legacyKey = LEGACY_PREFIX + conversation;
    if (window.localStorage.getItem(legacyKey) !== null) window.localStorage.removeItem(legacyKey);
    fallback.delete(conversation);
  } catch {
    // Storage can be unavailable; the choice still works for this page's lifetime.
    rememberFallback(conversation, level);
  }
  notifyListeners();
}

/// Test reset: every conversation starts at Messages again.
export function resetDetails(): void {
  fallback.clear();
  storedCache = undefined;
  if (hiddenRaw !== undefined) hiddenRaw = null;
  try {
    if (window.localStorage.getItem(STORAGE_KEY) !== null) window.localStorage.removeItem(STORAGE_KEY);
  } catch {
    // Nothing stored.
  }
  notifyListeners();
}

const onStorage = (event: StorageEvent) => {
  if (event.key === null || event.key === STORAGE_KEY || event.key.startsWith(LEGACY_PREFIX)) {
    storedCache = undefined;
    notifyListeners();
  }
};

function attachStorage(): void {
  if (storageAttached || typeof window === "undefined") return;
  window.addEventListener("storage", onStorage);
  storageAttached = true;
}

function detachStorage(): void {
  if (!storageAttached || typeof window === "undefined") return;
  window.removeEventListener("storage", onStorage);
  storageAttached = false;
}

function subscribe(listener: () => void): () => void {
  if (listeners.size === 0 && typeof window !== "undefined") {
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
          storedCache = undefined;
          notifyListeners();
        } else {
          hiddenRaw = undefined;
        }
      }
    }, doc);
  }
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    listeners.delete(listener);
    listenersSnapshot = null;
    if (listeners.size === 0) {
      detachStorage();
      stopVisibility?.();
      stopVisibility = undefined;
      hiddenRaw = undefined;
    }
  };
}

export function useDetail(conversation?: string): ChatDetail {
  return useSyncExternalStore(
    subscribe,
    () => readDetail(conversation),
    // Static renders (tests, galleries) read storage the same way; readDetail survives no window.
    () => readDetail(conversation),
  );
}

export function DetailToggle({ conversation, strings }: { conversation: string; strings: Strings }) {
  const detail = useDetail(conversation);
  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
    <div className="lg-presentation" role="group" aria-label={strings.t("presentation.label")}>
      {CHAT_DETAILS.map((value) => (
        <button
          key={value}
          type="button"
          aria-pressed={detail === value}
          onClick={() => setDetail(conversation, value)}
        >
          {strings.t(`detail.${value}`)}
        </button>
      ))}
    </div>
  );
}
