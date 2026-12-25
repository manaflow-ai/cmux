// l10n-allow-file: 120Hz outputViewport ResizeObserver sharing, rAF scroll coalescing, and expanded-stream regression suite.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { watchOutputViewport } from "../src/agent-session/acpmux/conversation/outputViewport";

describe("watchOutputViewport 120Hz budget", () => {
  test("shares one ResizeObserver across mounted outputs, coalesces scroll reads to rAF, and skips expanded preview reflow flips", async () => {
    const dom = new JSDOM("<!doctype html><main></main>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window;
    const rafQueue: FrameRequestCallback[] = [];
    let rafId = 0;
    win.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return ++rafId;
    };
    win.cancelAnimationFrame = () => {};

    let resizeObserverInstances = 0;
    let resizeCallback: ResizeObserverCallback | undefined;
    (win as unknown as Record<string, unknown>).ResizeObserver = class {
      constructor(cb: ResizeObserverCallback) {
        resizeObserverInstances += 1;
        resizeCallback = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    };

    let scrollHeightReads = 0;
    let clientHeightReads = 0;
    let ownScrollTopWrites = 0;
    let previewAttrFlips = 0;
    let toggleAttrCalls = 0;
    let testWriting = false;

    const main = win.document.querySelector("main")!;
    const nodes: HTMLElement[] = [];
    for (let i = 0; i < 30; i += 1) {
      const pre = win.document.createElement("pre");
      let sTop = 40;
      let sHeight = 600;
      pre.dataset.preview = i < 10 ? "cut" : "all";
      Object.defineProperties(pre, {
        scrollHeight: {
          configurable: true,
          get() {
            scrollHeightReads += 1;
            return sHeight;
          },
        },
        clientHeight: {
          configurable: true,
          get() {
            clientHeightReads += 1;
            return pre.getAttribute("data-preview") === "cut" ? 160 : 600;
          },
        },
        scrollTop: {
          configurable: true,
          get() {
            return sTop;
          },
          set(v: number) {
            if (!testWriting) ownScrollTopWrites += 1;
            sTop = v;
          },
        },
      });
      const origToggle = pre.toggleAttribute.bind(pre);
      pre.toggleAttribute = (name: string, force?: boolean) => {
        if (name === "data-more-below") toggleAttrCalls += 1;
        return origToggle(name, force);
      };
      (pre as unknown as { _setHeight: (h: number) => void })._setHeight = (h: number) => {
        sHeight = h;
      };
      main.append(pre);
      nodes.push(pre);
    }

    const flipWatcher = new win.MutationObserver((records) => {
      for (const r of records) {
        if (r.type === "attributes" && r.attributeName === "data-preview") previewAttrFlips += 1;
      }
    });
    flipWatcher.observe(nodes[0]!, { attributes: true, attributeFilter: ["data-preview"] });

    const overflowEvents: boolean[] = [];
    const stops = nodes.map((node, index) =>
      watchOutputViewport(node, (value) => {
        if (index === 0) overflowEvents.push(value);
      }),
    );

    try {
      // All 30 mounted outputs share 1 ResizeObserver instance.
      expect(resizeObserverInstances).toBe(1);

      // Expand node 0 after its compact cap (160px) was captured.
      nodes[0]!.dataset.preview = "all";
      await Promise.resolve();
      for (const cb of rafQueue.splice(0, rafQueue.length)) cb(performance.now());
      flipWatcher.takeRecords();

      scrollHeightReads = 0;
      clientHeightReads = 0;
      ownScrollTopWrites = 0;
      previewAttrFlips = 0;
      toggleAttrCalls = 0;

      // Simulate 60 frames @ 120Hz with 3 scroll events/frame on node 1 + live streaming tokens on expanded node 0.
      for (let f = 0; f < 60; f += 1) {
        for (let e = 0; e < 3; e += 1) {
          testWriting = true;
          nodes[1]!.scrollTop = 20 + ((f * 3 + e) % 200);
          testWriting = false;
          nodes[1]!.dispatchEvent(new win.Event("scroll"));
        }
        (nodes[0] as unknown as { _setHeight: (h: number) => void })._setHeight(600 + f * 18);
        nodes[0]!.append(`line ${f}\n`);
        await Promise.resolve();
        const due = rafQueue.splice(0, rafQueue.length);
        for (const cb of due) cb(performance.now());
        await Promise.resolve();
      }

      // 60 rAF-coalesced scroll reads (not 180) + 60 streaming reads = 120 total.
      expect(scrollHeightReads).toBe(120);
      expect(clientHeightReads).toBe(120);
      // Zero `data-preview` reflow flips or `scrollTop` restore writes while streaming above the compact cap.
      expect(previewAttrFlips).toBe(0);
      expect(ownScrollTopWrites).toBe(0);
      // `data-more-below` didn't change state on node 1 (always > 1px from bottom), so at most 1 write.
      expect(toggleAttrCalls).toBeLessThanOrEqual(1);

      // Shrinking content below compact cap after a resize still re-verifies overflow accurately.
      (nodes[0] as unknown as { _setHeight: (h: number) => void })._setHeight(100);
      resizeCallback?.([{ target: nodes[0]! } as unknown as ResizeObserverEntry], {} as ResizeObserver);
      for (const cb of rafQueue.splice(0, rafQueue.length)) cb(performance.now());
      expect(overflowEvents.at(-1)).toBe(false);
    } finally {
      flipWatcher.disconnect();
      for (const stop of stops) stop();
      win.close();
    }
  });
});
