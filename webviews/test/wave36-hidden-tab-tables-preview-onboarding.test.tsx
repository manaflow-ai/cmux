import { runInNewContext } from "node:vm";
// l10n-allow-file: test fixtures.
import { afterEach, beforeEach, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Editor, defaultValueCtx, rootCtx } from "@milkdown/kit/core";
import { commonmark } from "@milkdown/kit/preset/commonmark";
import { gfm } from "@milkdown/kit/preset/gfm";
import { Plugin } from "@milkdown/kit/prose/state";
import { $prose } from "@milkdown/kit/utils";
import { SIDEWAYS_ATTRIBUTE } from "../src/scrollers";
import { ResizableTableView } from "../src/pages/markdown/tables";
import { INLINE_PREVIEW_SIZE, previewFrameDocument } from "../src/agent-session/acpmux/conversation/previewDocument";
import { startOnboardingReplay } from "../src/agent-session/acpmux/onboardingReplay";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
let saved: Map<string, unknown>;
let dom: JSDOM;
let hiddenFlag = false;

interface ResizeRecord {
  target: Element;
  callback: ResizeObserverCallback;
}

let resizeRecords: ResizeRecord[] = [];

function makeMockResizeObserver() {
  return class MockResizeObserver {
    private readonly callback: ResizeObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(callback: ResizeObserverCallback) {
      this.callback = callback;
    }
    observe(target: Element) {
      this.targets.add(target);
      resizeRecords.push({ target, callback: this.callback });
    }
    unobserve(target: Element) {
      this.targets.delete(target);
      resizeRecords = resizeRecords.filter((r) => !(r.target === target && r.callback === this.callback));
    }
    disconnect() {
      for (const target of this.targets) this.unobserve(target);
    }
  };
}

function fireResize(target: Element, width = 400, height = 300) {
  const entry = {
    target,
    contentRect: {
      width,
      height,
      top: 0,
      left: 0,
      right: width,
      bottom: height,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    } as DOMRectReadOnly,
    borderBoxSize: [{ inlineSize: width, blockSize: height }],
    contentBoxSize: [{ inlineSize: width, blockSize: height }],
    devicePixelContentBoxSize: [],
  } as unknown as ResizeObserverEntry;
  const snapshot = resizeRecords.slice();
  for (const record of snapshot) {
    if (record.target === target) {
      record.callback([entry], {} as ResizeObserver);
    }
  }
}

function setVisibility(hidden: boolean) {
  hiddenFlag = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

beforeEach(() => {
  hiddenFlag = false;
  resizeRecords = [];
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  const MockRO = makeMockResizeObserver();
  (dom.window as unknown as Record<string, unknown>).ResizeObserver = MockRO;

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLTableCellElement",
    "Text",
    "DocumentFragment",
    "Range",
    "DOMParser",
    "Event",
    "MouseEvent",
    "KeyboardEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ];
  saved = new Map(keys.map((k) => [k, scope[k]]));
  for (const k of keys) {
    if (k === "ResizeObserver") scope[k] = MockRO;
    else if (k === "window") scope[k] = dom.window;
    else if (k === "document") scope[k] = dom.window.document;
    else if (k in dom.window) scope[k] = (dom.window as unknown as Record<string, unknown>)[k];
  }
});

afterEach(async () => {
  jest.useRealTimers();
  await settleReact();
  for (const [k, v] of saved) {
    if (v === undefined) delete scope[k];
    else scope[k] = v;
  }
  dom.window.close();
});

describe("Wave 36 hidden-tab resize guards", () => {
  test("markdown TableView defers resize layout reads while hidden and reconciles on visibility restore", async () => {
    const host = dom.window.document.getElementById("root")!;
    const editor = await Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, host);
        ctx.set(defaultValueCtx, "| A | B |\n| --- | --- |\n| 1 | 2 |\n");
      })
      .use(commonmark)
      .use(gfm)
      .use(
        $prose(
          () =>
            new Plugin({
              props: {
                nodeViews: {
                  table: (node, view, getPos) => new ResizableTableView(node, view, getPos, undefined),
                },
              },
            }),
        ),
      )
      .create();

    const wrapper = host.querySelector<HTMLElement>(".tableWrapper")!;
    expect(wrapper).toBeTruthy();

    let scrollWidthReads = 0;
    let currentScrollWidth = 300;
    Object.defineProperty(wrapper, "clientWidth", { configurable: true, get: () => 300 });
    Object.defineProperty(wrapper, "scrollWidth", {
      configurable: true,
      get: () => {
        scrollWidthReads += 1;
        return currentScrollWidth;
      },
    });

    setVisibility(true);
    const readsBeforeHidden = scrollWidthReads;
    currentScrollWidth = 640;
    fireResize(wrapper, 300, 120);
    expect(scrollWidthReads).toBe(readsBeforeHidden);

    setVisibility(false);
    expect(scrollWidthReads).toBeGreaterThan(readsBeforeHidden);
    expect(wrapper.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(true);

    await editor.destroy();
  });

  test("previewDocument REPORTER sends initial size then defers hidden resizes until visibility restore", () => {
    const html = previewFrameDocument("<p>Hello preview</p>", "", "test-nonce");
    const match = /<script nonce="test-nonce">([\s\S]*?)<\/script>/.exec(html);
    expect(match).toBeTruthy();
    const scriptBody = match![1]!;

    const posted: Array<{ type: string; height: number }> = [];
    let iframeHidden = false;
    let docHeight = 160;
    let heightReads = 0;
    let roCallback: (() => void) | null = null;
    const listeners = new Map<string, Array<() => void>>();

    const fakeDoc = {
      get hidden() {
        return iframeHidden;
      },
      documentElement: {
        get scrollHeight() {
          heightReads += 1;
          return docHeight;
        },
      },
      addEventListener(type: string, fn: () => void) {
        const list = listeners.get(type) ?? [];
        list.push(fn);
        listeners.set(type, list);
      },
      getElementById: () => null,
      getElementsByName: () => [],
    };
    const fakeParent = {
      postMessage(msg: { type: string; height: number }) {
        posted.push(msg);
      },
    };
    class FakeRO {
      constructor(cb: () => void) {
        roCallback = cb;
      }
      observe() {}
    }

    runInNewContext(scriptBody, {
      document: fakeDoc,
      parent: fakeParent,
      ResizeObserver: FakeRO,
      addEventListener: (type: string, fn: () => void) => {
        if (type === "load") fn();
      },
      Element: dom.window.Element,
    });

    expect(posted).toEqual([{ type: INLINE_PREVIEW_SIZE, height: 160 }]);
    expect(roCallback).toBeTruthy();

    iframeHidden = true;
    const readsBeforeHidden = heightReads;
    docHeight = 280;
    roCallback!();
    expect(heightReads).toBe(readsBeforeHidden);
    expect(posted.length).toBe(1);

    iframeHidden = false;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    expect(heightReads).toBeGreaterThan(readsBeforeHidden);
    expect(posted).toEqual([
      { type: INLINE_PREVIEW_SIZE, height: 160 },
      { type: INLINE_PREVIEW_SIZE, height: 280 },
    ]);
  });

  test("onboardingReplay api scenario defers hidden scroller resize focus and reconciles on restore", () => {
    const scroller = dom.window.document.createElement("div");
    scroller.className = "acpmux-scroll";
    const since = dom.window.document.createElement("div");
    since.className = "cv-since";
    const line = dom.window.document.createElement("div");
    line.className = "cv-since__line";
    since.appendChild(line);
    scroller.appendChild(since);
    dom.window.document.body.appendChild(scroller);

    let rectReads = 0;
    let targetTop = 180;
    scroller.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 0,
        left: 0,
        right: 400,
        bottom: 300,
        width: 400,
        height: 300,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    line.getBoundingClientRect = () =>
      ({
        top: targetTop,
        left: 0,
        right: 400,
        bottom: targetTop + 20,
        width: 400,
        height: 20,
        x: 0,
        y: targetTop,
        toJSON: () => ({}),
      }) as DOMRect;

    const rafQueue: FrameRequestCallback[] = [];
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    scope.cancelAnimationFrame = (id: number) => {
      rafQueue[id - 1] = () => {};
    };
    (dom.window as unknown as Record<string, unknown>).requestAnimationFrame = scope.requestAnimationFrame;
    (dom.window as unknown as Record<string, unknown>).cancelAnimationFrame = scope.cancelAnimationFrame;

    jest.useFakeTimers();
    const result = startOnboardingReplay(() => {}, "api");
    expect(result.started).toBe(true);

    // Flush initial rAF to attach the scroll-lock observer while visible.
    while (rafQueue.length > 0) rafQueue.shift()!(0);
    expect(rectReads).toBeGreaterThan(0);

    // Hide document and fire scroller resize: no rAF or rect read should run while hidden.
    setVisibility(true);
    const readsBeforeHidden = rectReads;
    const rafsBeforeHidden = rafQueue.length;
    targetTop = 240;
    fireResize(scroller, 400, 320);
    expect(rafQueue.length).toBe(rafsBeforeHidden);
    expect(rectReads).toBe(readsBeforeHidden);

    // Restore visibility: reconciles immediately.
    setVisibility(false);
    expect(rectReads).toBeGreaterThan(readsBeforeHidden);

    // Cancel scenario cleanly.
    jest.clearAllTimers();
    jest.useRealTimers();
    scope.requestAnimationFrame = origRaf;
    scope.cancelAnimationFrame = origCaf;
    scroller.remove();
  });

  test("onboardingReplay api preserves one-time deferred restore past 2.5s lock expiry and clears on user input", () => {
    const scroller = dom.window.document.createElement("div");
    scroller.className = "acpmux-scroll";
    const since = dom.window.document.createElement("div");
    since.className = "cv-since";
    const line = dom.window.document.createElement("div");
    line.className = "cv-since__line";
    since.appendChild(line);
    scroller.appendChild(since);
    dom.window.document.body.appendChild(scroller);

    let rectReads = 0;
    let targetTop = 180;
    scroller.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 0,
        left: 0,
        right: 400,
        bottom: 300,
        width: 400,
        height: 300,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    line.getBoundingClientRect = () =>
      ({
        top: targetTop,
        left: 0,
        right: 400,
        bottom: targetTop + 20,
        width: 400,
        height: 20,
        x: 0,
        y: targetTop,
        toJSON: () => ({}),
      }) as DOMRect;

    const rafQueue: FrameRequestCallback[] = [];
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    scope.cancelAnimationFrame = (id: number) => {
      rafQueue[id - 1] = () => {};
    };
    (dom.window as unknown as Record<string, unknown>).requestAnimationFrame = scope.requestAnimationFrame;
    (dom.window as unknown as Record<string, unknown>).cancelAnimationFrame = scope.cancelAnimationFrame;

    jest.useFakeTimers();
    try {
      const result = startOnboardingReplay(() => {}, "api");
      expect(result.started).toBe(true);
      while (rafQueue.length > 0) rafQueue.shift()!(0);

      // Hide tab and trigger resize while hidden.
      setVisibility(true);
      targetTop = 260;
      fireResize(scroller, 400, 320);

      // Expire the 2.5s scroll lock timer while still hidden.
      jest.advanceTimersByTime(2600);
      const readsBeforeRestore = rectReads;

      // Returning visible after expiry must still run the deferred one-time restore.
      setVisibility(false);
      expect(rectReads).toBeGreaterThan(readsBeforeRestore);

      // And must NOT re-attach the resize scroll lock afterwards.
      const rafsAfterRestore = rafQueue.length;
      fireResize(scroller, 400, 360);
      expect(rafQueue.length).toBe(rafsAfterRestore);

      // Verify user input discards a pending post-expiry restore.
      const result2 = startOnboardingReplay(() => {}, "api");
      expect(result2.started).toBe(true);
      while (rafQueue.length > 0) rafQueue.shift()!(0);
      setVisibility(true);
      fireResize(scroller, 400, 340);
      jest.advanceTimersByTime(2600);
      const readsBeforeWheel = rectReads;
      scroller.dispatchEvent(new dom.window.Event("wheel"));
      setVisibility(false);
      expect(rectReads).toBe(readsBeforeWheel);
    } finally {
      jest.clearAllTimers();
      jest.useRealTimers();
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
      scroller.remove();
    }
  });
});
