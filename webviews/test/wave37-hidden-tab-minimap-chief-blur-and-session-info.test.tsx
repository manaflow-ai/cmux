import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";

const dom = new JSDOM('<!doctype html><html data-cmux-see-through><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
const scope = globalThis as Record<string, unknown>;

let hiddenState = false;
Object.defineProperty(dom.window.document, "hidden", {
  configurable: true,
  get: () => hiddenState,
});
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => (hiddenState ? "hidden" : "visible"),
});

const rafQueue = new Map<number, FrameRequestCallback>();
let rafSeq = 0;
const requestFrame = (cb: FrameRequestCallback) => {
  const id = ++rafSeq;
  rafQueue.set(id, cb);
  return id;
};
const cancelFrame = (id: number) => {
  rafQueue.delete(id);
};
const flushRafs = () => {
  const pending = [...rafQueue.values()];
  rafQueue.clear();
  for (const cb of pending) cb(performance.now());
};

const roCallbacks = new Map<Element, Set<ResizeObserverCallback>>();
class ResizeObserverMock {
  private cb: ResizeObserverCallback;
  private targets = new Set<Element>();
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(el: Element) {
    this.targets.add(el);
    let set = roCallbacks.get(el);
    if (!set) {
      set = new Set();
      roCallbacks.set(el, set);
    }
    set.add(this.cb);
  }
  unobserve(el: Element) {
    this.targets.delete(el);
    roCallbacks.get(el)?.delete(this.cb);
  }
  disconnect() {
    for (const el of this.targets) roCallbacks.get(el)?.delete(this.cb);
    this.targets.clear();
  }
}
function fireResize(el: Element, width: number, height: number) {
  const entry = {
    target: el,
    contentRect: { width, height, top: 0, left: 0, right: width, bottom: height, x: 0, y: 0, toJSON: () => ({}) },
    borderBoxSize: [{ inlineSize: width, blockSize: height }],
    contentBoxSize: [{ inlineSize: width, blockSize: height }],
    devicePixelContentBoxSize: [],
  } as unknown as ResizeObserverEntry;
  for (const cb of roCallbacks.get(el) ?? []) cb([entry], {} as ResizeObserver);
}

const origProps: Record<string, unknown> = {};
const globalsToSet: Record<string, unknown> = {
  window: win,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  SVGElement: dom.window.SVGElement,
  Node: dom.window.Node,
  Event: dom.window.Event,
  CustomEvent: dom.window.CustomEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  ResizeObserver: ResizeObserverMock,
  CSS: { supports: (property: string) => property !== "-webkit-backdrop-filter" },
  matchMedia: (query: string) => ({
    matches: false,
    media: query,
    addEventListener: () => {},
    removeEventListener: () => {},
  }),
  requestAnimationFrame: requestFrame,
  cancelAnimationFrame: cancelFrame,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const [key, value] of Object.entries(globalsToSet)) {
  origProps[key] = scope[key];
  scope[key] = value;
}
Object.assign(win, {
  CSS: globalsToSet.CSS,
  ResizeObserver: ResizeObserverMock,
  requestAnimationFrame: requestFrame,
  cancelAnimationFrame: cancelFrame,
});

const { attachSeeThroughBlur } = await import("../src/ui/glass/seeThroughBlur");
const { ChiefWeb } = await import("../src/chief-web/ChiefWeb");
const { SessionInfo } = await import("../src/agent-session/acpmux/session-info/SessionInfo");
const { ChatMinimap } = await import("../src/agent-session/acpmux/chatMinimap/ChatMinimap");
const { setChatDisplay } = await import("../src/agent-session/acpmux/chatDisplay");

function setVisibility(hidden: boolean) {
  hiddenState = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

const roots: Root[] = [];
function mount(element: React.ReactElement) {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  roots.push(root);
  act(() => {
    root.render(element);
  });
  return { host, root };
}

afterEach(() => {
  while (roots.length > 0) {
    const r = roots.pop()!;
    act(() => r.unmount());
  }
  rafQueue.clear();
  setVisibility(false);
  setChatDisplay({ "agentPane.display.vscodeMinimap": false });
});

afterAll(() => {
  for (const [key, value] of Object.entries(origProps)) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  dom.window.close();
});

describe("Wave 37 hidden-tab guards and pre-paint scroll", () => {
  test("seeThroughBlur pauses rAF/resize work while hidden and reconciles on restore", () => {
    const layer = dom.window.document.createElement("div");
    const underlay = dom.window.document.createElement("div");
    const surface = dom.window.document.createElement("div");
    layer.append(underlay, surface);
    dom.window.document.body.appendChild(layer);

    let rectReads = 0;
    const makeRect = (top: number) =>
      ({
        top,
        left: 0,
        right: 200,
        bottom: top + 100,
        width: 200,
        height: 100,
        x: 0,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;
    surface.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(10);
    };
    underlay.getBoundingClientRect = () => makeRect(0);

    const detach = attachSeeThroughBlur(surface);
    expect(rectReads).toBeGreaterThan(0);

    // Hide page: cancels in-flight rAF and suppresses hidden resize/transition kicks.
    setVisibility(true);
    expect(rafQueue.size).toBe(0);
    const readsWhileHidden = rectReads;
    fireResize(surface, 220, 110);
    win.dispatchEvent(new dom.window.Event("resize"));
    surface.dispatchEvent(new dom.window.Event("transitionrun"));
    expect(rafQueue.size).toBe(0);
    expect(rectReads).toBe(readsWhileHidden);

    // Restore visibility: queues reconciliation frame and measures once flushed.
    setVisibility(false);
    expect(rafQueue.size).toBeGreaterThan(0);
    flushRafs();
    expect(rectReads).toBeGreaterThan(readsWhileHidden);

    detach();
    layer.remove();
  });

  test("ChiefWeb defers viewport resize CSS variable writes while hidden and reconciles on restore", () => {
    let vpHeight = 600;
    let vpTop = 0;
    const vpListeners = new Map<string, Set<() => void>>();
    const fakeViewport = {
      get height() {
        return vpHeight;
      },
      get offsetTop() {
        return vpTop;
      },
      addEventListener(type: string, fn: () => void) {
        let set = vpListeners.get(type);
        if (!set) {
          set = new Set();
          vpListeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: () => void) {
        vpListeners.get(type)?.delete(fn);
      },
    };
    const origViewport = (win as Record<string, unknown>).visualViewport;
    (win as Record<string, unknown>).visualViewport = fakeViewport;

    try {
      const api = {
        me: () => new Promise<never>(() => {}),
        state: () => new Promise<never>(() => {}),
        send: () => new Promise<never>(() => {}),
        stop: () => new Promise<never>(() => {}),
      };
      const { host } = mount(<ChiefWeb api={api as never} />);
      const rootEl = host.querySelector<HTMLElement>(".chief-web");
      expect(rootEl).toBeTruthy();
      expect(rootEl!.style.getPropertyValue("--chief-height")).toBe("600px");

      // Hide page and fire resize: CSS variable must not update while hidden.
      setVisibility(true);
      vpHeight = 820;
      vpTop = 24;
      for (const fn of vpListeners.get("resize") ?? []) fn();
      win.dispatchEvent(new dom.window.Event("resize"));
      expect(rootEl!.style.getPropertyValue("--chief-height")).toBe("600px");
      expect(rootEl!.style.getPropertyValue("--chief-top")).toBe("0px");

      // Restore visibility: reconciles immediately.
      setVisibility(false);
      expect(rootEl!.style.getPropertyValue("--chief-height")).toBe("820px");
      expect(rootEl!.style.getPropertyValue("--chief-top")).toBe("24px");
    } finally {
      (win as Record<string, unknown>).visualViewport = origViewport;
    }
  });

  test("ChatMinimap defers hidden-tab resize/scroll redraws and resumes on visibility restore", () => {
    setChatDisplay({ "agentPane.display.vscodeMinimap": true });
    const scroller = dom.window.document.createElement("div");
    Object.defineProperties(scroller, {
      scrollHeight: { configurable: true, value: 1200 },
      clientHeight: { configurable: true, value: 400 },
      scrollTop: { configurable: true, writable: true, value: 0 },
    });
    dom.window.document.body.appendChild(scroller);

    const layout = {
      rows: [],
      totalHeight: 1200,
      contentWidth: 600,
      byId: new Map(),
    };
    const scrollerRef = { current: scroller as HTMLElement | null };

    const { host } = mount(
      <ChatMinimap
        rows={[]}
        layout={layout as never}
        scroller={scrollerRef}
        viewportHeight={500}
        foot={480}
        width={1400}
        scrolls
      />,
    );
    expect(host.querySelector("canvas")).toBeTruthy();

    // Hide page: cancels any queued frame and suppresses hidden resize & scroll frames.
    setVisibility(true);
    expect(rafQueue.size).toBe(0);
    win.dispatchEvent(new dom.window.Event("resize"));
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(rafQueue.size).toBe(0);

    // Restore visibility: queues deferred draw and follow frame.
    setVisibility(false);
    expect(rafQueue.size).toBeGreaterThan(0);

    scroller.remove();
  });

  test("SessionInfo reveal scrolls section into view synchronously in useLayoutEffect before passive effects", () => {
    const order: string[] = [];
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function () {
      order.push("scrollIntoView");
    };
    function PassiveProbe() {
      React.useEffect(() => {
        order.push("passiveEffect");
      }, []);
      return null;
    }
    let onRevealedCalled = false;
    try {
      mount(
        <>
          <PassiveProbe />
          <SessionInfo
            summary={{ sessionId: "s1", cwd: "/repo", branch: "main" }}
            revealed={{ section: "environment", at: 1 }}
            onRevealed={() => {
              onRevealedCalled = true;
            }}
          />
        </>,
      );
      expect(onRevealedCalled).toBe(true);
      expect(order).toEqual(["scrollIntoView", "passiveEffect"]);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });
});
