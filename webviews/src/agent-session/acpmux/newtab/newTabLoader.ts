import { useEffect, useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

// The two New Tab screens (NewTabScreen and the classic NewTabPage) load from their own chunk, not
// from the chat page's first script: a restored chat's first paint never draws them. The chunk
// loads the moment a pane shows New Tab, and otherwise at the first idle moment after the page
// has drawn, so a later Cmd-T draws New Tab in its first frame. A screen mounted before its chunk
// arrives draws nothing for those few milliseconds, then mounts once; a failed load is retried while
// a screen is mounted (useNewTabModules) and on the next preload, never cached as broken.

export type NewTabModules = {
  screen: typeof import("./NewTabScreen");
  page: typeof import("../NewTabPage");
};

const importChunk = (): Promise<NewTabModules> =>
  Promise.all([import("./NewTabScreen"), import("../NewTabPage")]).then(([screen, page]) => ({ screen, page }));
let importNewTab = importChunk;
let loaded: NewTabModules | undefined;
let pending: Promise<NewTabModules> | undefined;
let cancelDeferredPreload: (() => void) | undefined;
let deferredPreloadDoc: Document | undefined;
const IDLE_CALLBACK_OPTS = { timeout: 2000 } as const;
const SWALLOW = () => undefined;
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

function clearDeferredPreload(): void {
  cancelDeferredPreload?.();
  cancelDeferredPreload = undefined;
  deferredPreloadDoc = undefined;
}

/// Starts (or joins) the New Tab chunk's load.
export function loadNewTab(): Promise<NewTabModules> {
  clearDeferredPreload();
  if (loaded) return Promise.resolve(loaded);
  if (!pending) {
    pending = importNewTab().then(
      (modules) => {
        loaded = modules;
        notifyListeners();
        return loaded;
      },
      (error: unknown) => {
        pending = undefined;
        throw error;
      },
    );
  }
  return pending;
}

export function shouldEagerLoadNewTab(
  win: { __cmuxNewTabContext?: unknown } | undefined = typeof window === "undefined"
    ? undefined
    : (window as { __cmuxNewTabContext?: unknown }),
): boolean {
  return win?.__cmuxNewTabContext !== undefined;
}

// When the host injected New Tab context at document start, kick off the New Tab chunk immediately
// in parallel with React boot instead of waiting for LazyNewTabScreen to mount.
if (shouldEagerLoadNewTab()) {
  void loadNewTab().catch(SWALLOW);
}

/// Loads the chunk at the first idle moment after the page has drawn (deferred while parked/hidden).
export function preloadNewTabWhenIdle(): void {
  if (loaded || pending || typeof window === "undefined") return;
  const doc = typeof document === "undefined" ? undefined : document;
  if (cancelDeferredPreload) {
    if (deferredPreloadDoc === doc) return;
    clearDeferredPreload();
  }
  deferredPreloadDoc = doc;
  let idleHandle: number | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const clearPending = () => {
    if (idleHandle !== undefined && typeof window.cancelIdleCallback === "function") {
      window.cancelIdleCallback(idleHandle);
    }
    if (timer !== undefined) clearTimeout(timer);
    idleHandle = undefined;
    timer = undefined;
  };
  const start = () => {
    idleHandle = undefined;
    timer = undefined;
    if (isPageHidden()) return;
    clearDeferredPreload();
    void loadNewTab().catch(SWALLOW);
  };
  const arm = () => {
    if (loaded || pending || idleHandle !== undefined || timer !== undefined || isPageHidden()) return;
    if (typeof window.requestIdleCallback === "function") {
      idleHandle = window.requestIdleCallback(start, IDLE_CALLBACK_OPTS);
    } else {
      timer = setTimeout(start, 200);
    }
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) clearPending();
    else arm();
  });
  cancelDeferredPreload = () => {
    clearPending();
    stopVisibility();
  };
  arm();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const current = () => loaded;

/// Render observation for the native reveal gate; a context alone can still draw null.
export function useNewTabChunkDrawn(): boolean {
  return useSyncExternalStore(subscribe, current, current) !== undefined;
}

/// The waits between a mounted screen's failed chunk loads: then every NEW_TAB_RETRY_MAX_MS while it stays mounted.
export const NEW_TAB_RETRY_MS = [250, 500, 1000, 2000] as const;
export const NEW_TAB_RETRY_MAX_MS = 4000;

/// The chunk for a mounted screen, loaded until it arrives. One failed load used to be its last: this effect ran
/// again only when `modules` changed, which a rejection never does, so the screen drew null for good, the page's
/// paint report kept `newTabDrawn: false` and the host kept the pane's cover up (`chat-open not loaded in 10s
/// last_step=connected session=none`; Leo, 2026-11-28: "anyways it mostly just doesnt load").
export function useNewTabModules(): NewTabModules | undefined {
  const modules = useSyncExternalStore(subscribe, current, current);
  useEffect(() => {
    if (modules) return;
    let live = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let retryAt: number | undefined;
    let nextFailures = 0;
    let stopVisibility: (() => void) | undefined;
    const armRetry = () => {
      if (!live || timer !== undefined || retryAt === undefined || isPageHidden()) return;
      const remaining = retryAt - Date.now();
      if (remaining <= 0) {
        retryAt = undefined;
        attempt(nextFailures);
        return;
      }
      timer = setTimeout(() => {
        timer = undefined;
        retryAt = undefined;
        if (live) attempt(nextFailures);
      }, remaining);
    };
    const attempt = (failures: number) => {
      loadNewTab().catch(() => {
        if (!live) return;
        nextFailures = failures + 1;
        retryAt = Date.now() + (NEW_TAB_RETRY_MS[failures] ?? NEW_TAB_RETRY_MAX_MS);
        if (!stopVisibility) {
          stopVisibility = onPageVisibilityChange((hidden) => {
            if (!live || retryAt === undefined) return;
            if (hidden) {
              if (timer !== undefined) clearTimeout(timer);
              timer = undefined;
            } else {
              armRetry();
            }
          });
        }
        armRetry();
      });
    };
    attempt(0);
    return () => {
      live = false;
      if (timer !== undefined) clearTimeout(timer);
      stopVisibility?.();
    };
  }, [modules]);
  return modules;
}

/// For tests: forget the loaded chunk.
export function resetNewTabForTests(importer: () => Promise<NewTabModules> = importChunk): void {
  clearDeferredPreload();
  loaded = undefined;
  pending = undefined;
  importNewTab = importer;
}
