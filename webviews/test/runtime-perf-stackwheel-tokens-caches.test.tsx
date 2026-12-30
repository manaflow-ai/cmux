// Verifies runtime perf improvements in PR #2m:
// - stackWheel.ts caches the enclosing transcript scroller and card across 120Hz wheel bursts (0 repeated getComputedStyle)
// - fold.ts, apps/scene/motionProps.ts, and VirtualTranscript/Thinking route motion-token reads through motionTokens cache
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { installStackWheel } from "../src/agent-session/acpmux/conversation/stackWheel";
import { foldMotion } from "../src/agent-session/acpmux/conversation/fold";
import { MOTION_MS, MOTION_SETTLE_MS } from "../src/motion/scale.generated";
import { sceneMotionEnv } from "../src/apps/scene/motionProps";

describe("PR #2m: cached stackWheel scroller lookup and cached motionToken reads", () => {
  test("installStackWheel caches enclosing .acpmux-scroll and card with zero repeated getComputedStyle across wheel bursts", () => {
    const dom = new JSDOM(
      `<!doctype html><html><body>
        <div class="acpmux-scroll"><div class="acpmux-edited"><div id="stack"></div></div></div>
      </body></html>`,
      { url: "https://cmux.test/" },
    );
    const { window } = dom;
    const doc = window.document;
    const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
    const card = doc.querySelector<HTMLElement>(".acpmux-edited")!;
    const stack = doc.getElementById("stack")!;

    Object.defineProperty(scroller, "scrollHeight", { configurable: true, value: 2000 });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 600 });
    Object.defineProperty(stack, "scrollHeight", { configurable: true, value: 800 });
    Object.defineProperty(stack, "clientHeight", { configurable: true, value: 200 });
    Object.defineProperty(stack, "scrollTop", { configurable: true, writable: true, value: 0 });
    scroller.getBoundingClientRect = () =>
      ({ top: 0, bottom: 600, left: 0, right: 800, width: 800, height: 600, x: 0, y: 0, toJSON() {} }) as DOMRect;
    card.getBoundingClientRect = () =>
      ({ top: 100, bottom: 500, left: 0, right: 800, width: 800, height: 400, x: 0, y: 100, toJSON() {} }) as DOMRect;

    let computedCalls = 0;
    const realGetComputedStyle = window.getComputedStyle.bind(window);
    window.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      computedCalls += 1;
      return realGetComputedStyle(el, pseudo);
    }) as typeof window.getComputedStyle;

    const stop = installStackWheel(stack);
    for (let i = 0; i < 30; i += 1) {
      stack.dispatchEvent(new window.WheelEvent("wheel", { deltaY: 20, deltaX: 0, cancelable: true }));
    }
    expect(computedCalls).toBe(0);
    stop();
    dom.window.close();
  });

  test("foldMotion and sceneMotionEnv share cached motionToken reads across repeated calls", () => {
    const dom = new JSDOM("<!doctype html><html><body><div class=cv-fold></div></body></html>", {
      url: "https://cmux.test/",
    });
    const { window } = dom;
    const doc = window.document;
    const fold = doc.querySelector<HTMLElement>(".cv-fold")!;

    let computedReads = 0;
    window.getComputedStyle = (() =>
      ({
        getPropertyValue: (name: string) => {
          computedReads += 1;
          if (name === "--agent-motion-move") return `${MOTION_MS.standard}ms`;
          if (name === "--cv-fold-duration") return `${MOTION_SETTLE_MS}ms`;
          if (name === "--cv-fold-ease") return "ease-out";
          if (name === "--agent-motion-in") return `${MOTION_MS.micro}ms`;
          return "";
        },
      }) as unknown as CSSStyleDeclaration) as typeof window.getComputedStyle;

    // 10 fold duration + easing calls read each token once (3 reads total, not 30).
    for (let i = 0; i < 10; i += 1) {
      expect(foldMotion.duration(fold)).toBe(MOTION_SETTLE_MS);
      expect(foldMotion.easing(fold)).toBe("ease-out");
    }
    expect(computedReads).toBe(3);

    // 10 sceneMotionEnv calls read --agent-motion-in once (1 read, not 10).
    const beforeScene = computedReads;
    for (let i = 0; i < 10; i += 1) {
      expect(sceneMotionEnv(doc).speed).toBe(1);
    }
    expect(computedReads - beforeScene).toBe(1);
    dom.window.close();
  });
});
