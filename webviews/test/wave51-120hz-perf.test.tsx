import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { MOTION_EASE_OUT, MOTION_MS } from "../src/motion/scale.generated";
import { motionToken, motionTokens, warmMotionTokens } from "../src/ui/motion/motionTokens";
import { TextRoll } from "../src/ui/motion/TextRoll";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => void | Promise<void>) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><head></head><body><div id=root></div></body></html>", {
      url: "http://localhost/",
    });
    const keys = [
      "window",
      "document",
      "navigator",
      "Node",
      "HTMLElement",
      "Element",
      "MutationObserver",
      "getComputedStyle",
      "matchMedia",
      "IS_REACT_ACT_ENVIRONMENT",
    ] as const;
    const saved = new Map<string, unknown>();
    for (const key of keys) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      MutationObserver: dom.window.MutationObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    delete scope.matchMedia;
    try {
      await run(dom);
    } finally {
      await settleReact();
      dom.window.close();
      for (const [key, value] of saved) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
    }
  };
}

describe("Wave 51 — Cached motionTokens across warmNow, TextRoll, scrollers, listMotion, turnEndFold & fieldGrowth", () => {
  test(
    "warmMotionTokens batches all token names into a single getComputedStyle call per node",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const doc = dom.window.document;
      const node = doc.createElement("div");
      doc.body.appendChild(node);

      const realComputed = win.getComputedStyle.bind(win);
      let computedCalls = 0;
      win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
        computedCalls += 1;
        return realComputed(el, pseudo);
      }) as typeof win.getComputedStyle;

      let scheduled: (() => void) | undefined;
      (win as unknown as { requestIdleCallback?: (cb: () => void) => number }).requestIdleCallback = (cb) => {
        scheduled = cb;
        return 1;
      };
      (win as unknown as { cancelIdleCallback?: () => void }).cancelIdleCallback = () => {
        scheduled = undefined;
      };

      const names = ["--agent-motion-move", "--agent-ease-out", "--cmux-motion-settle", "--cmux-ease-settle"] as const;
      const stop = warmMotionTokens(node, names);
      try {
        expect(scheduled).toBeDefined();
        scheduled?.();
        // Batched warmNow reads all 4 tokens via 1 getComputedStyle call (not 4).
        expect(computedCalls).toBe(1);
        // Subsequent reads across all 4 tokens hit cache with 0 additional getComputedStyle calls.
        expect(motionTokens(node, names, doc)).toHaveLength(4);
        for (const name of names) motionToken(node, name, doc);
        expect(computedCalls).toBe(1);
      } finally {
        stop();
      }
    }),
  );

  test(
    "TextRoll reuses cached motionTokens across repeated rolls instead of calling getComputedStyle twice per roll",
    withDom(async (dom) => {
      const win = dom.window as unknown as Window;
      const doc = dom.window.document;
      const host = doc.getElementById("root")!;

      const realComputed = win.getComputedStyle.bind(win);
      let nodeComputedCalls = 0;
      let totalComputedCalls = 0;
      win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
        totalComputedCalls += 1;
        if (el !== doc.documentElement) nodeComputedCalls += 1;
        const base = realComputed(el, pseudo);
        return {
          getPropertyValue(prop: string) {
            if (prop === "--ui-text-roll-ms") return `${MOTION_MS.standard}ms`;
            if (prop === "--ui-text-roll-ease") return MOTION_EASE_OUT;
            return base.getPropertyValue(prop);
          },
        } as unknown as CSSStyleDeclaration;
      }) as typeof win.getComputedStyle;

      // Provide a minimal WAAPI animate() stub so TextRoll's width-ease layout effect runs.
      const proto = dom.window.HTMLElement.prototype as unknown as {
        animate?: () => { id: string; cancel: () => void };
      };
      const origAnimate = proto.animate;
      proto.animate = () => ({ id: "", cancel: () => {} });

      let root: Root | undefined;
      try {
        root = createRoot(host);
        await act(async () => {
          root!.render(<TextRoll turn="Thinking">Thinking</TextRoll>);
        });
        for (let i = 1; i <= 20; i += 1) {
          await act(async () => {
            root!.render(<TextRoll turn={`Step ${i}`}>{`Step ${i}`}</TextRoll>);
          });
        }
        // Without caching, 20 rolls x 2 layout effects = up to 40 getComputedStyle(node) calls;
        // cached via motionTokens = at most 1 call on the cell node (and <=2 total incl. root motionMode).
        expect(nodeComputedCalls).toBeLessThanOrEqual(1);
        expect(totalComputedCalls).toBeLessThanOrEqual(2);
      } finally {
        if (root) await act(async () => root!.unmount());
        if (origAnimate === undefined) delete proto.animate;
        else proto.animate = origAnimate;
      }
    }),
  );
});
