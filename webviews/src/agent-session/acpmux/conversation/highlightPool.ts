// The pane's code highlighting runs off the main thread: Pierre's worker pool, its workers
// started from `highlight-worker.js` beside the bundled page (Pierre's worker with the pane's
// trimmed shiki, built by scripts/cmux-next/build-agent-pane-web.sh). A worker takes its policy from its own response,
// so both hosts serve it with one that allows no network (AgentPaneSchemeHandler, PageCSP).
// The dev server serves no built worker. Transcript code cards stay plain there or after a worker
// failure, so Pierre's main-thread fallback cannot interrupt a streaming reply (HighlightedCode.tsx).
//
// Memory lifecycle: every cmux-page:// agent tab shares one Chromium renderer process, so live
// idle highlight workers and large AST caches multiply across tabs. When a tab stays hidden past
// HIDDEN_HIGHLIGHT_SUSPEND_MS (or on pagehide), its idle Shiki workers are suspended (terminating
// the DedicatedWorker threads) and off-screen AST cache entries past HIDDEN_HIGHLIGHT_CACHE_ENTRIES
// are trimmed. Visible tabs also suspend idle workers after IDLE_HIGHLIGHT_SUSPEND_MS while keeping
// their full AST cache warm. Returning to the tab reuses painted DOM & cached viewport cards with
// zero flicker, and new highlight jobs transparently restart a worker on demand.
import { WorkerPoolManager } from "@pierre/diffs/worker";
import type { SupportedLanguages } from "@pierre/diffs";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { AGENT_DIFF_THEME, AGENT_DIFF_THEME_LIGHT, registerAgentDiffTheme } from "../diffTheme";
import { MAX_TOKENIZED_LINE } from "./highlightLimits";
import { WatchedWorker } from "./highlightWatchdog";

/// The worker's file, beside the page.
export const HIGHLIGHT_WORKER_FILE = "highlight-worker.js";
/// Two workers: a fence stuck in one grammar leaves the other for the rest of the reply.
const POOL_SIZE = 2;
/// Highlighted code cards the pool keeps for a card that mounts again (Pierre's default is 100): a long chat
/// scrolled up and back down passes more cards than that, and a card evicted draws plain until re-highlighted.
export const HIGHLIGHT_CACHE_ENTRIES = 512;
/// Most-recently-used AST entries retained per cache while a tab stays hidden so switching back paints
/// the viewport from cache without flicker while shedding off-screen HAST trees.
export const HIDDEN_HIGHLIGHT_CACHE_ENTRIES = 32;
/// Grace period after a tab hides before suspending its highlight workers and trimming AST caches
/// (rapid tab switches back stay warm). Mutable object so tests can shorten it deterministically.
export const highlightHiddenSuspend = { ms: 15_000 };
/// Idle timeout for suspending quiet highlight workers on a visible tab while preserving its AST cache.
export const highlightIdleSuspend = { ms: 60_000 };

/// Pierre bakes `lineDiffType` into a worker's render options. Keep one pool per mode so a
/// word-diff request never races a plain-diff request while changing the worker's options.
export type HighlightLineDiffType = "none" | "word-alt";

/// Whether a page at `protocol` is the bundled page, which ships the worker.
export function usesHighlightWorker(protocol: string): boolean {
  return protocol === "cmux-agent:" || protocol === "cmux-page:";
}

/// Starts one module worker from the page's own origin (`base` is the page's URL).
export function highlightWorkerFactory(base: string, WorkerConstructor: typeof Worker = Worker): () => Worker {
  return () => new WorkerConstructor(new URL(HIGHLIGHT_WORKER_FILE, base), { type: "module" });
}

const pools = new Map<HighlightLineDiffType, WorkerPoolManager | null>();
const liveWorkers = new Set<WatchedWorker>();
type PoolEnvironment = {
  pageHref: string;
  document: unknown;
  worker: typeof Worker | undefined;
};
let poolEnvironment: PoolEnvironment | undefined;
let warned = false;
let stopLifecycle: (() => void) | undefined;
const timeoutListeners = new Map<string, () => void>();

/// Evicts the least-recently-used entries from `pool`'s file and diff AST caches past `maxEntries`.
export function trimHighlightCaches(pool: WorkerPoolManager, maxEntries: number): number {
  const { fileCache, diffCache } = pool.inspectCaches();
  let evicted = 0;
  for (const cache of [fileCache, diffCache]) {
    while (cache.size > maxEntries) {
      if (cache.shift() === undefined) break;
      evicted += 1;
    }
  }
  return evicted;
}

function suspendForHidden(): void {
  for (const worker of liveWorkers) worker.suspend();
  for (const pool of pools.values()) {
    if (pool) trimHighlightCaches(pool, HIDDEN_HIGHLIGHT_CACHE_ENTRIES);
  }
}

function installLifecycle(doc: Document | undefined): void {
  if (stopLifecycle || !doc) return;
  let hiddenTimer: ReturnType<typeof setTimeout> | undefined;
  const clearHiddenTimer = () => {
    if (hiddenTimer !== undefined) {
      clearTimeout(hiddenTimer);
      hiddenTimer = undefined;
    }
  };
  const syncVisibility = (hidden: boolean) => {
    clearHiddenTimer();
    if (!hidden) {
      for (const worker of liveWorkers) worker.cancelPendingSuspend();
      return;
    }
    const wait = highlightHiddenSuspend.ms;
    if (wait <= 0) {
      suspendForHidden();
      return;
    }
    hiddenTimer = setTimeout(() => {
      hiddenTimer = undefined;
      if (isPageHidden(doc)) suspendForHidden();
    }, wait);
  };
  const onPageHide = () => {
    clearHiddenTimer();
    suspendForHidden();
  };
  const unsubscribe = onPageVisibilityChange(syncVisibility, doc);
  const view = doc.defaultView;
  view?.addEventListener("pagehide", onPageHide);
  if (isPageHidden(doc)) syncVisibility(true);
  stopLifecycle = () => {
    clearHiddenTimer();
    unsubscribe();
    view?.removeEventListener("pagehide", onPageHide);
  };
}

function resetPools(): void {
  stopLifecycle?.();
  stopLifecycle = undefined;
  for (const existing of pools.values()) existing?.terminate();
  pools.clear();
  liveWorkers.clear();
}

/// Calls `onTimeout` when the job of the card named `name` runs past its budget; returns the
/// unsubscribe.
export function onHighlightTimeout(name: string, onTimeout: () => void): () => void {
  timeoutListeners.set(name, onTimeout);
  return () => {
    if (timeoutListeners.get(name) === onTimeout) timeoutListeners.delete(name);
  };
}

/// Each pool worker, behind the per-job time budget and idle/hidden suspender (highlightWatchdog.ts).
/// Its state is mirrored on `<html data-cmux-highlight-worker>` ("ready" or "failed") for a debug-socket check.
function watchedWorkerFactory(base: string): () => Worker {
  const make = highlightWorkerFactory(base);
  const mark = (state: string) => {
    if (typeof document !== "undefined") document.documentElement.dataset.cmuxHighlightWorker = state;
  };
  return () => {
    const watched = new WatchedWorker(make, {
      idleSuspendMs: highlightIdleSuspend.ms,
      onReady: () => mark("ready"),
      onTimeout: (name) => timeoutListeners.get(name)?.(),
      onStartFailure: (reason) => {
        mark("failed");
        if (warned) return;
        warned = true;
        console.warn(`agent pane: ${reason}; transcript code stays plain`);
      },
    });
    liveWorkers.add(watched);
    return watched as unknown as Worker;
  };
}

/// The pane's pool, made on first use; undefined where the page has no worker.
export function paneHighlightPool(
  lineDiffType: HighlightLineDiffType = "none",
  language: string = "text",
): WorkerPoolManager | undefined {
  const page = typeof location === "undefined" ? undefined : location;
  const doc = typeof document === "undefined" ? undefined : document;
  const environment: PoolEnvironment = {
    pageHref: page?.href ?? "",
    document: doc,
    worker: typeof Worker === "undefined" ? undefined : Worker,
  };
  if (
    poolEnvironment != null &&
    (poolEnvironment.pageHref !== environment.pageHref ||
      poolEnvironment.document !== environment.document ||
      poolEnvironment.worker !== environment.worker)
  ) {
    resetPools();
  }
  poolEnvironment = environment;
  if (!pools.has(lineDiffType)) {
    if (!page || typeof Worker === "undefined" || !usesHighlightWorker(page.protocol)) pools.set(lineDiffType, null);
    else {
      registerAgentDiffTheme();
      installLifecycle(doc);
      // Seed the first language in each pool's worker initialization. Grammar compilation then
      // happens in the setup phase, outside the per-request watchdog; later languages are loaded
      // lazily by Pierre and retain the existing 2 s request budget.
      const initialLanguage = language === "text" ? [] : [language as SupportedLanguages];
      pools.set(
        lineDiffType,
        new WorkerPoolManager(
          {
            workerFactory: watchedWorkerFactory(page.href),
            poolSize: POOL_SIZE,
            // Finished cards' highlights, kept by content (codeCacheKey.ts) for a card built again.
            totalASTLRUCacheSize: HIGHLIGHT_CACHE_ENTRIES,
          },
          {
            langs: initialLanguage,
            lineDiffType,
            theme: { dark: AGENT_DIFF_THEME, light: AGENT_DIFF_THEME_LIGHT },
            tokenizeMaxLineLength: MAX_TOKENIZED_LINE,
          },
        ),
      );
    }
  }
  return pools.get(lineDiffType) ?? undefined;
}

/// Active pool & worker telemetry for tests and diagnostics.
export function highlightPoolStats(): { pools: number; workers: number; suspended: number } {
  let livePools = 0;
  for (const pool of pools.values()) if (pool) livePools += 1;
  let suspended = 0;
  for (const worker of liveWorkers) if (worker.suspended) suspended += 1;
  return { pools: livePools, workers: liveWorkers.size, suspended };
}
