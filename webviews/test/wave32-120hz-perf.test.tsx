// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 32 120Hz frame-time regression tests covering Listbox/DrillList segment-gated rAF scroll,
// lineWindow/moreBelow rAF coalescing & shared ResizeObserver, composerScrollLane shared RO &
// mutation rAF batching, FileSidebar rAF-coalesced resize drag, and passive pointermove/mousemove
// listeners in pressRelease, rangeRelease, and focusModality.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, Profiler } from "react";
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

function drainFrames(maxPasses = 5): number {
  let total = 0;
  for (let i = 0; i < maxPasses && queuedFrames.size > 0; i++) {
    total += flushFrames();
  }
  return total;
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
  elProto.setPointerCapture ??= () => {};
  elProto.releasePointerCapture ??= () => {};
  elProto.hasPointerCapture ??= () => true;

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

describe("Wave 32 120Hz perf regressions", () => {
  test("Listbox gates scroll state updates on mounted segment changes, rAF-coalesces bursts, and cancels pending rAF on unmount", async () => {
    const { Listbox } = await import("../src/ui/Listbox");
    const items = Array.from({ length: 200 }, (_, i) => ({ id: `item-${i}`, label: `Item ${i}` }));
    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);

    let commits = 0;
    const renderTree = () =>
      createElement(
        Profiler,
        {
          id: "listbox",
          onRender: () => {
            commits += 1;
          },
        },
        <Listbox
          items={items}
          getKey={(item) => item.id}
          textValue={(item) => item.label}
          label="Items"
          onOpen={() => {}}
          renderItem={(item) => <span>{item.label}</span>}
        />,
      );

    act(() => activeRoot!.render(renderTree()));
    const list = host.querySelector<HTMLElement>('[role="listbox"]')!;
    let scrollTop = 0;
    Object.defineProperty(list, "clientHeight", { configurable: true, value: 200 });
    Object.defineProperty(list, "scrollHeight", { configurable: true, value: 6400 });
    Object.defineProperty(list, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (v: number) => {
        scrollTop = v;
      },
    });
    // Trigger initial viewport size capture (0 -> 200px) via scroll + flush.
    act(() => {
      list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
      drainFrames();
    });

    const baselineCommits = commits;

    // 10 sub-row scroll events (1..10px) within one frame coalesce into 1 rAF and trigger 0 React commits
    // because the mounted segment `[start, end, before]` is unchanged.
    for (let px = 1; px <= 10; px++) {
      scrollTop = px;
      list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
    }
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);
    act(() => {
      drainFrames();
    });
    expect(commits).toBe(baselineCommits);

    // 8 more separate frames of 1px scrolling inside the same row pitch -> still 0 React commits.
    for (let px = 11; px <= 18; px++) {
      scrollTop = px;
      list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
      act(() => {
        drainFrames();
      });
    }
    expect(commits).toBe(baselineCommits);

    // Scrolling far enough to shift the mounted window triggers exactly 1 React commit.
    scrollTop = 900;
    list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
    act(() => {
      drainFrames();
    });
    expect(commits).toBe(baselineCommits + 1);

    // Unmounting with a pending scroll rAF cancels it cleanly.
    scrollTop = 1800;
    list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    const commitsAfterUnmount = commits;
    act(() => {
      drainFrames();
    });
    expect(commits).toBe(commitsAfterUnmount);
  });

  test("DrillList gates scroll state updates on section segment changes, rAF-coalesces bursts, and cancels on unmount", async () => {
    const { DrillList } = await import("../src/ui/DrillList");
    const sections = [
      { id: "a", label: "First", items: Array.from({ length: 120 }, (_, i) => ({ id: `a-${i}`, label: `A ${i}` })) },
      { id: "b", label: "Second", items: Array.from({ length: 120 }, (_, i) => ({ id: `b-${i}`, label: `B ${i}` })) },
    ];
    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);

    let commits = 0;
    act(() =>
      activeRoot!.render(
        createElement(
          Profiler,
          {
            id: "drill",
            onRender: () => {
              commits += 1;
            },
          },
          <DrillList
            sections={sections}
            getKey={(item) => item.id}
            query=""
            onQueryChange={() => {}}
            label="Search"
            placeholder="Search"
            listLabel="Folders"
            highlight={0}
            onHighlight={() => {}}
            onActivate={() => {}}
            onChoose={() => {}}
            onEnter={() => {}}
            onUp={() => {}}
            onCancel={() => {}}
            renderItem={(item) => <span>{item.label}</span>}
          />,
        ),
      ),
    );

    const list = host.querySelector<HTMLElement>('[role="listbox"]')!;
    let scrollTop = 0;
    Object.defineProperty(list, "clientHeight", { configurable: true, value: 200 });
    Object.defineProperty(list, "scrollHeight", { configurable: true, value: 8000 });
    Object.defineProperty(list, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (v: number) => {
        scrollTop = v;
      },
    });
    act(() => {
      list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
      drainFrames();
    });

    const baselineCommits = commits;

    // 15 pixel-level scrolls within the same mounted segment window trigger 0 React commits.
    for (let px = 1; px <= 15; px++) {
      scrollTop = px;
      list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
      act(() => {
        drainFrames();
      });
    }
    expect(commits).toBe(baselineCommits);

    // Jumping into a new segment range triggers a commit and updates mounted rows.
    scrollTop = 1200;
    list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
    act(() => {
      drainFrames();
    });
    expect(commits).toBe(baselineCommits + 1);

    // Unmounting with a pending scroll rAF cancels it cleanly.
    scrollTop = 2400;
    list.dispatchEvent(new win.Event("scroll", { bubbles: true }));
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    const commitsAfterUnmount = commits;
    act(() => {
      drainFrames();
    });
    expect(commits).toBe(commitsAfterUnmount);
  });

  test("lineWindow rAF-coalesces scroll measurements and shares one ResizeObserver across sibling blocks", async () => {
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
      const { useRef } = await import("react");
      const { useLineWindow } = await import("../src/agent-session/acpmux/conversation/lineWindow");
      function WindowedBox({ id }: { id: string }) {
        const ref = useRef<HTMLDivElement | null>(null);
        const w = useLineWindow(ref, 400, true, id);
        return createElement(
          "div",
          { ref, "data-window-box": id },
          createElement("div", { ref: w.top }),
          createElement("div", { "data-line": w.from }, "line"),
          createElement("div", { ref: w.bottom }),
        );
      }

      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);

      act(() =>
        activeRoot!.render(
          createElement(
            "div",
            null,
            createElement(WindowedBox, { id: "b1" }),
            createElement(WindowedBox, { id: "b2" }),
            createElement(WindowedBox, { id: "b3" }),
          ),
        ),
      );

      // All 3 sibling windowed blocks share 1 ResizeObserver hub (down from 3).
      expect(roConstructions).toBe(1);

      const scroller = host.querySelector<HTMLElement>("[data-window-box=b1]")!;
      expect(scroller).toBeTruthy();
      act(() => {
        drainFrames();
      });

      let rectReads = 0;
      scroller.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          left: 0,
          top: 0,
          right: 400,
          bottom: 144,
          width: 400,
          height: 144,
          x: 0,
          y: 0,
          toJSON() {},
        } as DOMRect;
      };

      // 15 rapid scroll events in one frame perform 0 sync rect reads and coalesce into 1 rAF read.
      for (let i = 0; i < 15; i++) {
        scroller.dispatchEvent(new win.Event("scroll"));
      }
      expect(rectReads).toBe(0);
      expect(queuedFrames.size).toBe(1);

      act(() => {
        flushFrames();
      });
      expect(rectReads).toBe(1);

      // Unmounting with a pending scroll frame cancels it so no post-unmount rect read runs.
      scroller.dispatchEvent(new win.Event("scroll"));
      expect(queuedFrames.size).toBe(1);
      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(rectReads).toBe(1);
    });
  });

  test("useMoreBelow rAF-coalesces 12 scroll events into 1 overflow check and cancels on unmount", async () => {
    const { useMoreBelow } = await import("../src/agent-session/acpmux/conversation/moreBelow");
    function Card() {
      const ref = useMoreBelow<HTMLDivElement>("text");
      return createElement("div", { ref, "data-card": "1" }, createElement("div"));
    }
    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    await act(async () => {
      activeRoot!.render(createElement(Card));
      await Promise.resolve();
    });

    const card = host.querySelector<HTMLElement>("[data-card='1']")!;
    let scrollReads = 0;
    Object.defineProperty(card, "clientHeight", { configurable: true, value: 100 });
    Object.defineProperty(card, "scrollHeight", {
      configurable: true,
      get() {
        scrollReads += 1;
        return 400;
      },
    });
    Object.defineProperty(card, "scrollTop", { configurable: true, value: 50 });

    const before = scrollReads;
    for (let i = 0; i < 12; i++) {
      card.dispatchEvent(new win.Event("scroll"));
    }
    expect(scrollReads).toBe(before);
    expect(queuedFrames.size).toBe(1);

    flushFrames();
    expect(scrollReads).toBe(before + 1);

    // Unmounting with a pending scroll frame cancels it so no post-unmount read happens.
    card.dispatchEvent(new win.Event("scroll"));
    expect(queuedFrames.size).toBe(1);
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    expect(queuedFrames.size).toBe(0);
    flushFrames();
    expect(scrollReads).toBe(before + 1);
  });

  test("composerScrollLane followActionsWidth shares one ResizeObserver and rAF-coalesces mutation bursts", async () => {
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
      const { followActionsWidth } = await import("../src/agent-session/acpmux/composerScrollLane");
      const stops: Array<() => void> = [];
      const boxes: HTMLElement[] = [];
      let actionsWidth = 80;
      let actionsRectReads = 0;

      for (let i = 0; i < 3; i++) {
        const box = win.document.createElement("div");
        box.className = "acpmux-composer-box";
        const field = win.document.createElement("div");
        const chrome = win.document.createElement("div");
        chrome.className = "acpmux-chrome-area";
        const actions = win.document.createElement("div");
        actions.className = "acpmux-composer-actions";
        actions.getBoundingClientRect = () => {
          actionsRectReads += 1;
          return {
            left: 0,
            top: 0,
            right: actionsWidth,
            bottom: 32,
            width: actionsWidth,
            height: 32,
            x: 0,
            y: 0,
            toJSON() {},
          } as DOMRect;
        };
        chrome.append(actions);
        box.append(field, chrome);
        win.document.body.append(box);
        const stop = followActionsWidth(field);
        expect(stop).toBeDefined();
        stops.push(stop!);
        boxes.push(box);
      }

      // 3 composer fields share 1 native ResizeObserver.
      expect(roConstructions).toBe(1);
      expect(boxes[0]!.style.getPropertyValue("--acpmux-actions-width")).toBe("80px");

      // Drain initial style-attribute MutationObserver callbacks from setup.
      await Promise.resolve();
      drainFrames();

      // Burst of 10 style mutations on box[0] coalesces into 1 rAF measurement.
      const beforeReads = actionsRectReads;
      actionsWidth = 112;
      for (let i = 0; i < 10; i++) {
        boxes[0]!.style.setProperty("--unrelated-var", String(i));
      }
      // Flush MutationObserver microtasks.
      await Promise.resolve();
      expect(actionsRectReads).toBe(beforeReads);
      expect(queuedFrames.size).toBe(1);

      flushFrames();
      expect(actionsRectReads).toBe(beforeReads + 1);
      expect(boxes[0]!.style.getPropertyValue("--acpmux-actions-width")).toBe("112px");

      // Calling stop() cancels any pending mutation rAF cleanly.
      await Promise.resolve();
      drainFrames();
      const readsBeforeStop = actionsRectReads;
      boxes[0]!.style.setProperty("--unrelated-var", "pending");
      await Promise.resolve();
      expect(queuedFrames.size).toBe(1);
      for (const stop of stops) stop();
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(actionsRectReads).toBe(readsBeforeStop);
    });
  });

  test("FileSidebar startResize uses passive pointermove, rAF-coalesces & dedupes width updates, flushes on pointerup, and cancels on unmount", async () => {
    const added: Array<{ type: string; options: unknown }> = [];
    const origAdd = win.addEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      added.push({ type, options });
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;

    try {
      const { FileSidebar } = await import("../src/pages/files/FileSidebar");
      const widths: number[] = [];
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);

      act(() =>
        activeRoot!.render(
          createElement(FileSidebar, {
            root: { folder: "/tmp/repo", name: "repo", remote: false },
            homeDir: "/tmp",
            recentFolders: [],
            rows: [],
            activePath: null,
            selectedPath: null,
            dragSourcePath: null,
            width: 260,
            onResizeWidth: (w: number) => widths.push(w),
            onToggleDir: () => {},
            onOpenFile: () => {},
            onOpenExternal: () => {},
            onSelectPath: () => {},
            onStartDrag: () => {},
            onSelectFolder: () => {},
            onPickFolder: () => {},
            onRefresh: () => {},
            onCreateFile: () => {},
            onCreateFolder: () => {},
            onRenamePath: () => {},
            onDeletePath: () => {},
            onMovePath: () => {},
            onCopyPath: () => {},
            onRevealInFinder: () => {},
          } as never),
        ),
      );

      const handle = host.querySelector<HTMLElement>(".fv-sb-resize")!;
      expect(handle).toBeTruthy();

      act(() => {
        handle.dispatchEvent(new win.MouseEvent("pointerdown", { bubbles: true, cancelable: true, clientX: 300 }));
      });
      const pmReg = added.find((e) => e.type === "pointermove");
      expect(pmReg?.options).toEqual({ passive: true });

      // 10 rapid pointermove events within 1 frame coalesce into 1 rAF -> 1 onResizeWidth call.
      for (let step = 1; step <= 10; step++) {
        win.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 300 - step * 4 }));
      }
      expect(widths).toEqual([]);
      expect(queuedFrames.size).toBe(1);
      flushFrames();
      expect(widths).toEqual([300]);

      // Identical rounded width skips redundant onResizeWidth call.
      win.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 260.2 }));
      flushFrames();
      expect(widths).toEqual([300]);

      // Releasing before the queued rAF runs flushes final width synchronously and cancels the frame.
      win.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 230 }));
      expect(queuedFrames.size).toBe(1);
      win.dispatchEvent(new win.MouseEvent("pointerup", { clientX: 220 }));
      expect(widths).toEqual([300, 340]);
      expect(queuedFrames.size).toBe(0);

      // Unmounting while a resize rAF is pending cancels it cleanly.
      act(() => {
        handle.dispatchEvent(new win.MouseEvent("pointerdown", { bubbles: true, cancelable: true, clientX: 300 }));
      });
      win.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 250 }));
      expect(queuedFrames.size).toBe(1);
      act(() => {
        activeRoot!.unmount();
        activeRoot = undefined;
      });
      expect(queuedFrames.size).toBe(0);
      flushFrames();
      expect(widths).toEqual([300, 340]);
    } finally {
      win.addEventListener = origAdd;
    }
  });

  test("pressRelease, rangeRelease, and focusModality register capture pointermove/mousemove listeners as passive", async () => {
    const winAdded: Array<{ type: string; options: unknown }> = [];
    const docAdded: Array<{ type: string; options: unknown }> = [];
    const origWinAdd = win.addEventListener.bind(win);
    const origDocAdd = win.document.addEventListener.bind(win.document);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      winAdded.push({ type, options });
      return origWinAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.document.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      options?: unknown,
    ) => {
      docAdded.push({ type, options });
      return origDocAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.document.addEventListener;

    try {
      const { watchPress } = await import("../src/ui/pressRelease");
      const { watchRangePress } = await import("../src/ui/rangeRelease");
      const { installFocusModality, earnFocusRing } = await import("../src/ui/focusModality");

      const stopPress = watchPress(win.document, { end: () => {} });
      const stopMousePress = watchPress(win.document, { events: "mouse", end: () => {} });
      const range = win.document.createElement("input");
      range.type = "range";
      win.document.body.append(range);
      const stopRange = watchRangePress(range);
      const stopModality = installFocusModality(win.document);
      earnFocusRing(win.document);

      expect(
        winAdded
          .filter((e) => e.type === "pointermove")
          .every((e) => (e.options as AddEventListenerOptions)?.passive === true),
      ).toBe(true);
      expect(
        winAdded
          .filter((e) => e.type === "mousemove")
          .every((e) => (e.options as AddEventListenerOptions)?.passive === true),
      ).toBe(true);
      expect(
        docAdded
          .filter((e) => e.type === "pointermove")
          .every((e) => (e.options as AddEventListenerOptions)?.passive === true),
      ).toBe(true);
      expect(
        docAdded
          .filter((e) => e.type === "mousemove")
          .every((e) => (e.options as AddEventListenerOptions)?.passive === true),
      ).toBe(true);
      expect(winAdded.some((e) => e.type === "pointermove")).toBe(true);
      expect(winAdded.some((e) => e.type === "mousemove")).toBe(true);
      expect(docAdded.some((e) => e.type === "pointermove")).toBe(true);
      expect(docAdded.some((e) => e.type === "mousemove")).toBe(true);

      stopPress();
      stopMousePress();
      stopRange();
      stopModality();
    } finally {
      win.addEventListener = origWinAdd;
      win.document.addEventListener = origDocAdd;
    }
  });
});
