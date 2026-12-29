import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { importWithDom } from "./support/importWithDom";
import type { FindPaintSnapshot } from "../src/find/highlight";
import type { HostGlassSurface } from "../src/ui/glass/hostGlass";
import type { ImmersivePayload } from "../src/pages/onboarding/immersive/ImmersiveOnboarding";

const { installFindHighlightPainter, FIND_HIGHLIGHT_NAME } = await importWithDom(() => import("../src/find/highlight"));
const { reportHostGlass } = await importWithDom(() => import("../src/ui/glass/hostGlass"));
const { installGlassLens, glassLensState } = await importWithDom(() => import("../src/ui/glass/lens"));

function setDocHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function makeControlledRaf() {
  let nextId = 1;
  let scheduledCount = 0;
  let cancelledCount = 0;
  const pending = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    scheduledCount += 1;
    const id = nextId++;
    pending.set(id, cb);
    return id;
  };
  const cancelAnimationFrame = (id: number) => {
    if (pending.delete(id)) cancelledCount += 1;
  };
  const flush = (max = 40) => {
    for (let i = 0; i < max && pending.size > 0; i += 1) {
      const entries = [...pending.entries()];
      pending.clear();
      for (const [, cb] of entries) cb(i * 16);
    }
  };
  return {
    requestAnimationFrame,
    cancelAnimationFrame,
    flush,
    get scheduledCount() {
      return scheduledCount;
    },
    get cancelledCount() {
      return cancelledCount;
    },
    get pendingSize() {
      return pending.size;
    },
  };
}

let activeDom: JSDOM | undefined;
let cleanupFns: Array<() => void> = [];

afterEach(() => {
  while (cleanupFns.length > 0) {
    cleanupFns.pop()?.();
  }
  activeDom?.window.close();
  activeDom = undefined;
});

test("installFindHighlightPainter defers repaints while hidden, clears empty queries immediately, and reconciles on show", () => {
  const dom = new JSDOM(`<!doctype html><html><body><div id="c"><p>hello world hello</p></div></body></html>`, {
    pretendToBeVisual: true,
  });
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = dom.window.document;
  const raf = makeControlledRaf();

  const highlights = new Map<string, unknown>();
  class FakeHighlight {
    ranges: unknown[];
    constructor(...ranges: unknown[]) {
      this.ranges = ranges;
    }
  }
  const g = globalThis as Record<string, unknown>;
  const saved = {
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
    CSS: g.CSS,
    Highlight: g.Highlight,
    document: g.document,
    window: g.window,
    MutationObserver: g.MutationObserver,
    NodeFilter: g.NodeFilter,
    Node: g.Node,
  };
  g.requestAnimationFrame = raf.requestAnimationFrame;
  g.cancelAnimationFrame = raf.cancelAnimationFrame;
  g.CSS = { highlights };
  g.Highlight = FakeHighlight;
  g.document = doc;
  g.window = win;
  g.MutationObserver = win.MutationObserver;
  g.NodeFilter = win.NodeFilter;
  g.Node = win.Node;
  cleanupFns.push(() => {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete g[k];
      else g[k] = v;
    }
  });

  let snapshot: FindPaintSnapshot = {
    query: "hello",
    active: null,
    activeItemSpan: null,
  };
  const container = doc.getElementById("c")!;
  let collectCalls = 0;
  const painter = installFindHighlightPainter({
    container,
    getSnapshot: () => snapshot,
    collect: () => {
      collectCalls += 1;
      return { matchRanges: [doc.createRange()], activeRanges: [] };
    },
  });
  cleanupFns.push(() => painter.dispose());

  // Queue a repaint then hide before rAF fires -> should cancel queued frame and skip paint.
  painter.repaint();
  expect(raf.pendingSize).toBe(1);
  setDocHidden(doc, true);
  expect(raf.cancelledCount).toBe(1);
  expect(raf.pendingSize).toBe(0);

  const scheduledBeforeHidden = raf.scheduledCount;
  painter.repaint();
  expect(raf.scheduledCount).toBe(scheduledBeforeHidden);
  expect(collectCalls).toBe(0);

  // Restoring visibility reconciles the deferred repaint.
  setDocHidden(doc, false);
  expect(raf.pendingSize).toBe(1);
  raf.flush();
  expect(collectCalls).toBe(1);
  expect(highlights.has(FIND_HIGHLIGHT_NAME)).toBe(true);

  // Clearing query while hidden still clears painted highlights immediately without scheduling rAF.
  setDocHidden(doc, true);
  const scheduledBeforeClear = raf.scheduledCount;
  snapshot = { query: "", active: null, activeItemSpan: null };
  painter.repaint();
  expect(raf.scheduledCount).toBe(scheduledBeforeClear);
  expect(highlights.has(FIND_HIGHLIGHT_NAME)).toBe(false);

  // Clearing query while visible and hiding before the queued frame runs still clears highlights.
  setDocHidden(doc, false);
  snapshot = { query: "hello", active: null, activeItemSpan: null };
  painter.repaint();
  raf.flush();
  expect(highlights.has(FIND_HIGHLIGHT_NAME)).toBe(true);

  snapshot = { query: "", active: null, activeItemSpan: null };
  painter.repaint();
  expect(raf.pendingSize).toBe(1);
  setDocHidden(doc, true);
  expect(raf.pendingSize).toBe(0);
  expect(highlights.has(FIND_HIGHLIGHT_NAME)).toBe(false);
});

test("reportHostGlass defers hidden measurement/rAF ticks, reconciles on show, and withdraws removed surfaces immediately", async () => {
  const dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    pretendToBeVisual: true,
  });
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = dom.window.document;
  doc.documentElement.setAttribute("data-cmux-see-through", "");

  Object.defineProperty(win, "CSS", { value: { supports: () => false }, configurable: true });
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const raf = makeControlledRaf();
  win.requestAnimationFrame = raf.requestAnimationFrame as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = raf.cancelAnimationFrame as typeof win.cancelAnimationFrame;

  const baseRect = win.Element.prototype.getBoundingClientRect;
  let rectReads = 0;
  win.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this.hasAttribute("data-host-glass")) {
      rectReads += 1;
      return { left: 40, top: 60, right: 240, bottom: 180, width: 200, height: 120, x: 40, y: 60 } as DOMRect;
    }
    return baseRect.call(this);
  };

  const el = doc.createElement("aside");
  el.className = "ui-glass";
  el.setAttribute("data-host-glass", "popover");
  doc.getElementById("root")!.append(el);

  // Start hidden: initial measure and rAF loop must be deferred.
  setDocHidden(doc, true);
  const reports: HostGlassSurface[][] = [];
  const stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return Promise.resolve();
  });
  cleanupFns.push(stop);

  expect(rectReads).toBe(0);
  expect(raf.scheduledCount).toBe(0);
  win.dispatchEvent(new win.Event("resize"));
  expect(raf.scheduledCount).toBe(0);

  // Become visible: reconciles and reports surface once hold frames pass.
  setDocHidden(doc, false);
  expect(raf.pendingSize).toBe(1);
  raf.flush(40);
  expect(rectReads).toBeGreaterThan(0);
  expect(reports.some((batch) => batch.length === 1)).toBe(true);

  // Trigger another rAF while visible, then hide -> cancels rAF and avoids hidden ticks.
  win.dispatchEvent(new win.Event("resize"));
  expect(raf.pendingSize).toBe(1);
  const readsBeforeHide = rectReads;
  setDocHidden(doc, true);
  expect(raf.cancelledCount).toBeGreaterThanOrEqual(1);
  expect(raf.pendingSize).toBe(0);
  win.dispatchEvent(new win.Event("resize"));
  expect(raf.pendingSize).toBe(0);
  expect(rectReads).toBe(readsBeforeHide);

  // Removing the reported surface while hidden still withdraws its report immediately.
  el.remove();
  await Promise.resolve();
  expect(reports[reports.length - 1]).toEqual([]);
});

test("installGlassLens cancels rAF on hide, defers hidden resize/mutations, and reconciles on show", async () => {
  const dom = new JSDOM(
    `<!doctype html><html data-glass="lens"><body>
      <div id="glass-wrap"><div class="ui-glass" id="pill"></div></div>
    </body></html>`,
    { pretendToBeVisual: true },
  );
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis & { cmuxTheme?: unknown };
  const doc = dom.window.document;

  const fakeGl = {
    VERTEX_SHADER: 0x8b31,
    FRAGMENT_SHADER: 0x8b30,
    COMPILE_STATUS: 0x8b81,
    LINK_STATUS: 0x8b82,
    ARRAY_BUFFER: 0x8892,
    DYNAMIC_DRAW: 0x88e8,
    FLOAT: 0x1406,
    TEXTURE_2D: 0x0de1,
    RGBA: 0x1908,
    UNSIGNED_BYTE: 0x1401,
    LINEAR_MIPMAP_LINEAR: 0x2703,
    LINEAR: 0x2601,
    CLAMP_TO_EDGE: 0x812f,
    TEXTURE_MIN_FILTER: 0x2801,
    TEXTURE_MAG_FILTER: 0x2800,
    TEXTURE_WRAP_S: 0x2802,
    TEXTURE_WRAP_T: 0x2803,
    UNPACK_PREMULTIPLY_ALPHA_WEBGL: 0x9241,
    COLOR_BUFFER_BIT: 0x4000,
    TRIANGLES: 0x0004,
    BLEND: 0x0be2,
    ONE: 1,
    ONE_MINUS_SRC_ALPHA: 0x0303,
    TEXTURE0: 0x84c0,
    drawingBufferWidth: 800,
    drawingBufferHeight: 600,
    createShader: () => ({}),
    shaderSource: () => {},
    compileShader: () => {},
    getShaderParameter: () => true,
    getShaderInfoLog: () => "",
    deleteShader: () => {},
    createProgram: () => ({}),
    attachShader: () => {},
    bindAttribLocation: () => {},
    linkProgram: () => {},
    getProgramParameter: () => true,
    getProgramInfoLog: () => "",
    deleteProgram: () => {},
    useProgram: () => {},
    createBuffer: () => ({}),
    bindBuffer: () => {},
    bufferData: () => {},
    bufferSubData: () => {},
    getAttribLocation: () => 0,
    enableVertexAttribArray: () => {},
    vertexAttribPointer: () => {},
    getUniformLocation: () => ({}),
    createTexture: () => ({}),
    activeTexture: () => {},
    bindTexture: () => {},
    pixelStorei: () => {},
    texImage2D: () => {},
    texParameteri: () => {},
    generateMipmap: () => {},
    enable: () => {},
    blendFunc: () => {},
    viewport: () => {},
    clearColor: () => {},
    clear: () => {},
    uniform1i: () => {},
    uniform1f: () => {},
    uniform2f: () => {},
    uniform3f: () => {},
    uniform4f: () => {},
    drawArrays: () => {},
    getExtension: () => null,
  };
  Object.defineProperty(win.HTMLCanvasElement.prototype, "getContext", {
    configurable: true,
    value(kind: string) {
      if (kind === "2d") return { imageSmoothingQuality: "high", drawImage: () => {} };
      if (kind === "webgl" || kind === "webgl2") return fakeGl;
      return null;
    },
  });
  Object.defineProperty(win.HTMLImageElement.prototype, "naturalWidth", { configurable: true, get: () => 64 });
  Object.defineProperty(win.HTMLImageElement.prototype, "naturalHeight", { configurable: true, get: () => 64 });
  win.HTMLImageElement.prototype.decode = () => Promise.resolve();
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };

  let pillLeft = 40;
  const pill = doc.getElementById("pill")!;
  pill.getBoundingClientRect = () =>
    ({
      left: pillLeft,
      top: 40,
      right: pillLeft + 120,
      bottom: 84,
      width: 120,
      height: 44,
      x: pillLeft,
      y: 40,
      toJSON: () => ({}),
    }) as DOMRect;

  const raf = makeControlledRaf();
  win.requestAnimationFrame = raf.requestAnimationFrame as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = raf.cancelAnimationFrame as typeof win.cancelAnimationFrame;

  const g = globalThis as Record<string, unknown>;
  const saved = {
    window: g.window,
    document: g.document,
    Element: g.Element,
    HTMLElement: g.HTMLElement,
    HTMLImageElement: g.HTMLImageElement,
    Image: g.Image,
    CustomEvent: g.CustomEvent,
    MutationObserver: g.MutationObserver,
    ResizeObserver: g.ResizeObserver,
    getComputedStyle: g.getComputedStyle,
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
  };
  g.window = win;
  g.document = doc;
  g.Element = win.Element;
  g.HTMLElement = win.HTMLElement;
  g.HTMLImageElement = win.HTMLImageElement;
  g.Image = win.Image;
  g.CustomEvent = win.CustomEvent;
  g.MutationObserver = win.MutationObserver;
  g.ResizeObserver = (win as unknown as { ResizeObserver: unknown }).ResizeObserver;
  g.getComputedStyle = win.getComputedStyle.bind(win);
  g.requestAnimationFrame = win.requestAnimationFrame;
  g.cancelAnimationFrame = win.cancelAnimationFrame;
  cleanupFns.push(() => {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete g[k];
      else g[k] = v;
    }
  });

  installGlassLens(doc);
  (win.cmuxTheme as { backdrop(partial: unknown): void }).backdrop({
    image: "data:image/jpeg;base64,/9j/",
    key: "still-hidden-test",
    rect: { x: 0, y: 0, width: 800, height: 600 },
    blur: 0,
    tint: "rgba(0, 0, 0, 0)",
  });
  await Promise.resolve();
  await Promise.resolve();
  raf.flush(40);
  expect(glassLensState(doc)?.running).toBe(true);
  expect(glassLensState(doc)?.draws).toBe(1);

  // Queue an invalidation, hide before frame runs -> cancels rAF and suppresses hidden resize/mutations.
  pillLeft = 80;
  pill.style.left = "80px";
  await Promise.resolve();
  await Promise.resolve();
  expect(raf.pendingSize).toBe(1);

  setDocHidden(doc, true);
  expect(raf.cancelledCount).toBeGreaterThanOrEqual(1);
  expect(raf.pendingSize).toBe(0);

  const scheduledWhileHidden = raf.scheduledCount;
  Object.defineProperty(win, "innerWidth", { configurable: true, value: 1024 });
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 768 });
  win.dispatchEvent(new win.Event("resize"));
  pillLeft = 112;
  pill.style.left = "112px";
  await Promise.resolve();
  await Promise.resolve();
  expect(raf.scheduledCount).toBe(scheduledWhileHidden);
  expect(glassLensState(doc)?.draws).toBe(1);

  // Visibility restore reconciles resize + deferred draw.
  setDocHidden(doc, false);
  expect(raf.pendingSize).toBe(1);
  raf.flush(40);
  expect(glassLensState(doc)?.draws).toBe(2);
});

test("SplashBezelBounceStage defers hidden window resize updates until visible", async () => {
  const dom = new JSDOM(`<!doctype html><html><body><div id="root"></div></body></html>`, {
    pretendToBeVisual: true,
  });
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = dom.window.document;
  Object.defineProperty(win, "innerWidth", { configurable: true, writable: true, value: 1200 });
  Object.defineProperty(win, "innerHeight", { configurable: true, writable: true, value: 800 });
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: () => ({
      matches: true,
      media: "(prefers-reduced-motion: reduce)",
      addEventListener: () => {},
      removeEventListener: () => {},
      addListener: () => {},
      removeListener: () => {},
    }),
  });
  Object.defineProperty(win.HTMLCanvasElement.prototype, "getContext", {
    configurable: true,
    value: () => ({
      scale: () => {},
      clearRect: () => {},
      fillRect: () => {},
      fillText: () => {},
      save: () => {},
      restore: () => {},
      beginPath: () => {},
      roundRect: () => {},
      fill: () => {},
      stroke: () => {},
      arc: () => {},
      measureText: () => ({ width: 8 }),
      setTransform: () => {},
      font: "",
      fillStyle: "",
      strokeStyle: "",
      globalAlpha: 1,
      textBaseline: "top",
    }),
  });
  const raf = makeControlledRaf();
  win.requestAnimationFrame = raf.requestAnimationFrame as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = raf.cancelAnimationFrame as typeof win.cancelAnimationFrame;

  const g = globalThis as Record<string, unknown>;
  const saved = {
    window: g.window,
    document: g.document,
    navigator: g.navigator,
    HTMLElement: g.HTMLElement,
    HTMLCanvasElement: g.HTMLCanvasElement,
    Element: g.Element,
    Node: g.Node,
    Event: g.Event,
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: g.IS_REACT_ACT_ENVIRONMENT,
  };
  g.window = win;
  g.document = doc;
  g.navigator = win.navigator;
  g.HTMLElement = win.HTMLElement;
  g.HTMLCanvasElement = win.HTMLCanvasElement;
  g.Element = win.Element;
  g.Node = win.Node;
  g.Event = win.Event;
  g.requestAnimationFrame = win.requestAnimationFrame;
  g.cancelAnimationFrame = win.cancelAnimationFrame;
  g.IS_REACT_ACT_ENVIRONMENT = true;
  cleanupFns.push(() => {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete g[k];
      else g[k] = v;
    }
  });

  const { SplashBezelBounceStage } = await import("../src/pages/onboarding/immersive/SplashBezelBounceStage");

  const state: ImmersivePayload = {
    immersive: true,
    surface: "overlay",
    stage: "splash",
    stageIndex: 0,
    isExpandingFromSplash: false,
    beat: 0,
    tourCounter: "",
    tourTitle: "",
    tourSubtitle: "",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: true,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 800, height: 500 },
    memberName: "Test User",
    detectedAgentCount: 0,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    workStyle: "gui",
    density: "comfortable",
    densities: [],
    backgrounds: [],
    cues: [],
  };

  let renders = 0;
  function Probe() {
    renders += 1;
    return createElement(SplashBezelBounceStage, {
      state,
      send: () => {},
      dots: null,
    });
  }

  const root = createRoot(doc.getElementById("root")!);
  cleanupFns.push(() => {
    act(() => root.unmount());
  });

  await act(async () => {
    root.render(createElement(Probe));
  });
  const logo = doc.querySelector(".imm-bb-logo") as HTMLDivElement | null;
  expect(logo).not.toBeNull();
  expect(logo!.style.left).toBe("600px");

  // Hide document and resize to 0x0 -> viewport state must not thrash while hidden.
  await act(async () => {
    setDocHidden(doc, true);
    Object.defineProperty(win, "innerWidth", { configurable: true, writable: true, value: 0 });
    Object.defineProperty(win, "innerHeight", { configurable: true, writable: true, value: 0 });
    win.dispatchEvent(new win.Event("resize"));
  });
  expect(logo!.style.left).toBe("600px");

  // Restore visibility with real dimensions -> reconciles viewport cleanly.
  await act(async () => {
    Object.defineProperty(win, "innerWidth", { configurable: true, writable: true, value: 1600 });
    Object.defineProperty(win, "innerHeight", { configurable: true, writable: true, value: 1000 });
    setDocHidden(doc, false);
  });
  expect(logo!.style.left).toBe("800px");
  expect(renders).toBeGreaterThanOrEqual(1);
});
