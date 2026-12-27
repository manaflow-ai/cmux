// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 34 120Hz frame-time regression tests covering shared ResizeObserver hub consolidation
// (useListView, editDiffLoadingModel, videoLengthFit, crownFit, trayGlide, summary/cardState,
// stickyScrollClip), trayGlide diffed child observation, uiPointer rAF-coalesced passive mousemove,
// and updatedCardDrag passive pointermove.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

let dom: JSDOM;
let win: JSDOM["window"];
let saved: Array<readonly [string, boolean, unknown]>;
let activeRoot: Root | undefined;

let nextFrameId = 1;
const queuedFrames = new Map<number, FrameRequestCallback>();

function flushFrames(): number {
  const batch = [...queuedFrames.entries()];
  queuedFrames.clear();
  for (const [, cb] of batch) cb(16);
  return batch.length;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  win = dom.window;
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [win.Range.prototype, win.Element.prototype] as unknown as Array<Record<string, unknown>>) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  const elProto = win.Element.prototype as unknown as Record<string, unknown>;
  elProto.scrollIntoView ??= () => {};
  elProto.getAnimations ??= () => [];

  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrameId++;
    queuedFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    queuedFrames.delete(id);
  };
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });

  const DefaultRO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  Object.defineProperty(win, "ResizeObserver", { configurable: true, value: DefaultRO });

  const domKeys = [
    "customElements",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "Text",
    "Event",
    "MouseEvent",
    "KeyboardEvent",
    "FocusEvent",
    "Range",
    "MutationObserver",
    "DOMRect",
  ] as const;
  const globals: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    ResizeObserver: DefaultRO,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  };
  for (const key of domKeys) {
    const val = (win as unknown as Record<string, unknown>)[key];
    if (val !== undefined) globals[key] = val;
  }
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
});

afterEach(() => {
  if (activeRoot) {
    act(() => activeRoot?.unmount());
    activeRoot = undefined;
  }
  queuedFrames.clear();
  win.document.body.innerHTML = "<div id=root></div>";
});

afterAll(async () => {
  dom.window.close();
  await teardownDom(saved, { scope });
});

function withResizeObserver<T>(ctor: unknown, fn: () => Promise<T>): Promise<T> {
  const prevWin = (win as unknown as Record<string, unknown>).ResizeObserver;
  const prevGlobal = scope.ResizeObserver;
  Object.defineProperty(win, "ResizeObserver", { configurable: true, value: ctor });
  scope.ResizeObserver = ctor;
  return fn().finally(() => {
    Object.defineProperty(win, "ResizeObserver", { configurable: true, value: prevWin });
    scope.ResizeObserver = prevGlobal;
  });
}

describe("Wave 34 120Hz perf regressions", () => {
  test("useListView, editDiffLoadingModel, videoLengthFit, crownFit, summary/cardState, and stickyScrollClip share 1 ResizeObserver hub and release all targets", async () => {
    let roConstructions = 0;
    const CountingRO = class {
      constructor() {
        roConstructions += 1;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    };

    await withResizeObserver(CountingRO, async () => {
      const { useListBox, useListDock, useClearTop } = await import("../src/agent-session/acpmux/list/useListView");
      const { useDiffPainted } = await import("../src/agent-session/acpmux/conversation/editDiffLoadingModel");
      const { useVideoLengthFit } = await import("../src/agent-session/acpmux/composer/videoLengthFit");
      const { useCrownFit } = await import("../src/agent-session/acpmux/subagents/crownFit");
      const { useSummaryColumn } = await import("../src/agent-session/acpmux/summary/cardState");
      const { installStickyScrollClip } = await import("../src/pages/editor/stickyScrollClip");
      const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");

      // Imperative Monaco sticky-scroll helper
      const editorHost = win.document.createElement("div");
      editorHost.className = "monaco-editor";
      const overlay = win.document.createElement("div");
      overlay.className = "overlayWidgets";
      const sticky = win.document.createElement("div");
      sticky.className = "sticky-widget";
      overlay.append(sticky);
      editorHost.append(overlay);
      win.document.body.append(editorHost);
      const stopSticky = installStickyScrollClip(editorHost);

      function Harness() {
        const scrollerRef = useRef<HTMLDivElement | null>(null);
        const diffRef = useRef<HTMLDivElement | null>(null);
        const tileRef = useRef<HTMLDivElement | null>(null);
        const [shellEl, setShellEl] = useState<HTMLDivElement | null>(null);
        const [dockEl, setDockEl] = useState<HTMLDivElement | null>(null);
        const [crownEl, setCrownEl] = useState<HTMLDivElement | null>(null);
        useListBox(scrollerRef);
        useListDock(dockEl, scrollerRef, "chat-1");
        useClearTop(scrollerRef, true, 8);
        useDiffPainted(diffRef);
        useVideoLengthFit(tileRef, "0:12");
        useCrownFit(crownEl);
        useSummaryColumn(shellEl, false);
        return (
          <div className="acpmux-shell" ref={setShellEl}>
            <div className="acpmux-header" />
            <div ref={scrollerRef}>
              <div ref={diffRef}>{createElement("diffs-container")}</div>
              <div ref={tileRef} />
            </div>
            <div ref={setDockEl} />
            <div ref={setCrownEl} />
          </div>
        );
      }

      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      act(() => activeRoot!.render(<Harness />));

      // All 9 observer sites across chat, composer, subagents, summary, and editor share 1 native ResizeObserver.
      expect(roConstructions).toBe(1);
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBeGreaterThan(0);

      stopSticky();
      editorHost.remove();
      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      flushFrames();
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(0);
    });
  });

  test("useGlide shares 1 ResizeObserver hub and diffs child observations across re-renders instead of disconnecting/re-observing", async () => {
    let roConstructions = 0;
    const observedCalls: Element[] = [];
    const unobservedCalls: Element[] = [];
    const CountingRO = class {
      constructor() {
        roConstructions += 1;
      }
      observe(el: Element) {
        observedCalls.push(el);
      }
      unobserve(el: Element) {
        unobservedCalls.push(el);
      }
      disconnect() {}
    };

    await withResizeObserver(CountingRO, async () => {
      const { useGlide } = await import("../src/agent-session/acpmux/subagents/trayGlide");
      const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");

      function Row({ items, tick }: { items: string[]; tick: number }) {
        const ref = useRef<HTMLDivElement | null>(null);
        useGlide(ref, ".part");
        return (
          <div ref={ref} data-tick={tick}>
            {items.map((id) => (
              <span key={id} className="part" data-id={id}>
                {id}
              </span>
            ))}
          </div>
        );
      }

      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      act(() => activeRoot!.render(<Row items={["a", "b"]} tick={0} />));

      expect(roConstructions).toBe(1);
      expect(observedCalls.length).toBe(2);

      // Re-rendering with unchanged children calls observe/unobserve 0 times (previously disconnected & re-observed all).
      observedCalls.length = 0;
      unobservedCalls.length = 0;
      act(() => activeRoot!.render(<Row items={["a", "b"]} tick={1} />));
      expect(observedCalls.length).toBe(0);
      expect(unobservedCalls.length).toBe(0);

      // Adding 1 child and removing 1 child observes only the added child and unobserves only the removed child.
      const removed = host.querySelector('[data-id="a"]')!;
      act(() => activeRoot!.render(<Row items={["b", "c"]} tick={2} />));
      const added = host.querySelector('[data-id="c"]')!;
      expect(observedCalls).toEqual([added]);
      expect(unobservedCalls).toEqual([removed]);

      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(0);
    });
  });

  test("installUiPointer registers passive capture mousemove, rAF-coalesces 15 moves into 1 hit-test, and cancels on stop", async () => {
    const added: Array<{ type: string; options: unknown }> = [];
    const origAdd = win.document.addEventListener.bind(win.document);
    win.document.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      options?: unknown,
    ) => {
      added.push({ type, options });
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.document.addEventListener;

    const target = win.document.createElement("button");
    target.textContent = "Inspect me";
    win.document.body.append(target);

    let hitTests = 0;
    let lastPoint = { x: -1, y: -1 };
    const prevElementFromPoint = (win.document as unknown as Record<string, unknown>).elementFromPoint;
    (win.document as unknown as Record<string, unknown>).elementFromPoint = (x: number, y: number) => {
      hitTests += 1;
      lastPoint = { x, y };
      return target;
    };

    try {
      const { installUiPointer } = await import("../src/agent-session/acpmux/uiPointer/picker");
      const picker = installUiPointer(win.document, { post: () => {} });
      picker.start();

      const mmReg = added.find((e) => e.type === "mousemove");
      expect(mmReg?.options).toEqual({ capture: true, passive: true });

      // 15 rapid mousemove events within 1 frame perform 0 sync hit-tests and coalesce into 1 rAF hit-test
      // at the latest coordinates.
      for (let i = 1; i <= 15; i++) {
        win.document.dispatchEvent(new win.MouseEvent("mousemove", { clientX: i * 10, clientY: i * 5 }));
      }
      expect(hitTests).toBe(0);
      expect(queuedFrames.size).toBe(1);

      flushFrames();
      expect(hitTests).toBe(1);
      expect(lastPoint).toEqual({ x: 150, y: 75 });

      // Two deliberate moves B -> C in a single frame after inspectMenuTarget preserve B as grace origin
      // and break the hold instead of keeping the held element.
      const other = win.document.createElement("span");
      other.textContent = "Other";
      win.document.body.append(other);
      let time = 1000;
      const heldPicker = installUiPointer(win.document, { post: () => {}, now: () => time });
      let hitTarget: Element = target;
      (win.document as unknown as Record<string, unknown>).elementFromPoint = (x: number, y: number) => {
        hitTests += 1;
        lastPoint = { x, y };
        return hitTarget;
      };
      heldPicker.inspectMenuTarget(10, 10);
      expect(heldPicker.current()).toBe(target);
      hitTarget = other;
      // Move B establishes the grace origin synchronously; move C 200px away in the same frame keeps B
      // as origin so a click at C after the 500ms grace window picks `other` instead of the held `target`.
      win.document.dispatchEvent(new win.MouseEvent("mousemove", { clientX: 20, clientY: 20 }));
      win.document.dispatchEvent(new win.MouseEvent("mousemove", { clientX: 220, clientY: 20 }));
      flushFrames();
      expect(heldPicker.current() === target).toBe(true);
      time += 600;
      heldPicker.pick(220, 20);
      expect(heldPicker.current() === other).toBe(true);
      heldPicker.stop();
      other.remove();

      // Calling stop() with a pending move frame cancels the rAF cleanly.
      const hitsBeforeStop = hitTests;
      win.document.dispatchEvent(new win.MouseEvent("mousemove", { clientX: 200, clientY: 100 }));
      expect(queuedFrames.size).toBe(1);
      picker.stop();
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(hitTests).toBe(hitsBeforeStop);
    } finally {
      win.document.addEventListener = origAdd;
      (win.document as unknown as Record<string, unknown>).elementFromPoint = prevElementFromPoint;
    }
  });

  test("updatedCardDrag pressCard registers pointermove as passive", async () => {
    const added: Array<{ type: string; options: unknown }> = [];
    const origAdd = win.addEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      added.push({ type, options });
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;

    try {
      const { pressCard } = await import("../src/pages/changelog/updatedCardDrag");
      const card = win.document.createElement("div");
      win.document.body.append(card);
      const fakeEvent = {
        button: 0,
        pointerId: 1,
        clientX: 10,
        clientY: 10,
        screenX: 10,
        screenY: 10,
        timeStamp: 100,
        target: card,
        currentTarget: card,
      } as unknown as PointerEvent;

      pressCard(
        card,
        fakeEvent,
        {
          place: () => ({ row: "bottom", top: 0, bottom: 200, left: 0, right: 200 }),
          move: () => {},
          drop: () => {},
          close: () => {},
        } as never,
        { slop: 4, flickSpeed: 0.5, rubber: 0.25 } as never,
        () => {},
      );

      const pmReg = added.find((e) => e.type === "pointermove");
      expect(pmReg?.options).toEqual({ passive: true });
      win.dispatchEvent(new win.Event("blur"));
    } finally {
      win.addEventListener = origAdd;
    }
  });
});
