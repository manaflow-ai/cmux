// What Home draws only when the person opens it: the Cmd-K palette, the route's sheets and the
// New/Edit Chief page, a run's sheet and a Chief's work pane. None is in the first viewport, so
// none is in the page's startup JS (about 190 KB of it: the palette's combobox, the Chief editor,
// the picture cropper). Each is its own chunk, fetched once the page is idle after its first
// frame (`preloadSheets`), so the first open normally finds it already loaded.
import { lazy } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const palette = () => import("./Palette");
const routeSheets = () => import("./RouteSheets");
const runSheet = () => import("./RunSheet");
const chiefWorkPane = () => import("./ChiefWorkPane");

/** The components above, each loaded on its first render (HomeChannelsPage draws each in a Suspense). */
export const lazySheets = {
  Palette: lazy(() => palette().then((module) => ({ default: module.Palette }))),
  RouteSheets: lazy(() => routeSheets().then((module) => ({ default: module.RouteSheets }))),
  ChiefRoutePage: lazy(() => routeSheets().then((module) => ({ default: module.ChiefRoutePage }))),
  RunSheet: lazy(() => runSheet().then((module) => ({ default: module.RunSheet }))),
  ChiefWorkPane: lazy(() => chiefWorkPane().then((module) => ({ default: module.ChiefWorkPane }))),
};

const SHEET_CHUNKS = [palette, routeSheets, runSheet, chiefWorkPane] as const;

let preloaded = false;
let stopDeferredPreload: (() => void) | undefined;
let deferredDoc: Document | undefined;

/** Fetches every chunk above once, when the page is next idle and visible (at most 2 s after reveal). */
export function preloadSheets(): (() => void) | undefined {
  if (preloaded) return undefined;
  const doc = typeof document === "undefined" ? undefined : document;
  if (stopDeferredPreload) {
    if (deferredDoc === doc) return undefined;
    stopDeferredPreload();
  }
  let idleHandle: number | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let active = true;
  const clearPending = () => {
    if (idleHandle !== undefined && typeof cancelIdleCallback === "function") cancelIdleCallback(idleHandle);
    if (timer !== undefined) clearTimeout(timer);
    idleHandle = undefined;
    timer = undefined;
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (!active || preloaded) return;
    if (hidden) clearPending();
    else arm();
  });
  const cancel = () => {
    if (!active) return;
    active = false;
    clearPending();
    stopVisibility();
    if (stopDeferredPreload === cancel) {
      stopDeferredPreload = undefined;
      deferredDoc = undefined;
    }
  };
  const load = () => {
    idleHandle = undefined;
    timer = undefined;
    if (!active || preloaded || isPageHidden()) return;
    preloaded = true;
    cancel();
    for (let i = 0; i < SHEET_CHUNKS.length; i += 1) void SHEET_CHUNKS[i]!().catch(() => undefined);
  };
  const arm = () => {
    if (!active || preloaded || idleHandle !== undefined || timer !== undefined || isPageHidden()) return;
    if (typeof requestIdleCallback === "function") idleHandle = requestIdleCallback(load, { timeout: 2000 });
    else timer = setTimeout(load, 0);
  };
  stopDeferredPreload = cancel;
  deferredDoc = doc;
  arm();
  return cancel;
}
