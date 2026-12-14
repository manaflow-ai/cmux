import { useEffect, useSyncExternalStore } from "react";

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
const listeners = new Set<() => void>();

/// Starts (or joins) the New Tab chunk's load.
export function loadNewTab(): Promise<NewTabModules> {
  if (loaded) return Promise.resolve(loaded);
  pending ??= importNewTab().then(
    (modules) => {
      loaded = modules;
      for (const listener of listeners) listener();
      return loaded;
    },
    (error: unknown) => {
      pending = undefined;
      throw error;
    },
  );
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
  void loadNewTab().catch(() => undefined);
}

/// Loads the chunk at the first idle moment after the page has drawn (no-op once loaded).
export function preloadNewTabWhenIdle(): void {
  if (loaded || pending || typeof window === "undefined") return;
  const start = () => void loadNewTab().catch(() => undefined);
  if (typeof window.requestIdleCallback === "function") window.requestIdleCallback(start, { timeout: 2000 });
  else setTimeout(start, 200);
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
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
    const attempt = (failures: number) => {
      loadNewTab().catch(() => {
        if (!live) return;
        timer = setTimeout(() => attempt(failures + 1), NEW_TAB_RETRY_MS[failures] ?? NEW_TAB_RETRY_MAX_MS);
      });
    };
    attempt(0);
    return () => {
      live = false;
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [modules]);
  return modules;
}

/// For tests: forget the loaded chunk.
export function resetNewTabForTests(importer: () => Promise<NewTabModules> = importChunk): void {
  loaded = undefined;
  pending = undefined;
  importNewTab = importer;
}
