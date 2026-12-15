import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  animateScrollBy,
  MOTION_SCROLL_EVENT,
  reducedMotion,
  settleScroll,
  stopScroll,
} from "../src/agent-session/acpmux/threadMinimap/scrollMotion";
import { MOTION_MS } from "../src/motion/scale.generated";
import { writeScrollTop } from "../src/agent-session/acpmux/conversation/scrollController";

test("120Hz wheel glide caches clientHeight, retargets in place, and avoids per-frame scrollTop reads", () => {
  const dom = new JSDOM('<!doctype html><html><body><div id="scroller"></div></body></html>');
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = win.document;
  Object.defineProperty(doc, "hidden", { configurable: true, value: false });
  const scroller = doc.getElementById("scroller") as HTMLElement;

  let resizeCallback: ResizeObserverCallback | undefined;
  let observerCount = 0;
  class FakeResizeObserver {
    constructor(cb: ResizeObserverCallback) {
      observerCount += 1;
      resizeCallback = cb;
    }
    observe() {}
    unobserve() {}
    disconnect() {}
  }
  win.ResizeObserver = FakeResizeObserver as unknown as typeof ResizeObserver;

  let top = 4000;
  let clientHeightReads = 0;
  let scrollHeightReads = 0;
  let scrollTopReads = 0;
  let listenerAdds = 0;
  let listenerRemoves = 0;
  let announcements = 0;

  const origAdd = win.addEventListener.bind(win);
  const origRemove = win.removeEventListener.bind(win);
  win.addEventListener = ((...args: Parameters<typeof win.addEventListener>) => {
    listenerAdds += 1;
    return origAdd(...args);
  }) as typeof win.addEventListener;
  win.removeEventListener = ((...args: Parameters<typeof win.removeEventListener>) => {
    listenerRemoves += 1;
    return origRemove(...args);
  }) as typeof win.removeEventListener;

  Object.defineProperties(scroller, {
    clientHeight: {
      configurable: true,
      get() {
        clientHeightReads += 1;
        return 600;
      },
    },
    scrollHeight: {
      configurable: true,
      get() {
        scrollHeightReads += 1;
        return 20_000;
      },
    },
    scrollTop: {
      configurable: true,
      get() {
        scrollTopReads += 1;
        return top;
      },
      set(value: number) {
        top = Math.max(0, Math.min(19_400, Math.round(value)));
      },
    },
  });
  scroller.addEventListener(MOTION_SCROLL_EVENT, () => {
    announcements += 1;
  });

  const savedRaf = globalThis.requestAnimationFrame;
  const savedCancel = globalThis.cancelAnimationFrame;
  const savedNow = performance.now;
  let now = 1000;
  let nextHandle = 0;
  const pending = new Map<number, FrameRequestCallback>();
  performance.now = () => now;
  globalThis.requestAnimationFrame = (cb) => {
    pending.set(++nextHandle, cb);
    return nextHandle;
  };
  globalThis.cancelAnimationFrame = (id) => {
    pending.delete(id);
  };

  try {
    let finishes = 0;
    const stepFrame = (dt = 8.333) => {
      now += dt;
      const entries = [...pending.entries()];
      pending.clear();
      for (const [, cb] of entries) cb(now);
    };

    // Simulate 30 consecutive mouse-wheel notches over 120Hz frames.
    animateScrollBy(scroller, -120, 180, [0.22, 1, 0.36, 1], false, () => {
      finishes += 1;
    });
    for (let notch = 0; notch < 29; notch += 1) {
      stepFrame(8.333);
      animateScrollBy(scroller, -120, 180, [0.33, 1, 0.68, 1], false, () => {
        finishes += 1;
      });
    }
    // Drain the tail of the glide at 120Hz.
    for (let i = 0; i < 40 && pending.size > 0; i += 1) stepFrame(8.333);

    expect(observerCount).toBe(1);
    // Only the initial clientHeight observation read occurred (zero per-frame reads across ~70 frames).
    expect(clientHeightReads).toBe(1);
    // Only the initial scrollTop/scrollHeight read occurred across all 30 notches + 70 frames.
    expect(scrollTopReads).toBe(1);
    expect(scrollHeightReads).toBe(1);
    // Listeners were attached once and removed once, not 30 times.
    expect(listenerAdds).toBe(3);
    expect(listenerRemoves).toBe(3);
    expect(announcements).toBeGreaterThan(20);
    expect(finishes).toBe(30);
    expect(top).toBeLessThan(4000);

    // An external scrollController write invalidates the cached offset on the next frame.
    let anchorDone = false;
    animateScrollBy(scroller, -100, 100, [0, 0, 1, 1], false, () => {
      anchorDone = true;
    });
    stepFrame(50);
    const beforeAnchor = top;
    writeScrollTop(scroller, beforeAnchor + 500, "anchor");
    stepFrame(50);
    expect(anchorDone).toBe(true);
    expect(top).toBe(beforeAnchor + 500 - 50);

    // Collapsing the scroller via ResizeObserver cancels an active wheel glide without clientHeight polling.
    let collapsed = false;
    animateScrollBy(scroller, -200, 180, [0, 0, 1, 1], false, () => {
      collapsed = true;
    });
    expect(resizeCallback).toBeDefined();
    resizeCallback!(
      [
        {
          target: scroller,
          borderBoxSize: [{ blockSize: 0, inlineSize: 0 }],
          contentRect: { height: 0, width: 0 },
        } as unknown as ResizeObserverEntry,
      ],
      {} as ResizeObserver,
    );
    expect(collapsed).toBe(true);
    expect(pending.size).toBe(0);
    stopScroll(scroller);
  } finally {
    globalThis.requestAnimationFrame = savedRaf;
    globalThis.cancelAnimationFrame = savedCancel;
    performance.now = savedNow;
    dom.window.close();
  }
});

test("settleScroll batches layout reads to once per frame", () => {
  const dom = new JSDOM('<!doctype html><html><body><div id="scroller"></div></body></html>');
  const win = dom.window as unknown as Window & typeof globalThis;
  const scroller = win.document.getElementById("scroller") as HTMLElement;

  let clientHeightReads = 0;
  let scrollHeightReads = 0;
  let scrollTopReads = 0;
  let top = 100;

  Object.defineProperties(scroller, {
    clientHeight: {
      configurable: true,
      get() {
        clientHeightReads += 1;
        return 500;
      },
    },
    scrollHeight: {
      configurable: true,
      get() {
        scrollHeightReads += 1;
        return 3000;
      },
    },
    scrollTop: {
      configurable: true,
      get() {
        scrollTopReads += 1;
        return top;
      },
      set(v: number) {
        top = v;
      },
    },
  });

  const savedRaf = globalThis.requestAnimationFrame;
  const savedCancel = globalThis.cancelAnimationFrame;
  const pending = new Map<number, FrameRequestCallback>();
  let nextHandle = 0;
  globalThis.requestAnimationFrame = (cb) => {
    pending.set(++nextHandle, cb);
    return nextHandle;
  };
  globalThis.cancelAnimationFrame = (id) => {
    pending.delete(id);
  };

  try {
    settleScroll(scroller, () => undefined, 1, { unmeasured: () => 50 });
    for (const cb of Array.from(pending.values())) cb(16);
    expect(clientHeightReads).toBe(1);
    expect(scrollHeightReads).toBe(1);
    expect(scrollTopReads).toBe(1);
    expect(top).toBe(150);
  } finally {
    globalThis.requestAnimationFrame = savedRaf;
    globalThis.cancelAnimationFrame = savedCancel;
    dom.window.close();
  }
});

test("reducedMotion caches --agent-motion-in via motionToken across repeated queries", () => {
  const dom = new JSDOM("<!doctype html><html><body></body></html>");
  const win = dom.window as unknown as Window & typeof globalThis;
  const savedDoc = globalThis.document;
  const savedMatchMedia = globalThis.matchMedia;
  let computedCalls = 0;
  const origComputed = win.getComputedStyle.bind(win);
  win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
    computedCalls += 1;
    return origComputed(el, pseudo);
  }) as typeof win.getComputedStyle;

  try {
    (globalThis as unknown as { document: Document }).document = win.document;
    globalThis.matchMedia = (() => ({
      matches: false,
      media: "",
      addEventListener() {},
      removeEventListener() {},
    })) as unknown as typeof globalThis.matchMedia;

    win.document.documentElement.style.setProperty("--agent-motion-in", `${MOTION_MS.micro}ms`);
    for (let i = 0; i < 100; i += 1) expect(reducedMotion()).toBe(false);
    expect(computedCalls).toBe(1);

    win.document.documentElement.style.setProperty("--agent-motion-in", "0ms");
    expect(reducedMotion()).toBe(true);
    expect(computedCalls).toBe(2);
  } finally {
    (globalThis as unknown as { document: Document }).document = savedDoc;
    globalThis.matchMedia = savedMatchMedia;
    dom.window.close();
  }
});
