// l10n-allow-file: 120Hz StepWindow rAF batching and overscan-cushion regression suite.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useMemo, useRef } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function setupDom() {
  const dom = new JSDOM("<!doctype html><div id=root></div>", {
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

  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Element",
    "Node",
    "Event",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame,
    cancelAnimationFrame: win.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  cleanups.push(() => {
    for (const [key, had, value] of saved) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
    win.close();
  });

  return {
    win,
    flushRaf() {
      const due = rafQueue.splice(0, rafQueue.length);
      for (const cb of due) cb(performance.now());
    },
    pendingRafCount: () => rafQueue.length,
  };
}

describe("StepWindow 120Hz scroll batching", () => {
  test("coalesces multi-event 120Hz scroll bursts into 1 rAF read-then-commit pass with zero closest() walks", async () => {
    const { win, flushRaf, pendingRafCount } = setupDom();
    const { useStepWindow } = await import("../src/agent-session/acpmux/conversation/stepWindow");

    let scrollTopVal = 0;
    let closestCalls = 0;
    let rectReads = 0;
    let reactCommits = 0;

    const origClosest = win.HTMLElement.prototype.closest;
    win.HTMLElement.prototype.closest = function (this: HTMLElement, sel: string) {
      closestCalls += 1;
      return origClosest.call(this, sel);
    };

    const LIST_COUNT = 4;
    const STEPS_PER_LIST = 200;
    const STEP_H = 22;
    const VIEW_H = 600;
    const LIST_OFFSETS = [0, 4800, 9600, 14400];

    const proto = win.HTMLElement.prototype;
    proto.getClientRects = function (this: HTMLElement) {
      rectReads += 1;
      return [{ top: 0, left: 0, width: 500, height: 100 }] as unknown as DOMRectList;
    };
    proto.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      if (this.classList.contains("acpmux-scroll")) {
        return {
          top: 0,
          bottom: VIEW_H,
          height: VIEW_H,
          left: 0,
          right: 600,
          width: 600,
          x: 0,
          y: 0,
          toJSON() {},
        } as DOMRect;
      }
      const idx = this.dataset.listIdx !== undefined ? Number(this.dataset.listIdx) : -1;
      if (idx >= 0) {
        const top = LIST_OFFSETS[idx]! - scrollTopVal;
        const h = STEPS_PER_LIST * STEP_H;
        return {
          top,
          bottom: top + h,
          height: h,
          left: 0,
          right: 600,
          width: 600,
          x: 0,
          y: top,
          toJSON() {},
        } as DOMRect;
      }
      return {
        top: 0,
        bottom: STEP_H,
        height: STEP_H,
        left: 0,
        right: 600,
        width: 600,
        x: 0,
        y: 0,
        toJSON() {},
      } as DOMRect;
    };
    Object.defineProperty(proto, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-scroll") ? VIEW_H : 0;
      },
    });

    function StepList({ listIdx }: { listIdx: number }) {
      const listRef = useRef<HTMLDivElement | null>(null);
      const keys = useMemo(() => Array.from({ length: STEPS_PER_LIST }, (_, i) => `s-${listIdx}-${i}`), [listIdx]);
      const pieces = useStepWindow({ list: listRef, keys });
      reactCommits += 1;
      return (
        <div className="acpmux-row">
          <div ref={listRef} data-list-idx={listIdx}>
            {pieces.map((p, i) =>
              p.rest !== undefined ? (
                <div key={`r-${i}`} style={{ height: p.rest }} />
              ) : (
                Array.from({ length: p.to - p.from }, (_, k) => (
                  <div key={keys[p.from + k]} data-step={keys[p.from + k]} style={{ height: STEP_H }} />
                ))
              ),
            )}
          </div>
        </div>
      );
    }

    const host = win.document.getElementById("root")!;
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
    });

    await act(async () => {
      root.render(
        <div className="acpmux-scroll">
          {Array.from({ length: LIST_COUNT }, (_, i) => (
            <StepList key={i} listIdx={i} />
          ))}
        </div>,
      );
    });

    const scroller = host.querySelector<HTMLElement>(".acpmux-scroll")!;
    closestCalls = 0;
    rectReads = 0;
    reactCommits = 0;

    // 3 rapid scroll events inside a single frame schedule exactly 1 shared rAF callback
    // and perform 0 synchronous layout reads or commits inside the scroll event itself.
    await act(async () => {
      for (let e = 0; e < 3; e += 1) {
        scrollTopVal += 24;
        scroller.dispatchEvent(new win.Event("scroll"));
      }
    });
    expect(pendingRafCount()).toBe(1);
    expect(rectReads).toBe(0);
    expect(reactCommits).toBe(0);
    expect(closestCalls).toBe(0);

    await act(async () => flushRaf());
    // 72px scroll stays well inside the half-viewport overscan cushion: 0 React commits!
    expect(reactCommits).toBe(0);
    expect(closestCalls).toBe(0);

    // Run 120 frames (1s @ 120Hz) of continuous fling across all 4 lists.
    const frameTimesMs: number[] = [];
    for (let f = 0; f < 120; f += 1) {
      const t0 = performance.now();
      await act(async () => {
        for (let e = 0; e < 3; e += 1) {
          scrollTopVal += 24;
          scroller.dispatchEvent(new win.Event("scroll"));
        }
        flushRaf();
      });
      frameTimesMs.push(performance.now() - t0);
    }

    frameTimesMs.sort((a, b) => a - b);
    const p50 = frameTimesMs[Math.floor(frameTimesMs.length * 0.5)]!;
    expect(closestCalls).toBe(0);
    // Compressed from ~450+ commits across 120 frames down to < 30 commits via half-viewport cushion.
    expect(reactCommits).toBeGreaterThan(0);
    expect(reactCommits).toBeLessThan(35);
    expect(p50).toBeLessThan(8.33);
  });
});
