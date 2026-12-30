import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { PreviewCard } from "./PreviewCard";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  jest.useRealTimers();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("PreviewCard post-rAF timeout cleanup guard", () => {
  test("unmounting after beforePaint=false rAF cancels the queued setTimeout", async () => {
    jest.useFakeTimers();
    const pendingRafs = new Map<number, FrameRequestCallback>();
    let nextRafId = 1;
    const hadRaf = "requestAnimationFrame" in scope;
    const hadCaf = "cancelAnimationFrame" in scope;
    const prevRaf = scope.requestAnimationFrame;
    const prevCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextRafId++;
      pendingRafs.set(id, cb);
      return id;
    };
    scope.cancelAnimationFrame = (id: number) => {
      pendingRafs.delete(id);
    };

    try {
      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);

      await act(async () => {
        root?.render(
          <PreviewCard
            id="turn-1"
            x={0}
            center={50}
            viewportHeight={400}
            prompt="Hello"
            reply={[]}
            row={0}
            onPointerLeave={() => {}}
          />,
        );
      });
      // Second render with identical content triggers placeSoon(false) (rAF -> setTimeout).
      await act(async () => {
        root?.render(
          <PreviewCard
            id="turn-1"
            x={0}
            center={50}
            viewportHeight={400}
            prompt="Hello"
            reply={[]}
            row={0}
            onPointerLeave={() => {}}
          />,
        );
      });

      const card = container.querySelector<HTMLElement>(".acpmux-minimap__card");
      expect(card).not.toBeNull();
      let readsAfterUnmount = 0;
      const origRect = card!.getBoundingClientRect.bind(card!);
      card!.getBoundingClientRect = () => {
        readsAfterUnmount += 1;
        return origRect();
      };

      // Fire the rAF callback so it queues the post-paint setTimeout(run, 0).
      const callbacks = Array.from(pendingRafs.values());
      pendingRafs.clear();
      for (const cb of callbacks) cb(0);
      readsAfterUnmount = 0;

      // Unmount before the 0ms timer runs: cleanup must clear the queued timer.
      await act(async () => {
        root?.unmount();
      });
      root = null;

      jest.advanceTimersByTime(10);
      expect(readsAfterUnmount).toBe(0);
    } finally {
      if (hadRaf) scope.requestAnimationFrame = prevRaf;
      else delete scope.requestAnimationFrame;
      if (hadCaf) scope.cancelAnimationFrame = prevCaf;
      else delete scope.cancelAnimationFrame;
    }
  });
});
