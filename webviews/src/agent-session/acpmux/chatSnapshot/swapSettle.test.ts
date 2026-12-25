// Regression tests for chatSnapshot zero-blank handoff and restart settle speed:
// 1. Sub-2px width rounding keeps full transcript snapshot instead of degrading to chrome-only.
// 2. Chrome-only copies ignore hidden old-width rows in `liveMatchesCopy` so swap settles on frame 1 instead of stalling SWAP_MATCH_MS (600 ms).
// 3. `liveStepsBack` holds the cached copy when live `#root` has a mounted `.acpmux-scroll` with `clientHeight === 0` (not yet laid out).
// 4. `swapChatSnapshot` uses MutationObserver + single cap timer instead of polling `getBoundingClientRect` every animation frame.
import { afterEach, expect, spyOn, test } from "bun:test";
import { JSDOM } from "jsdom";
import { liveStepsBack, removeChatSnapshot, swapChatSnapshot } from "./live";
import {
  SNAPSHOT_CHROME_ONLY_ATTRIBUTE,
  SNAPSHOT_HOST_TAG,
  SNAPSHOT_SHOWN_GLOBAL,
  SNAPSHOT_THEME_GLOBAL,
  SNAPSHOT_VERSION,
  SNAPSHOT_WIDTH_SLACK,
  fitsChromeOnly,
  fitsDocument,
  type ChatSnapshot,
} from "./shared";
import { liveMatchesCopy } from "./swapDiff";

let clock = 0;
const now = spyOn(performance, "now").mockImplementation(() => clock);
afterEach(() => now.mockClear());

function rect(x: number, y: number, w: number, h: number): DOMRect {
  return {
    x,
    y,
    width: w,
    height: h,
    top: y,
    left: x,
    right: x + w,
    bottom: y + h,
    toJSON: () => ({ x, y, width: w, height: h }),
  } as DOMRect;
}

function makeSnapshot(width: number, height: number): ChatSnapshot {
  return {
    v: SNAPSHOT_VERSION,
    html: '<div class="acpmux-scroll"></div>',
    width,
    height,
    root: { style: "color-scheme: dark;" },
    body: {},
    sheets: [],
    styles: [],
    theme: "theme-dark",
    savedAt: 1,
  };
}

test("sub-2px width rounding fits full transcript snapshot instead of degrading to chrome-only", () => {
  const dom = new JSDOM('<!doctype html><html style="color-scheme: dark;"><body></body></html>', {
    url: "http://localhost/",
  });
  const win = dom.window as unknown as Window & Record<string, unknown>;
  win[SNAPSHOT_THEME_GLOBAL] = "theme-dark";
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 600 });
  const snap = makeSnapshot(800, 600);

  for (const width of [800 - SNAPSHOT_WIDTH_SLACK, 799, 800, 801, 800 + SNAPSHOT_WIDTH_SLACK]) {
    Object.defineProperty(win, "innerWidth", { configurable: true, value: width });
    expect(fitsDocument(snap, win.document)).toBe(true);
    expect(fitsChromeOnly(snap, win.document)).toBe(false);
  }

  Object.defineProperty(win, "innerWidth", { configurable: true, value: 700 });
  expect(fitsDocument(snap, win.document)).toBe(false);
  expect(fitsChromeOnly(snap, win.document)).toBe(true);
});

test("chrome-only snapshot skips hidden old-width rows in liveMatchesCopy so swap settles on frame 1", () => {
  const dom = new JSDOM('<!doctype html><body><div id="copy"></div><div id="live"></div></body>', {
    url: "http://localhost/",
  });
  const doc = dom.window.document;
  const copy = doc.getElementById("copy")!;
  const live = doc.getElementById("live")!;

  copy.innerHTML = `<div ${SNAPSHOT_CHROME_ONLY_ATTRIBUTE}=""><header></header><div class="acpmux-dock"><div class="acpmux-composer"></div></div><div class="acpmux-row"><div class="cv-message">old</div></div></div>`;
  live.innerHTML = `<header></header><div class="acpmux-dock"><div class="acpmux-composer"></div></div><div class="acpmux-row"><div class="cv-message">live</div></div>`;

  // Chrome matches at the new 700px width, while the hidden old-width row still reports 800px width.
  copy.querySelector("header")!.getBoundingClientRect = () => rect(0, 0, 700, 40);
  live.querySelector("header")!.getBoundingClientRect = () => rect(0, 0, 700, 40);
  copy.querySelector(".acpmux-dock")!.getBoundingClientRect = () => rect(0, 500, 700, 100);
  live.querySelector(".acpmux-dock")!.getBoundingClientRect = () => rect(0, 500, 700, 100);
  copy.querySelector(".acpmux-composer")!.getBoundingClientRect = () => rect(10, 520, 680, 70);
  live.querySelector(".acpmux-composer")!.getBoundingClientRect = () => rect(10, 520, 680, 70);
  copy.querySelector(".cv-message")!.getBoundingClientRect = () => rect(0, 100, 800, 48);
  live.querySelector(".cv-message")!.getBoundingClientRect = () => rect(0, 100, 700, 48);

  expect(liveMatchesCopy(copy, live)).toBe(true);
});

test("liveStepsBack holds the cached copy when live scroller is mounted with clientHeight 0", () => {
  const dom = new JSDOM('<!doctype html><body><main id="root"></main></body>', { url: "http://localhost/" });
  const doc = dom.window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = `<div class="acpmux-scroll"><div class="acpmux-row">saved message</div></div>`;
  const copyScroller = shadow.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(copyScroller, "clientHeight", { configurable: true, value: 500 });
  copyScroller.getBoundingClientRect = () => rect(0, 40, 800, 500);
  shadow.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 40, 800, 40);
  doc.body.appendChild(host);

  const root = doc.getElementById("root")!;
  // Mounted transcript scroller that has not laid out yet (clientHeight === 0): MUST hold cached copy.
  root.innerHTML = `<div class="acpmux-scroll"></div>`;
  const liveScroller = root.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 0 });
  expect(liveStepsBack(doc)).toBe(true);

  // Once laid out with rows filling from the top, it no longer steps back.
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 500 });
  liveScroller.getBoundingClientRect = () => rect(0, 40, 800, 500);
  liveScroller.innerHTML = `<div class="acpmux-row">live message</div>`;
  liveScroller.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 40, 800, 40);
  expect(liveStepsBack(doc)).toBe(false);

  // Non-transcript screen (e.g., error or New Tab with no `.acpmux-scroll`): not a step back.
  root.innerHTML = `<div class="error-screen">offline</div>`;
  expect(liveStepsBack(doc)).toBe(false);
});

test("swapChatSnapshot waits via MutationObserver + cap timer without polling every idle animation frame", () => {
  const dom = new JSDOM('<!doctype html><body><main id="root"></main></body>', { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  const doc = win.document;

  const timers = new Map<number, { run: () => void; at: number }>();
  const rafs = new Map<number, FrameRequestCallback>();
  let nextId = 0;
  let rafSchedules = 0;
  win.setTimeout = ((run: () => void, ms = 0) => {
    const id = ++nextId;
    timers.set(id, { run, at: clock + ms });
    return id;
  }) as typeof win.setTimeout;
  win.clearTimeout = ((id: number) => void timers.delete(id)) as typeof win.clearTimeout;
  win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    const id = ++nextId;
    rafSchedules += 1;
    rafs.set(id, cb);
    return id;
  }) as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = ((id: number) => void rafs.delete(id)) as typeof win.cancelAnimationFrame;

  const flushRaf = () => {
    const pending = [...rafs.entries()];
    rafs.clear();
    for (const [, cb] of pending) cb(clock);
  };

  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = `<div class="acpmux-dock"><div class="acpmux-composer"></div></div>`;
  let layoutReads = 0;
  shadow.querySelector(".acpmux-dock")!.getBoundingClientRect = () => {
    layoutReads += 1;
    return rect(0, 400, 800, 200);
  };
  shadow.querySelector(".acpmux-composer")!.getBoundingClientRect = () => rect(0, 500, 800, 100);
  doc.body.appendChild(host);

  const root = doc.getElementById("root")!;
  root.style.opacity = "0";
  // Live dock is shorter than copy dock (simulating an ask answered during restart that never returns).
  root.innerHTML = `<div class="acpmux-dock"><div class="acpmux-composer"></div></div>`;
  root.querySelector(".acpmux-dock")!.getBoundingClientRect = () => rect(0, 500, 800, 100);
  root.querySelector(".acpmux-composer")!.getBoundingClientRect = () => rect(0, 500, 800, 100);

  // `showsChatSnapshot()` checks global `window` & `document`; bind temporarily for this test.
  const scope = globalThis as Record<string, unknown>;
  const hadWin = "window" in scope;
  const hadDoc = "document" in scope;
  const prevWin = scope.window;
  const prevDoc = scope.document;
  scope.window = win;
  scope.document = doc;
  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };

  try {
    clock = 0;
    swapChatSnapshot(doc, () => true);
    // Initial check on frame 1 sees mismatch and installs observer + cap timer (no further idle rAF loops).
    flushRaf();
    expect(doc.querySelector(SNAPSHOT_HOST_TAG)).not.toBeNull();
    expect(rafSchedules).toBe(1);
    expect(layoutReads).toBe(1);
    expect(rafs.size).toBe(0);
    expect(timers.size).toBe(1);

    // Advance clock to SWAP_MATCH_MS (600 ms): cap timer fires once and completes the swap cleanly.
    const [capId, capEntry] = [...timers.entries()][0]!;
    timers.delete(capId);
    clock = capEntry.at;
    capEntry.run();
    expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
    expect(root.style.opacity).toBe("");
    // Only 2 layout reads total (frame 1 + cap expiry) instead of ~72 idle rAF polls at 120 Hz.
    expect(rafSchedules).toBe(1);
    expect(layoutReads).toBeLessThanOrEqual(3);
  } finally {
    removeChatSnapshot(doc);
    if (hadWin) scope.window = prevWin;
    else delete scope.window;
    if (hadDoc) scope.document = prevDoc;
    else delete scope.document;
  }
});
