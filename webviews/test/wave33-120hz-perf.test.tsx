// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 33 120Hz frame-time regression tests covering shared ResizeObserver consolidation
// (sideways, stackEdge, composerRowFit, composerTextCenter, tabRow, chatCut, underSessionInfo,
// treeTitles) and rAF-coalesced + write-deduped scroll handlers (sideways, RunScroll, OutlineRail,
// TerminalHistoryPage).
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef, useState } from "react";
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
  delete scope.cmuxExperiments;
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

describe("Wave 33 120Hz perf regressions", () => {
  test("watchSideways shares 1 ResizeObserver across 5 blocks, rAF-coalesces 15 scroll events, and cancels on stop", async () => {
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
      const { watchSideways, MORE_RIGHT } = await import("../src/agent-session/acpmux/conversation/sideways");
      const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");

      const stops: Array<() => void> = [];
      const boxes: HTMLElement[] = [];
      let scrollLeft = 0;
      let widthReads = 0;

      for (let i = 0; i < 5; i++) {
        const box = win.document.createElement("pre");
        Object.defineProperty(box, "clientWidth", { configurable: true, get: () => 300 });
        Object.defineProperty(box, "scrollWidth", {
          configurable: true,
          get: () => {
            if (i === 0) widthReads += 1;
            return 900;
          },
        });
        Object.defineProperty(box, "scrollLeft", {
          configurable: true,
          get: () => (i === 0 ? scrollLeft : 0),
          set: (v: number) => {
            if (i === 0) scrollLeft = v;
          },
        });
        win.document.body.append(box);
        boxes.push(box);
        stops.push(watchSideways(box));
      }

      // 5 watched blocks share 1 native ResizeObserver (down from 5).
      expect(roConstructions).toBe(1);
      expect(boxes[0]!.hasAttribute(MORE_RIGHT)).toBe(true);

      // 15 rapid scroll events in 1 frame perform 0 sync reads and coalesce into 1 rAF read.
      const beforeReads = widthReads;
      scrollLeft = 600;
      for (let i = 0; i < 15; i++) {
        boxes[0]!.dispatchEvent(new win.Event("scroll"));
      }
      expect(widthReads).toBe(beforeReads);
      expect(queuedFrames.size).toBe(1);

      flushFrames();
      expect(widthReads).toBe(beforeReads + 1);
      expect(boxes[0]!.hasAttribute(MORE_RIGHT)).toBe(false);

      // Stopping with a pending scroll rAF cancels it cleanly and releases all hub targets.
      boxes[0]!.dispatchEvent(new win.Event("scroll"));
      expect(queuedFrames.size).toBe(1);
      for (const stop of stops) stop();
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(widthReads).toBe(beforeReads + 1);
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(0);
    });
  });

  test("installStackEdge shares 1 ResizeObserver across 3 stacks and diffs child mutations without re-observing existing children", async () => {
    let roConstructions = 0;
    const observedEvents: Element[] = [];
    const CountingRO = class {
      constructor() {
        roConstructions += 1;
      }
      observe(el: Element) {
        observedEvents.push(el);
      }
      unobserve() {}
      disconnect() {}
    };

    await withResizeObserver(CountingRO, async () => {
      const { installStackEdge } = await import("../src/agent-session/acpmux/conversation/stackEdge");
      const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");

      const stacks: HTMLElement[] = [];
      const stops: Array<() => void> = [];
      for (let i = 0; i < 3; i++) {
        const stack = win.document.createElement("div");
        const child = win.document.createElement("div");
        child.className = "cv-edit-diff";
        stack.append(child);
        win.document.body.append(stack);
        stacks.push(stack);
        stops.push(installStackEdge(stack));
      }

      // 3 stacks share 1 native ResizeObserver (down from 3).
      expect(roConstructions).toBe(1);
      flushFrames();

      // Appending a new child observes only the new child without re-observing existing children.
      observedEvents.length = 0;
      const added = win.document.createElement("div");
      added.className = "cv-edit-diff";
      stacks[0]!.append(added);
      await Promise.resolve();
      expect(observedEvents).toEqual([added]);

      for (const stop of stops) stop();
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(0);
    });
  });

  test("composer, tabRow, session-info, and treeTitles share 1 per-window ResizeObserver hub and release all targets", async () => {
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
      const { useRowFit, useRowWrap } = await import("../src/agent-session/acpmux/composerRowFit");
      const { followTextCenter } = await import("../src/agent-session/acpmux/composerTextCenter");
      const { useTabRowTools } = await import("../src/agent-session/acpmux/header/tabRow");
      const { useChatCut } = await import("../src/agent-session/acpmux/session-info/chatCut");
      const { useUnderSessionInfo, useUnderSessionInfoRoom } =
        await import("../src/agent-session/acpmux/session-info/underSessionInfo");
      const { attachTreeTitles } = await import("../src/agent-session/acpmux/changes/treeTitles");
      const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");

      // 1. Imperative helpers: composerTextCenter + attachTreeTitles
      const compBox = win.document.createElement("div");
      compBox.className = "acpmux-composer-box";
      const field = win.document.createElement("div");
      compBox.append(field);
      win.document.body.append(compBox);
      const stopTextCenter = followTextCenter(field);

      const treeHost = win.document.createElement("div");
      treeHost.attachShadow({ mode: "open" });
      win.document.body.append(treeHost);
      const stopTreeTitles = attachTreeTitles(treeHost, { fadeWidth: 16 });

      // 2. React hooks: useRowFit, useRowWrap, useTabRowTools, useChatCut, useUnderSessionInfo, useUnderSessionInfoRoom
      function Harness() {
        const barRef = useRef<HTMLDivElement | null>(null);
        const hostRef = useRef<HTMLDivElement | null>(null);
        const frameRef = useRef<HTMLDivElement | null>(null);
        const [shellEl, setShellEl] = useState<HTMLDivElement | null>(null);
        const [cardEl, setCardEl] = useState<HTMLDivElement | null>(null);
        const toolsRef = useTabRowTools({ height: 32, trailingInset: 0 }, () => {});
        useRowFit(barRef, "bottom");
        useRowWrap(
          barRef,
          () => hostRef.current,
          () => 400,
        );
        useChatCut(frameRef, true, "float");
        useUnderSessionInfo(shellEl, true, false, 8);
        useUnderSessionInfoRoom(cardEl);
        return (
          <div
            className="acpmux-shell"
            ref={(el) => {
              hostRef.current = el;
              setShellEl(el);
            }}
          >
            <div className="acpmux-tab-row">
              <div ref={toolsRef} />
            </div>
            <div ref={barRef} />
            <div ref={frameRef}>
              <div className="acpmux-session-info" />
            </div>
            <div ref={setCardEl} />
          </div>
        );
      }

      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      act(() => activeRoot!.render(<Harness />));

      // All 8 observer sites share exactly 1 native ResizeObserver (down from 8).
      expect(roConstructions).toBe(1);
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBeGreaterThan(0);

      // useBesideStack shares the same ResizeObserver hub and unobserves removed ask parts.
      const { useBesideStack } = await import("../src/agent-session/acpmux/conversation/useBesideStack");
      function BesideHarness() {
        const [dockEl, setDockEl] = useState<HTMLDivElement | null>(null);
        const scrollerRef = useRef<HTMLDivElement | null>(null);
        useBesideStack(dockEl, scrollerRef, "ghost");
        return (
          <div>
            <div ref={scrollerRef} />
            <div ref={setDockEl}>
              <div className="acpmux-composer-box" />
              <div className="acpmux-asks-stack">
                <div className="ask-part-a" />
              </div>
            </div>
          </div>
        );
      }
      const besideHost = win.document.createElement("div");
      win.document.body.append(besideHost);
      const besideRoot = createRoot(besideHost);
      act(() => besideRoot.render(<BesideHarness />));
      expect(roConstructions).toBe(1);
      const countWithAsk = sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver);
      const askPart = besideHost.querySelector(".ask-part-a")!;
      askPart.remove();
      await Promise.resolve();
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(countWithAsk - 1);
      act(() => besideRoot.unmount());
      besideHost.remove();

      // Cleanup releases every target from the shared hub.
      stopTextCenter?.();
      stopTreeTitles();
      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      flushFrames();
      expect(sharedResizeObserverTargetCount(CountingRO as unknown as typeof ResizeObserver)).toBe(0);
    });
  });

  test("RunScroll defers fade writes to 1 rAF, keeps follow decision across growth before frame flush, and cancels on unmount", async () => {
    let roCallback: ResizeObserverCallback | undefined;
    const observedTargets = new Set<Element>();
    const TriggerableRO = class {
      constructor(cb: ResizeObserverCallback) {
        roCallback = cb;
      }
      observe(el: Element) {
        observedTargets.add(el);
      }
      unobserve(el: Element) {
        observedTargets.delete(el);
      }
      disconnect() {
        observedTargets.clear();
      }
    };

    await withResizeObserver(TriggerableRO, async () => {
      const { RunScroll } = await import("../src/agent-session/acpmux/conversation/RunScroll");
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      act(() =>
        activeRoot!.render(
          <RunScroll running>
            <p>calls</p>
          </RunScroll>,
        ),
      );

      const box = host.querySelector<HTMLElement>(".cv-run-scroll")!;
      const inner = box.firstElementChild as HTMLElement;
      let scrollHeight = 500;
      let scrollTop = 100;
      Object.defineProperty(box, "clientHeight", { configurable: true, value: 220 });
      Object.defineProperty(box, "scrollHeight", {
        configurable: true,
        get: () => scrollHeight,
      });
      Object.defineProperty(box, "scrollTop", {
        configurable: true,
        get: () => scrollTop,
        set: (v: number) => {
          scrollTop = v;
        },
      });

      const origToggle = box.toggleAttribute.bind(box);
      let toggleCalls = 0;
      box.toggleAttribute = (name: string, force?: boolean) => {
        toggleCalls += 1;
        return origToggle(name, force);
      };

      // 12 rapid scroll events in 1 frame perform 0 sync DOM writes and coalesce into 1 rAF write.
      for (let i = 0; i < 12; i++) {
        box.dispatchEvent(new win.Event("scroll"));
      }
      expect(toggleCalls).toBe(0);
      expect(queuedFrames.size).toBe(1);

      flushFrames();
      expect(toggleCalls).toBe(2);
      expect([box.hasAttribute("data-fade-top"), box.hasAttribute("data-fade-bottom")]).toEqual([true, true]);

      // Scrolling within the same fade state (100 -> 140) performs 0 redundant DOM toggleAttribute writes.
      scrollTop = 140;
      box.dispatchEvent(new win.Event("scroll"));
      flushFrames();
      expect(toggleCalls).toBe(2);

      // Reader scrolls to the bottom (atEnd becomes true on scroll), then content grows BEFORE the queued
      // frame flushes: flushing the frame must NOT reset atEnd, so the subsequent resize follows new output.
      scrollTop = 280;
      box.dispatchEvent(new win.Event("scroll"));
      expect(queuedFrames.size).toBe(1);
      scrollHeight = 640;
      flushFrames();
      roCallback?.([{ target: inner } as unknown as ResizeObserverEntry], {} as ResizeObserver);
      expect(scrollTop).toBe(640);
      expect([box.hasAttribute("data-fade-top"), box.hasAttribute("data-fade-bottom")]).toEqual([true, false]);

      // Unmounting with a pending scroll rAF cancels it cleanly.
      scrollTop = 100;
      box.dispatchEvent(new win.Event("scroll"));
      expect(queuedFrames.size).toBe(1);
      const togglesBeforeUnmount = toggleCalls;
      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(toggleCalls).toBe(togglesBeforeUnmount);
    });
  });

  test("OutlineRail rAF-coalesces 12 scroll events, skips no-op edge mutations, and cancels on unmount", async () => {
    const { Outline } = await import("../src/pages/markdown/outline");
    const { OutlineRail } = await import("../src/pages/markdown/OutlineRail");

    const scroller = win.document.createElement("main");
    win.document.body.append(scroller);
    const outline = new Outline({
      element: () => null,
      scroller: () => scroller,
      go: () => {},
    });
    outline.setHeadings([
      { text: "One", level: 1, pos: 0, slug: "one" },
      { text: "Two", level: 2, pos: 100, slug: "two" },
      { text: "Three", level: 2, pos: 200, slug: "three" },
    ]);

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() => activeRoot!.render(<OutlineRail outline={outline} strings={{ t: (k: string) => k } as never} />));

    const list = host.querySelector<HTMLElement>(".md-outline-list")!;
    expect(list).toBeTruthy();

    let scrollReads = 0;
    let scrollTop = 50;
    Object.defineProperty(list, "clientHeight", { configurable: true, value: 100 });
    Object.defineProperty(list, "scrollHeight", {
      configurable: true,
      get() {
        scrollReads += 1;
        return 400;
      },
    });
    Object.defineProperty(list, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (v: number) => {
        scrollTop = v;
      },
    });

    const origToggle = list.toggleAttribute.bind(list);
    let toggleCalls = 0;
    list.toggleAttribute = (name: string, force?: boolean) => {
      toggleCalls += 1;
      return origToggle(name, force);
    };

    // 12 rapid scroll events -> 0 sync reads -> 1 rAF read.
    for (let i = 0; i < 12; i++) {
      list.dispatchEvent(new win.Event("scroll"));
    }
    expect(scrollReads).toBe(0);
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);

    flushFrames();
    expect(scrollReads).toBe(1);
    expect([list.hasAttribute("data-more-above"), list.hasAttribute("data-more-below")]).toEqual([true, true]);
    const togglesAfterFirst = toggleCalls;

    // Scrolling within middle performs 0 redundant attribute writes.
    scrollTop = 80;
    list.dispatchEvent(new win.Event("scroll"));
    flushFrames();
    expect(toggleCalls).toBe(togglesAfterFirst);

    // Unmounting with a pending scroll frame cancels it cleanly (even after list.current becomes null).
    list.dispatchEvent(new win.Event("scroll"));
    expect(queuedFrames.size).toBe(1);
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    expect(queuedFrames.size).toBe(0);
    flushFrames();
    expect(scrollReads).toBe(2);
  });

  test("TerminalHistoryPage skips onScroll work when before is null, rAF-coalesces scroll bursts, and cancels on unmount", async () => {
    const { TerminalHistoryPage } = await import("../src/pages/terminal-history/TerminalHistoryPage");

    let loadOlderCalls = 0;
    let before: number | null = null;
    const listeners = new Set<() => void>();
    let snapshot: {
      title: string;
      turns: never[];
      before: number | null;
      loading: boolean;
      loadingOlder: boolean;
      query: string;
      hits: never[];
      searchBefore: null;
      searchComplete: boolean;
      searching: boolean;
      hasNewer: boolean;
    } = {
      title: "History",
      turns: [],
      before,
      loading: false,
      loadingOlder: false,
      query: "",
      hits: [],
      searchBefore: null,
      searchComplete: true,
      searching: false,
      hasNewer: false,
    };
    const fakeStore = {
      subscribe: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
      getSnapshot: () => snapshot,
      loadOlder: async () => {
        loadOlderCalls += 1;
      },
      jumpToHit: async () => false,
    };

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() =>
      activeRoot!.render(<TerminalHistoryPage store={fakeStore as never} strings={{ t: (k: string) => k } as never} />),
    );

    const scroller = host.querySelector<HTMLElement>(".terminal-history-scroll")!;
    let scrollTopReads = 0;
    Object.defineProperty(scroller, "scrollTop", {
      configurable: true,
      get() {
        scrollTopReads += 1;
        return 100;
      },
      set() {},
    });

    // When before === null, 15 scroll events read scrollTop 0 times and schedule 0 rAFs.
    for (let i = 0; i < 15; i++) {
      scroller.dispatchEvent(new win.Event("scroll"));
    }
    expect(scrollTopReads).toBe(0);
    expect(queuedFrames.size).toBe(0);

    // When before !== null, 12 rapid scroll events coalesce into 1 rAF read and 1 loadOlder() call.
    before = 50;
    snapshot = { ...snapshot, before };
    act(() => {
      for (const fn of listeners) fn();
    });

    for (let i = 0; i < 12; i++) {
      scroller.dispatchEvent(new win.Event("scroll"));
    }
    expect(scrollTopReads).toBe(0);
    expect(queuedFrames.size).toBe(1);

    flushFrames();
    expect(scrollTopReads).toBe(1);
    expect(loadOlderCalls).toBe(1);

    // Unmounting with a pending scroll check cancels the rAF cleanly.
    scroller.dispatchEvent(new win.Event("scroll"));
    expect(queuedFrames.size).toBe(1);
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    expect(queuedFrames.size).toBe(0);
    flushFrames();
    expect(loadOlderCalls).toBe(1);
  });
});
