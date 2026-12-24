import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { observeRootAttributes } from "./rootAttributeObserver";
import { startShimmerCadence } from "../agent-session/acpmux/conversation/shimmerCadence";
import { gridScale } from "../agent-session/acpmux/transcriptGrid";
import { motionToken } from "./motion/motionTokens";
import { attachHoverMarquee } from "./hoverMarquee";
import { onScrollerStyleChange } from "../scrollers";
import { subscribeIconFamily } from "../agent-session/acpmux/icons/iconPack";
import { subscribeHighlightWorker } from "../agent-session/acpmux/conversation/highlightWorkerState";
import { followSolidAnnotationFills } from "../diff-viewer/solidAnnotationFills";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;

function installDom() {
  dom = new JSDOM("<!doctype html><html><body><div id=box></div></body></html>", { pretendToBeVisual: true });
  const win = dom.window;
  const doc = win.document;

  let moConstructed = 0;
  let moActive = 0;
  const observedFilters: (string[] | undefined)[] = [];
  const OrigMO = win.MutationObserver;
  win.MutationObserver = class extends OrigMO {
    private connected = false;
    constructor(cb: MutationCallback) {
      super(cb);
      moConstructed += 1;
    }
    override observe(target: Node, options?: MutationObserverInit) {
      if (!this.connected) {
        this.connected = true;
        moActive += 1;
      }
      observedFilters.push(options?.attributeFilter ? [...options.attributeFilter] : undefined);
      super.observe(target, options);
    }
    override disconnect() {
      if (this.connected) {
        this.connected = false;
        moActive -= 1;
      }
      super.disconnect();
    }
  } as unknown as typeof win.MutationObserver;

  for (const key of ["window", "document", "Node", "MutationObserver", "getComputedStyle"]) {
    saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: win,
    document: doc,
    Node: win.Node,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
  });
  return {
    win,
    doc,
    moConstructed: () => moConstructed,
    moActive: () => moActive,
    observedFilters,
  };
}

afterEach(() => {
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("shares one MutationObserver across many subscribers, dispatches only matching attributes, and disconnects cleanly", async () => {
  const env = installDom();
  let themeHits = 0;
  let styleHits = 0;
  let bothHits = 0;

  const stops: Array<() => void> = [];
  for (let i = 0; i < 100; i += 1) {
    stops.push(observeRootAttributes(env.doc, ["data-theme"], () => void (themeHits += 1)));
  }
  stops.push(observeRootAttributes(env.doc, ["style"], () => void (styleHits += 1)));
  stops.push(observeRootAttributes(env.doc, ["data-theme", "style"], () => void (bothHits += 1)));

  // 102 subscribers share a single MutationObserver.
  expect(env.moConstructed()).toBe(1);
  expect(env.moActive()).toBe(1);

  // Unrelated attribute does not wake anyone.
  env.doc.documentElement.setAttribute("data-cmux-page-hidden", "");
  await Promise.resolve();
  expect(themeHits).toBe(0);
  expect(styleHits).toBe(0);
  expect(bothHits).toBe(0);

  // Style change wakes only style subscribers, never the 100 data-theme-only subscribers.
  env.doc.documentElement.setAttribute("style", "--x: 1");
  await Promise.resolve();
  expect(themeHits).toBe(0);
  expect(styleHits).toBe(1);
  expect(bothHits).toBe(1);

  // Mutating both data-theme and style in one batch calls the multi-attribute listener once.
  env.doc.documentElement.setAttribute("data-theme", "light");
  env.doc.documentElement.setAttribute("style", "--x: 2");
  await Promise.resolve();
  expect(themeHits).toBe(100);
  expect(styleHits).toBe(2);
  expect(bothHits).toBe(2);

  // Unsubscribing all listeners disconnects the shared observer (idempotent).
  for (const stop of stops) stop();
  stops[0]!();
  expect(env.moActive()).toBe(0);
});

test("startShimmerCadence shares one root observer, visibility listener, and matchMedia listener across 50 elements", () => {
  const env = installDom();
  let visAdded = 0;
  let visRemoved = 0;
  const origAdd = env.doc.addEventListener.bind(env.doc);
  const origRemove = env.doc.removeEventListener.bind(env.doc);
  env.doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") visAdded += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof env.doc.addEventListener;
  env.doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") visRemoved += 1;
    return origRemove(type, listener, opts as EventListenerOptions);
  }) as typeof env.doc.removeEventListener;

  let mqAdded = 0;
  let mqRemoved = 0;
  env.win.matchMedia = (() => ({
    matches: false,
    addEventListener: () => void (mqAdded += 1),
    removeEventListener: () => void (mqRemoved += 1),
  })) as unknown as typeof env.win.matchMedia;

  const stops: Array<() => void> = [];
  for (let i = 0; i < 50; i += 1) {
    const el = env.doc.createElement("span");
    env.doc.body.appendChild(el);
    stops.push(startShimmerCadence(el));
  }

  expect(env.moConstructed()).toBe(1);
  expect(env.moActive()).toBe(1);
  expect(visAdded).toBe(1);
  expect(mqAdded).toBe(1);

  for (const stop of stops) stop();
  expect(env.moActive()).toBe(0);
  expect(visRemoved).toBe(1);
  expect(mqRemoved).toBe(1);
});

test("transcriptGrid.gridScale and motionTokens ignore unrelated root data-* flips while reacting to real scale/motion changes", async () => {
  const env = installDom();
  let gcsCalls = 0;
  const origGcs = env.win.getComputedStyle.bind(env.win);
  const trackedGcs = ((el: Element, pseudo?: string | null) => {
    gcsCalls += 1;
    return origGcs(el, pseudo);
  }) as typeof env.win.getComputedStyle;
  env.win.getComputedStyle = trackedGcs;
  scope.getComputedStyle = trackedGcs;

  const box = env.doc.getElementById("box")!;
  expect(gridScale()).toBe(1);
  motionToken(box, "--agent-motion-send");
  expect(gcsCalls).toBe(2);
  gcsCalls = 0;

  // Flipping unrelated root attributes 50 times must cause zero recomputations.
  for (let i = 0; i < 50; i += 1) {
    env.doc.documentElement.toggleAttribute("data-cmux-page-hidden");
    env.doc.documentElement.setAttribute("data-focus-modality", i % 2 ? "keyboard" : "pointer");
    env.doc.documentElement.setAttribute("data-cmux-highlight-worker", i % 2 ? "ready" : "failed");
    await Promise.resolve();
    gridScale();
    motionToken(box, "--agent-motion-send");
  }
  expect(gcsCalls).toBe(0);

  // Relevant attribute changes still invalidate immediately.
  env.doc.documentElement.setAttribute("class", "scaled");
  env.doc.documentElement.setAttribute("data-agent-motion", "off");
  await Promise.resolve();
  gridScale();
  motionToken(box, "--agent-motion-send");
  expect(gcsCalls).toBe(2);
});

test("preserves queued mutations when subscribing or unsubscribing another attribute before delivery", async () => {
  const env = installDom();
  let themeHits = 0;
  let styleHits = 0;

  const stopTheme = observeRootAttributes(env.doc, ["data-theme"], () => void (themeHits += 1));
  const stopStyle = observeRootAttributes(env.doc, ["style"], () => void (styleHits += 1));

  // Mutate data-theme, then add a brand-new watched attribute before the microtask delivers.
  env.doc.documentElement.setAttribute("data-theme", "light");
  const stopMotion = observeRootAttributes(env.doc, ["data-agent-motion"], () => {});
  await Promise.resolve();
  expect(themeHits).toBe(1);
  expect(styleHits).toBe(0);

  // Mutate data-theme again, then remove the last subscriber for an unrelated attribute before delivery.
  env.doc.documentElement.setAttribute("data-theme", "dark");
  stopMotion();
  stopStyle();
  await Promise.resolve();
  expect(themeHits).toBe(2);

  stopTheme();
  expect(env.moActive()).toBe(0);
});

test("consolidates migrated root attribute subscribers (hoverMarquee, scrollers, iconPack, highlightWorker, solidAnnotationFills) onto 1 observer", async () => {
  const env = installDom();
  const stops: Array<() => void> = [];

  for (let i = 0; i < 10; i += 1) {
    const el = env.doc.createElement("div");
    env.doc.body.append(el);
    stops.push(attachHoverMarquee(el, () => []));
  }
  let scrollerStyles = 0;
  let iconFamilies = 0;
  let workerFlips = 0;
  stops.push(onScrollerStyleChange(() => void (scrollerStyles += 1), env.doc.documentElement));
  stops.push(subscribeIconFamily(() => void (iconFamilies += 1)));
  stops.push(subscribeHighlightWorker(() => void (workerFlips += 1)));
  stops.push(followSolidAnnotationFills(env.doc));

  // 14 independent root-attribute subscribers share 1 native MutationObserver.
  expect(env.moConstructed()).toBe(1);
  expect(env.moActive()).toBe(1);

  env.doc.documentElement.setAttribute("data-scrollers", "legacy");
  await Promise.resolve();
  expect(scrollerStyles).toBe(1);
  expect(iconFamilies).toBe(0);
  expect(workerFlips).toBe(0);

  env.doc.documentElement.setAttribute("data-cmux-highlight-worker", "failed");
  await Promise.resolve();
  expect(workerFlips).toBe(1);
  expect(scrollerStyles).toBe(1);

  for (const stop of stops) stop();
  expect(env.moActive()).toBe(0);
});
