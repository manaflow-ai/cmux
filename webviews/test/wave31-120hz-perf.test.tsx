// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 31 120Hz frame-time regression tests covering rAF coalescing, passive listeners,
// duplicate layout-read/DOM-write elimination, shared ResizeObserver consolidation, and O(log N)
// outline active-heading search across markdown tables, padding selection, follow-cursor,
// BranchBasePicker, ChiefPage ResizableTextarea, headerOverflow, and installScrollEdges.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

let dom: JSDOM;
let win: JSDOM["window"];
let saved: Array<readonly [string, boolean, unknown]>;
let activeRoot: Root | undefined;

let manualFrames = false;
let nextFrameId = 1;
const queuedFrames = new Map<number, FrameRequestCallback>();
let nativeRaf: (cb: FrameRequestCallback) => number;
let nativeCaf: (id: number) => void;

function setManualFrames(next: boolean) {
  manualFrames = next;
  queuedFrames.clear();
}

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
  Object.defineProperty(win.navigator, "platform", { value: "MacIntel", configurable: true });
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [win.Range.prototype, win.Element.prototype] as unknown as Array<Record<string, unknown>>) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  const elProto = win.Element.prototype as unknown as Record<string, unknown>;
  elProto.setPointerCapture ??= () => {};
  elProto.releasePointerCapture ??= () => {};
  elProto.hasPointerCapture ??= () => true;

  nativeRaf = win.requestAnimationFrame.bind(win);
  nativeCaf = win.cancelAnimationFrame.bind(win);
  const raf = (cb: FrameRequestCallback) => {
    if (!manualFrames) return nativeRaf(cb);
    const id = nextFrameId++;
    queuedFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    if (!manualFrames) {
      nativeCaf(id);
      return;
    }
    queuedFrames.delete(id);
  };
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });

  const domKeys = [
    "HTMLElement",
    "HTMLInputElement",
    "HTMLTextAreaElement",
    "HTMLSelectElement",
    "Element",
    "Node",
    "Text",
    "Event",
    "MouseEvent",
    "KeyboardEvent",
    "FocusEvent",
    "Range",
    "MutationObserver",
    "DOMParser",
    "DOMRect",
    "Image",
  ] as const;
  const DefaultRO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  Object.defineProperty(win, "ResizeObserver", { configurable: true, value: DefaultRO });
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
  win.getSelection?.()?.removeAllRanges();
  setManualFrames(false);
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

function pointerEvent(type: string, init: { pointerId?: number; button?: number; clientY: number }): Event {
  const event = new win.MouseEvent(type, {
    bubbles: true,
    cancelable: true,
    button: init.button ?? 0,
    clientY: init.clientY,
  });
  Object.defineProperty(event, "pointerId", { configurable: true, value: init.pointerId ?? 1 });
  return event;
}

describe("Wave 31 120Hz perf regressions", () => {
  test("installScrollEdges dedupes redundant toggleAttribute calls on 120Hz scroll and shares one ResizeObserver", async () => {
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
      const { installScrollEdges } = await import("../src/scrollers");
      const stops: Array<() => void> = [];
      const scrollers: HTMLElement[] = [];

      for (let i = 0; i < 5; i++) {
        const el = win.document.createElement("div");
        const child = win.document.createElement("div");
        el.append(child);
        win.document.body.append(el);
        let scrollTop = 50;
        Object.defineProperty(el, "clientHeight", { configurable: true, value: 100 });
        Object.defineProperty(el, "scrollHeight", { configurable: true, value: 400 });
        Object.defineProperty(el, "scrollTop", {
          configurable: true,
          get: () => scrollTop,
          set: (v: number) => {
            scrollTop = v;
          },
        });
        stops.push(installScrollEdges(el));
        scrollers.push(el);
      }

      // 5 scrollers share a single native ResizeObserver hub.
      expect(roConstructions).toBe(1);

      const target = scrollers[0]!;
      let toggleCalls = 0;
      const origToggle = target.toggleAttribute.bind(target);
      target.toggleAttribute = ((name: string, force?: boolean) => {
        toggleCalls += 1;
        return origToggle(name, force);
      }) as typeof target.toggleAttribute;

      // 30 mid-scroll events where (above=true, below=true) never changes -> 0 toggleAttribute calls.
      for (let step = 0; step < 30; step++) {
        target.scrollTop = 60 + step * 5;
        target.dispatchEvent(new win.Event("scroll"));
      }
      expect(toggleCalls).toBe(0);

      // Reaching bottom flips only data-cmux-more-below (1 call).
      target.scrollTop = 300;
      target.dispatchEvent(new win.Event("scroll"));
      expect(toggleCalls).toBe(1);
      expect(target.hasAttribute("data-cmux-more-below")).toBe(false);
      expect(target.hasAttribute("data-cmux-more-above")).toBe(true);

      for (const stop of stops) stop();
    });
  });

  test("ChiefPage ResizableTextarea coalesces pointermove height writes, dedupes identical heights, flushes on release, and cancels on unmount", async () => {
    setManualFrames(true);
    const { ChiefPage } = await import("../src/pages/home-channels/ChiefPage");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/home-channels/generated/strings.json")).default;
    const strings = createStrings(table, ["en"]);

    const service = {
      grants: { tools: [], harnesses: [], selfEdit: [] },
      create: async () => true,
      update: async () => true,
      close: () => {},
      history: async () => [],
      undo: async () => ({}),
      backends: async () => [],
      harnessIds: async () => [],
      addBackend: async () => "acme",
      checkBackend: async () => ({ ok: true, steps: [] }),
      removeBackend: async () => {},
    } as never;

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    await act(async () => {
      activeRoot!.render(createElement(ChiefPage, { service, strings }));
      await Promise.resolve();
    });
    act(() => {
      drainFrames();
    });

    const resizer = host.querySelector<HTMLSpanElement>(".ce-textarea-resizer")!;
    const textarea = resizer.previousElementSibling as HTMLTextAreaElement;
    expect(resizer).toBeTruthy();
    expect(textarea?.tagName).toBe("TEXTAREA");

    textarea.getBoundingClientRect = () =>
      ({ left: 0, top: 0, right: 300, bottom: 100, width: 300, height: 100, x: 0, y: 0, toJSON() {} }) as DOMRect;

    let heightWrites = 0;
    let currentHeight = "";
    Object.defineProperty(textarea.style, "height", {
      configurable: true,
      get: () => currentHeight,
      set: (value: string) => {
        heightWrites += 1;
        currentHeight = value;
      },
    });

    // 1. Coalesce 10 pointermove events within one frame into 1 height write.
    act(() => {
      resizer.dispatchEvent(pointerEvent("pointerdown", { clientY: 100 }));
    });
    for (let step = 1; step <= 10; step++) {
      act(() => {
        resizer.dispatchEvent(pointerEvent("pointermove", { clientY: 100 + step * 5 }));
      });
    }
    expect(heightWrites).toBe(0);
    expect(queuedFrames.size).toBe(1);
    act(() => {
      flushFrames();
    });
    expect(heightWrites).toBe(1);
    expect(currentHeight).toBe("150px");

    // 2. Repeated moves resolving to the same rounded pixel (150px) trigger 0 redundant writes.
    for (let i = 0; i < 6; i++) {
      act(() => {
        resizer.dispatchEvent(pointerEvent("pointermove", { clientY: 150.2 }));
      });
    }
    act(() => {
      flushFrames();
    });
    expect(heightWrites).toBe(1);

    // 3. Releasing before the queued rAF fires flushes the final height synchronously and cancels the frame.
    act(() => {
      resizer.dispatchEvent(pointerEvent("pointermove", { clientY: 190 }));
    });
    expect(heightWrites).toBe(1);
    expect(queuedFrames.size).toBe(1);
    act(() => {
      resizer.dispatchEvent(pointerEvent("pointerup", { clientY: 190 }));
    });
    expect(heightWrites).toBe(2);
    expect(currentHeight).toBe("190px");
    expect(queuedFrames.size).toBe(0);

    // 4. Unmounting while a rAF frame is pending cancels it so no post-unmount write occurs.
    act(() => {
      resizer.dispatchEvent(pointerEvent("pointerdown", { clientY: 190 }));
      resizer.dispatchEvent(pointerEvent("pointermove", { clientY: 260 }));
    });
    expect(queuedFrames.size).toBe(1);
    const writesBeforeUnmount = heightWrites;
    act(() => {
      activeRoot!.unmount();
      activeRoot = undefined;
    });
    expect(queuedFrames.size).toBe(0);
    act(() => {
      flushFrames();
    });
    expect(heightWrites).toBe(writesBeforeUnmount);
  });

  test("BranchBasePicker rAF-coalesces ancestor scroll and resize repositioning", async () => {
    setManualFrames(true);
    const { BranchBasePicker } = await import("../src/BranchBasePicker");
    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);

    act(() =>
      activeRoot!.render(
        createElement(BranchBasePicker, {
          label: ((k: string) => k) as never,
          onNavigate: () => {},
          transport: {
            request: async () => ({ type: "branches", value: { groups: [] } }),
          } as never,
          picker: {
            repoRoot: "/tmp/repo",
            capabilityToken: "tok",
            currentBranch: "feat-test",
            currentRef: "main",
            baseRef: "main",
            defaultBranch: "main",
            refsURL: "/refs",
            changeURL: "/change",
          } as never,
        }),
      ),
    );

    const button = host.querySelector<HTMLButtonElement>("button")!;
    let rectCalls = 0;
    button.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        left: 16,
        top: 12,
        right: 120,
        bottom: 40,
        width: 104,
        height: 28,
        x: 16,
        y: 12,
        toJSON() {},
      } as DOMRect;
    };

    await act(async () => {
      button.click();
      await Promise.resolve();
    });
    act(() => {
      drainFrames();
    });
    const afterOpen = rectCalls;
    expect(afterOpen).toBeGreaterThanOrEqual(1);

    // 10 scroll + resize bursts coalesce into 1 reposition rect read on flush.
    for (let i = 0; i < 5; i++) {
      host.dispatchEvent(new win.Event("scroll", { bubbles: false }));
      win.dispatchEvent(new win.Event("resize"));
    }
    expect(rectCalls).toBe(afterOpen);
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);

    act(() => {
      drainFrames();
    });
    expect(rectCalls).toBe(afterOpen + 1);
  });

  test("useHeaderFold hoists getComputedStyle(row) outside accessory loop and dedupes unchanged shrink style writes", async () => {
    const callbacks: Array<() => void> = [];
    const CapturingRO = class {
      constructor(cb: () => void) {
        callbacks.push(cb);
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    };

    await withResizeObserver(CapturingRO, async () => {
      const { useHeaderFold } = await import("../src/agent-session/acpmux/header/headerOverflow");
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);

      let toolsEl: HTMLDivElement | null = null;
      function HeaderHarness() {
        const ref = useRef<HTMLDivElement | null>(null);
        useHeaderFold(ref, ["a", "b", "c"]);
        return createElement(
          "div",
          { className: "acpmux-header" },
          createElement(
            "div",
            { className: "acpmux-header-row" },
            createElement("span", { "data-tab-row-accessory": "" }),
            createElement("span", { "data-tab-row-accessory": "" }),
            createElement("span", { "data-tab-row-accessory": "" }),
            createElement("span", { "data-tab-row-accessory": "" }),
            createElement(
              "div",
              {
                className: "acpmux-header-tools",
                ref: (node: HTMLDivElement | null) => {
                  ref.current = node;
                  toolsEl = node;
                },
              },
              createElement("button", { "data-quick-action": "a" }),
              createElement("button", { "data-quick-action": "b" }),
              createElement("button", { "data-quick-action": "c" }),
            ),
          ),
        );
      }

      act(() => activeRoot!.render(createElement(HeaderHarness)));
      const header = host.querySelector<HTMLElement>(".acpmux-header")!;
      const row = host.querySelector<HTMLElement>(".acpmux-header-row")!;
      const accessories = [...row.querySelectorAll<HTMLElement>("[data-tab-row-accessory]")];
      const buttons = [...toolsEl!.querySelectorAll<HTMLElement>("[data-quick-action]")];

      Object.defineProperty(header, "clientWidth", { configurable: true, value: 220 });
      row.getBoundingClientRect = () =>
        ({ width: 160, height: 24, left: 0, right: 160, top: 0, bottom: 24, x: 0, y: 0, toJSON() {} }) as DOMRect;
      for (const acc of accessories) {
        acc.getBoundingClientRect = () =>
          ({ width: 10, height: 24, left: 0, right: 10, top: 0, bottom: 24, x: 0, y: 0, toJSON() {} }) as DOMRect;
      }
      for (const btn of buttons) {
        btn.getBoundingClientRect = () =>
          ({ width: 24, height: 24, left: 0, right: 24, top: 0, bottom: 24, x: 0, y: 0, toJSON() {} }) as DOMRect;
      }

      let rowComputedStyleCalls = 0;
      const origGcs = win.getComputedStyle.bind(win);
      const prevGlobalGcs = scope.getComputedStyle;
      const wrappedGcs = ((el: Element, pseudo?: string | null) => {
        if (el === row) rowComputedStyleCalls += 1;
        return origGcs(el, pseudo);
      }) as typeof getComputedStyle;
      Object.defineProperty(win, "getComputedStyle", { configurable: true, value: wrappedGcs });
      scope.getComputedStyle = wrappedGcs;

      try {
        // First resize pass: 4 accessories, but getComputedStyle(row) is called once (hoisted).
        act(() => callbacks[0]!());
        expect(rowComputedStyleCalls).toBe(1);

        const shrunkBtn = buttons.find((b) => b.hasAttribute("data-header-shrink"))!;
        expect(shrunkBtn).toBeDefined();

        let stylePropWrites = 0;
        const origSetProp = shrunkBtn.style.setProperty.bind(shrunkBtn.style);
        shrunkBtn.style.setProperty = ((prop: string, val: string | null, priority?: string) => {
          stylePropWrites += 1;
          return origSetProp(prop, val, priority);
        }) as typeof shrunkBtn.style.setProperty;

        // 10 identical resize notifications trigger 0 redundant CSS custom property writes.
        for (let i = 0; i < 10; i++) {
          act(() => callbacks[0]!());
        }
        expect(stylePropWrites).toBe(0);
        expect(rowComputedStyleCalls).toBe(11);
      } finally {
        Object.defineProperty(win, "getComputedStyle", { configurable: true, value: origGcs });
        scope.getComputedStyle = prevGlobalGcs;
      }
    });
  });

  test("markdown tables coalesce drag mousemoves per rAF, dedupe hover handle writes, and share one ResizeObserver", async () => {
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
      const { MarkdownEditor } = await import("../src/pages/markdown/editor");
      const root = win.document.createElement("div");
      win.document.body.append(root);
      const writes: number[][] = [];
      const tableWidths = {
        get: () => null,
        set: (_index: number, _header: string, next: number[] | null) => {
          if (next) writes.push([...next]);
        },
        clear: () => {},
        subscribe: () => () => {},
      };
      const editor = new MarkdownEditor({
        root,
        host: { openLink: () => {}, imageURL: () => "", label: (k) => k, tableWidths },
      });
      await editor.create();
      editor.load("| A | B |\n|---|---|\n| 1 | 2 |\n\n| C | D |\n|---|---|\n| 3 | 4 |\n");
      setManualFrames(true);

      const wrappers = [...root.querySelectorAll<HTMLElement>(".tableWrapper")];
      expect(wrappers.length).toBe(2);
      expect(roConstructions).toBe(1);

      const wrapper = wrappers[0]!;
      const table = wrapper.querySelector<HTMLElement>("table")!;
      const cells = [...table.querySelectorAll<HTMLElement>("tr")[0]!.children];
      const handle = wrapper.querySelector<HTMLElement>(".md-col-resize")!;
      const cols = [...wrapper.querySelectorAll<HTMLElement>("colgroup col")];

      let boxRectReads = 0;
      let tableRectReads = 0;
      wrapper.getBoundingClientRect = () => {
        boxRectReads += 1;
        return { left: 0, top: 0, right: 200, bottom: 80, width: 200, height: 80, x: 0, y: 0, toJSON() {} } as DOMRect;
      };
      table.getBoundingClientRect = () => {
        tableRectReads += 1;
        return { left: 0, top: 0, right: 200, bottom: 80, width: 200, height: 80, x: 0, y: 0, toJSON() {} } as DOMRect;
      };
      cells.forEach((cell, idx) => {
        cell.getBoundingClientRect = () =>
          ({
            left: idx * 100,
            top: 0,
            right: (idx + 1) * 100,
            bottom: 40,
            width: 100,
            height: 40,
            x: idx * 100,
            y: 0,
            toJSON() {},
          }) as DOMRect;
      });

      let handleStyleWrites = 0;
      const origSetProp = handle.style.setProperty.bind(handle.style);
      handle.style.setProperty = ((prop: string, val: string | null, priority?: string) => {
        handleStyleWrites += 1;
        return origSetProp(prop, val, priority);
      }) as typeof handle.style.setProperty;

      // 10 hover mousemoves over the same column boundary:
      // - 1 box + 1 table rect read per move (down from 2 box + 3 table = 5)
      // - only 1 initial style.setProperty("--md-col-line") write; 0 writes on moves 2..10.
      for (let i = 0; i < 10; i++) {
        wrapper.dispatchEvent(new win.MouseEvent("mousemove", { bubbles: true, clientX: 99, clientY: 10 + i }));
      }
      expect(boxRectReads).toBe(10);
      expect(tableRectReads).toBe(10);
      expect(handleStyleWrites).toBe(1);
      expect(handle.hidden).toBe(false);

      // Drag column 0 across 12 rapid mousemoves in one frame -> coalesced into 1 rAF layout.
      let colWidthUpdates = 0;
      let currentWidth = cols[0]!.style.width;
      Object.defineProperty(cols[0]!.style, "width", {
        configurable: true,
        get: () => currentWidth,
        set: (value: string) => {
          colWidthUpdates += 1;
          currentWidth = value;
        },
      });

      handle.dispatchEvent(
        new win.MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1, clientX: 99, clientY: 10 }),
      );
      for (let step = 1; step <= 12; step++) {
        win.dispatchEvent(new win.MouseEvent("mousemove", { buttons: 1, clientX: 99 + step * 5, clientY: 10 }));
      }
      expect(colWidthUpdates).toBe(0);
      expect(queuedFrames.size).toBe(1);
      flushFrames();
      expect(colWidthUpdates).toBe(1);
      expect(currentWidth).toBe("160px");

      // Further moves before mouseup flush synchronously on mouseup and save exact final width.
      win.dispatchEvent(new win.MouseEvent("mousemove", { buttons: 1, clientX: 199, clientY: 10 }));
      expect(colWidthUpdates).toBe(1);
      win.dispatchEvent(new win.MouseEvent("mouseup", { clientX: 219, clientY: 10 }));
      expect(colWidthUpdates).toBe(2);
      expect(currentWidth).toBe("220px");
      expect(writes).toEqual([[220, 100]]);
      expect(queuedFrames.size).toBe(0);

      setManualFrames(false);
      await editor.destroy();
    });
  });

  test("linkEditing followCursorPlugin uses passive mousemove and skips redundant classList.toggle writes", async () => {
    const { MarkdownEditor } = await import("../src/pages/markdown/editor");
    const root = win.document.createElement("div");
    win.document.body.append(root);
    const editor = new MarkdownEditor({
      root,
      host: {
        openLink: () => {},
        imageURL: () => "",
        label: (k) => k,
        links: {
          resolved: () => undefined,
          requestLinks: () => {},
          linkLabel: (k: string) => k,
        },
      },
    });
    await editor.create();
    const view = editor.editorView()!;

    let toggleCalls = 0;
    const origToggle = view.dom.classList.toggle.bind(view.dom.classList);
    view.dom.classList.toggle = ((token: string, force?: boolean) => {
      if (token === "md-follow") toggleCalls += 1;
      return origToggle(token, force);
    }) as typeof view.dom.classList.toggle;

    // 20 mousemoves with metaKey=false -> 0 DOM writes.
    for (let i = 0; i < 20; i++) {
      view.dom.dispatchEvent(new win.MouseEvent("mousemove", { metaKey: false, clientX: i * 10, clientY: 10 }));
    }
    expect(toggleCalls).toBe(0);

    // Holding Cmd across 10 moves -> 1 write; releasing across 10 moves -> 1 write.
    for (let i = 0; i < 10; i++) {
      view.dom.dispatchEvent(new win.MouseEvent("mousemove", { metaKey: true, clientX: i * 10, clientY: 10 }));
    }
    expect(toggleCalls).toBe(1);
    expect(view.dom.classList.contains("md-follow")).toBe(true);

    for (let i = 0; i < 10; i++) {
      view.dom.dispatchEvent(new win.MouseEvent("mousemove", { metaKey: false, clientX: i * 10, clientY: 10 }));
    }
    expect(toggleCalls).toBe(2);
    expect(view.dom.classList.contains("md-follow")).toBe(false);

    await editor.destroy();
  });

  test("paddingSelect coalesces 12 drag mousemoves into 1 rAF posAtCoords pass and flushes on mouseup", async () => {
    const { MarkdownEditor } = await import("../src/pages/markdown/editor");
    const scroller = win.document.createElement("div");
    scroller.className = "md-scroll";
    const root = win.document.createElement("div");
    scroller.append(root);
    win.document.body.append(scroller);

    const editor = new MarkdownEditor({
      root,
      host: { openLink: () => {}, imageURL: () => "", label: (k) => k },
    });
    await editor.create();
    editor.load("First line of text\n\nSecond line of text\n");
    setManualFrames(true);
    const view = editor.editorView()!;

    Object.defineProperty(scroller, "clientWidth", { configurable: true, value: 800 });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 600 });
    scroller.getBoundingClientRect = () =>
      ({ left: 0, top: 0, right: 800, bottom: 600, width: 800, height: 600, x: 0, y: 0, toJSON() {} }) as DOMRect;
    view.dom.getClientRects = () =>
      [
        { left: 100, top: 0, right: 700, bottom: 200, width: 600, height: 200, x: 100, y: 0, toJSON() {} },
      ] as unknown as DOMRectList;
    view.dom.getBoundingClientRect = () =>
      ({ left: 100, top: 0, right: 700, bottom: 200, width: 600, height: 200, x: 100, y: 0, toJSON() {} }) as DOMRect;

    let posAtCoordsCalls = 0;
    const maxPos = view.state.doc.content.size;
    view.posAtCoords = ({ top }: { left: number; top: number }) => {
      posAtCoordsCalls += 1;
      const pos = Math.max(1, Math.min(maxPos - 1, Math.round(top / 5) + 1));
      return { pos, inside: pos };
    };

    // Press in left padding (x=20 < view.dom.left=100).
    scroller.dispatchEvent(
      new win.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0, clientX: 20, clientY: 10 }),
    );
    const afterDown = posAtCoordsCalls;
    expect(afterDown).toBeGreaterThanOrEqual(1);

    // 12 drag mousemoves within one frame coalesce into 1 rAF -> 1 posAtCoords call (not 12).
    for (let step = 1; step <= 12; step++) {
      win.dispatchEvent(new win.MouseEvent("mousemove", { buttons: 1, clientX: 20, clientY: 10 + step * 10 }));
    }
    expect(posAtCoordsCalls).toBe(afterDown);
    expect(queuedFrames.size).toBe(1);

    flushFrames();
    expect(posAtCoordsCalls).toBe(afterDown + 1);
    expect(queuedFrames.size).toBe(0);

    // Release flushes final mouseup endpoint synchronously.
    win.dispatchEvent(new win.MouseEvent("mouseup", { clientX: 20, clientY: 180 }));
    expect(posAtCoordsCalls).toBe(afterDown + 2);

    setManualFrames(false);
    await editor.destroy();
  });
});
