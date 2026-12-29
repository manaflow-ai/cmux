// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};

const flushMicrotasks = async () => {
  await Promise.resolve();
  await Promise.resolve();
};

type SavedGlobals = ReturnType<typeof saveGlobals>;
let activeTeardown: { dom: JSDOM; saved: SavedGlobals } | null = null;

const setupDom = (html = "<!doctype html><html><body></body></html>") => {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const saved = saveGlobals([
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "SVGElement",
    "HTMLTemplateElement",
    "DOMParser",
    "MutationObserver",
    "ResizeObserver",
    "IntersectionObserver",
    "Event",
    "CustomEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.SVGElement = dom.window.SVGElement;
  g.HTMLTemplateElement = dom.window.HTMLTemplateElement;
  g.DOMParser = dom.window.DOMParser;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  activeTeardown = { dom, saved };
  return { dom, saved };
};

const makeVisibilityController = (doc: Document, initialHidden: boolean) => {
  let hidden = initialHidden;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  return {
    setHidden(next: boolean) {
      hidden = next;
      const EventCtor = doc.defaultView?.Event ?? Event;
      doc.dispatchEvent(new EventCtor("visibilitychange"));
    },
  };
};

afterEach(async () => {
  if (activeTeardown) {
    const { dom, saved } = activeTeardown;
    activeTeardown = null;
    await teardownDom(saved, { window: dom.window });
  }
});

const moduleGlobalsSaved = saveGlobals([]);

const [
  roomMod,
  panesMod,
  timelineMod,
  inlineCaretMod,
  spinnerMod,
  pageFocusMod,
  draftShapeMod,
  paintMod,
  paintSharedMod,
  htmlPreviewMod,
  htmlPreviewModelMod,
  diagramsMod,
  richClipboardMod,
] = await importWithDom(() =>
  Promise.all([
    import("../src/agent-session/acpmux/session-info/sessionInfoRoom"),
    import("../src/pages/home-channels/panes"),
    import("../src/pages/home-channels/useTimelineWindow"),
    import("../src/agent-session/acpmux/composer/inlineCaret"),
    import("../src/agent-session/acpmux/conversation/Spinner"),
    import("../src/pages/shared/pageFocus"),
    import("../src/agent-session/acpmux/composer/draftMediaShape"),
    import("../src/agent-session/acpmux/chatSnapshot/paint"),
    import("../src/agent-session/acpmux/chatSnapshot/shared"),
    import("../src/pages/markdown/htmlPreview"),
    import("../src/agent-session/acpmux/question/htmlPreviewModel"),
    import("../src/pages/markdown/diagrams"),
    import("../src/agent-session/acpmux/richClipboard"),
  ]),
);

afterAll(() => {
  const scope = globalThis as Record<string, unknown>;
  for (const [key, hadOwn, value] of moduleGlobalsSaved) {
    if (hadOwn) scope[key] = value;
    else delete scope[key];
  }
});

describe("sessionInfoRoom parked-tab hibernation", () => {
  test("useDockHeight defers layout reads and mutation sync while hidden, then flushes on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, true);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const shell = doc.createElement("div");
    const dock = doc.createElement("div");
    dock.className = "acpmux-dock";
    const child = doc.createElement("div");
    dock.append(child);
    shell.append(dock);
    doc.body.append(shell);

    let rectReads = 0;
    let dockTop = 420;
    const makeRect = (top: number, height: number, bottom = top + height) =>
      ({
        top,
        bottom,
        left: 0,
        right: 600,
        width: 600,
        height,
        x: 0,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;
    shell.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(0, 600, 600);
    };
    dock.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(dockTop, 600 - dockTop, 600);
    };
    child.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(dockTop, 600 - dockTop, 600);
    };

    const observedHeights: number[] = [];
    function Harness() {
      const h = roomMod.useDockHeight(shell, true);
      observedHeights.push(h);
      return createElement("div", { "data-h": String(h) });
    }

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(createElement(Harness));
    });

    // Mounted hidden: zero getBoundingClientRect layout reads.
    expect(rectReads).toBe(0);
    expect(observedHeights[observedHeights.length - 1]).toBe(0);

    // Resize and child mutation while parked do not force layout reads.
    dockTop = 380;
    const extra = doc.createElement("div");
    extra.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(350, 50, 400);
    };
    dock.append(extra);
    await flushMicrotasks();
    resizeCb?.([{ target: dock } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    expect(rectReads).toBe(0);

    // Unhide flushes once and picks up the new tallest child.
    await act(async () => {
      vis.setHidden(false);
    });
    expect(rectReads).toBeGreaterThan(0);
    expect(observedHeights[observedHeights.length - 1]).toBe(250);

    await act(async () => {
      root.unmount();
    });
  });

  test("usePaneRoom skips resize reads while hidden and flushes once on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, true);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const shell = doc.createElement("div");
    let width = 920;
    let widthReads = 0;
    Object.defineProperty(shell, "clientWidth", {
      configurable: true,
      get: () => {
        widthReads += 1;
        return width;
      },
    });
    Object.defineProperty(shell, "clientHeight", { configurable: true, get: () => 700 });
    doc.body.append(shell);

    const rooms: Array<{ width: number; side: number; height: number }> = [];
    function Harness() {
      const r = roomMod.usePaneRoom(shell, true, false);
      rooms.push(r);
      return createElement("div");
    }

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(createElement(Harness));
    });

    expect(widthReads).toBe(0);
    width = 1040;
    resizeCb?.([{ target: shell } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    expect(widthReads).toBe(0);

    await act(async () => {
      vis.setHidden(false);
    });
    expect(widthReads).toBeGreaterThan(0);
    expect(rooms[rooms.length - 1]?.width).toBe(1040);

    await act(async () => {
      root.unmount();
    });
  });
});

describe("home-channels panes and useTimelineWindow optimizations", () => {
  test("useNarrow defers resize updates while hidden and hashConversation matches hoisted regex", async () => {
    expect(panesMod.hashConversation("#/conversation/abc_123")).toBe("abc_123");
    expect(panesMod.hashConversation("#/conversation/abc_123/")).toBe("abc_123");
    expect(panesMod.hashConversation("#/")).toBeUndefined();

    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, true);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    let currentWidth = 500;
    const seen: Array<boolean | undefined> = [];
    let elRef: HTMLDivElement | null = null;

    function Harness() {
      const ref = useRef<HTMLDivElement | null>(null);
      const narrow = panesMod.useNarrow(ref);
      seen.push(narrow);
      return createElement("div", {
        ref: (node: HTMLDivElement | null) => {
          ref.current = node;
          elRef = node;
          if (node) {
            Object.defineProperty(node, "clientWidth", { configurable: true, get: () => currentWidth });
          }
        },
      });
    }

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(createElement(Harness));
    });

    // Mounted hidden: stays undefined until visible.
    expect(seen[seen.length - 1]).toBeUndefined();
    resizeCb?.(
      [{ target: elRef!, contentRect: { width: 500 } } as unknown as ResizeObserverEntry],
      {} as ResizeObserver,
    );
    expect(seen[seen.length - 1]).toBeUndefined();

    // Unhide flushes to narrow = true.
    await act(async () => {
      vis.setHidden(false);
    });
    expect(seen[seen.length - 1]).toBe(true);

    // Hide again, widen past NARROW_PAGE, verify deferred until unhide.
    vis.setHidden(true);
    currentWidth = 960;
    resizeCb?.(
      [{ target: elRef!, contentRect: { width: 960 } } as unknown as ResizeObserverEntry],
      {} as ResizeObserver,
    );
    expect(seen[seen.length - 1]).toBe(true);

    await act(async () => {
      vis.setHidden(false);
    });
    expect(seen[seen.length - 1]).toBe(false);

    await act(async () => {
      root.unmount();
    });
  });

  test("useTimelineWindow skips unchanged height publishes and defers parked resize work until unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const rows = [
      { key: "r1", estimate: 40 },
      { key: "r2", estimate: 40 },
    ];
    let renders = 0;
    let lastTotal = 0;
    const rowEls = new Map<string, HTMLDivElement>();
    let r1Height = 60;

    function Harness() {
      renders += 1;
      const win = timelineMod.useTimelineWindow(rows, "conv-1");
      lastTotal = win.total;
      return createElement(
        "div",
        { ref: win.scroller },
        win.items.map((item) =>
          createElement("div", {
            key: item.key,
            "data-key": item.key,
            ref: (node: HTMLDivElement | null) => {
              if (node) {
                rowEls.set(item.key, node);
                node.getBoundingClientRect = () =>
                  ({
                    height: item.key === "r1" ? r1Height : 40,
                    width: 400,
                    top: 0,
                    left: 0,
                    right: 400,
                    bottom: item.key === "r1" ? r1Height : 40,
                    x: 0,
                    y: 0,
                    toJSON: () => ({}),
                  }) as DOMRect;
              }
              return win.measure(node);
            },
          }),
        ),
      );
    }

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(createElement(Harness));
    });

    const r1 = rowEls.get("r1")!;
    await act(async () => {
      resizeCb?.(
        [
          {
            target: r1,
            borderBoxSize: [{ blockSize: 60 }],
            contentRect: { height: 60 },
          } as unknown as ResizeObserverEntry,
        ],
        {} as ResizeObserver,
      );
    });
    expect(lastTotal).toBe(100);
    const rendersAfterFirstMeasure = renders;

    // Delivering the exact same height does NOT re-render or clone/publish.
    await act(async () => {
      resizeCb?.(
        [
          {
            target: r1,
            borderBoxSize: [{ blockSize: 60 }],
            contentRect: { height: 60 },
          } as unknown as ResizeObserverEntry,
        ],
        {} as ResizeObserver,
      );
    });
    expect(renders).toBe(rendersAfterFirstMeasure);

    // Park tab, fire a height change, verify zero renders while parked, then flush on unhide.
    vis.setHidden(true);
    r1Height = 95;
    await act(async () => {
      resizeCb?.(
        [
          {
            target: r1,
            borderBoxSize: [{ blockSize: 95 }],
            contentRect: { height: 95 },
          } as unknown as ResizeObserverEntry,
        ],
        {} as ResizeObserver,
      );
    });
    expect(renders).toBe(rendersAfterFirstMeasure);
    expect(lastTotal).toBe(100);

    await act(async () => {
      vis.setHidden(false);
    });
    expect(lastTotal).toBe(135);

    await act(async () => {
      root.unmount();
    });
  });
});

describe("Spinner shared IntersectionObserver parked-tab hibernation", () => {
  test("disconnects IntersectionObserver on hide, skips observe while hidden, and re-observes on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    const observed = new Set<Element>();
    let disconnectCount = 0;
    class FakeIntersectionObserver {
      constructor(_cb: IntersectionObserverCallback, _opts?: IntersectionObserverInit) {}
      observe(el: Element) {
        observed.add(el);
      }
      unobserve(el: Element) {
        observed.delete(el);
      }
      disconnect() {
        disconnectCount += 1;
        observed.clear();
      }
    }
    (dom.window as unknown as Record<string, unknown>).IntersectionObserver = FakeIntersectionObserver;
    (globalThis as unknown as Record<string, unknown>).IntersectionObserver = FakeIntersectionObserver;

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(createElement("div", null, createElement(spinnerMod.Spinner, { key: "a" })));
    });
    expect(observed.size).toBe(1);

    // Hide page -> observer disconnects.
    vis.setHidden(true);
    expect(disconnectCount).toBe(1);
    expect(observed.size).toBe(0);

    // Mount a second spinner while hidden -> does not call observe().
    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(spinnerMod.Spinner, { key: "a" }),
          createElement(spinnerMod.Spinner, { key: "b" }),
        ),
      );
    });
    expect(observed.size).toBe(0);

    // Unhide page -> re-observes both active spinners.
    vis.setHidden(false);
    expect(observed.size).toBe(2);

    // Unmount all -> disconnects cleanly.
    await act(async () => {
      root.unmount();
    });
    expect(observed.size).toBe(0);
    expect(disconnectCount).toBe(2);
  });
});

describe("pageFocus and draftMediaShape parked-tab rAF cancellation", () => {
  test("contentFocus cancels queued rAF on hide and retries on unhide", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const input = doc.createElement("input");
    doc.body.append(input);
    let ready = false;
    let focusCalls = 0;
    const target = {
      focus() {
        focusCalls += 1;
        if (ready) input.focus();
      },
    };

    const controller = pageFocusMod.contentFocus(win, doc);
    controller.request();
    controller.mount(target);
    expect(focusCalls).toBe(1);
    expect(queued.size).toBe(1);

    // Hide before frame fires: rAF is cancelled immediately.
    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    // Mounting while hidden queues zero rAFs.
    controller.mount(target);
    expect(queued.size).toBe(0);

    // Unhide retries and lands focus once ready.
    ready = true;
    vis.setHidden(false);
    expect(doc.activeElement).toBe(input);
    expect(queued.size).toBe(0);

    controller.dispose();
  });

  test("draftShapeOf pauses 3-frame wait on hide and resumes on unhide without leaking", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    (globalThis as unknown as Record<string, unknown>).requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).cancelAnimationFrame = (id: number) => {
      cancelled.push(id);
      queued.delete(id);
    };

    // File whose slice/arrayBuffer never resolves so the 3-frame wait governs settling.
    const hangingFile = {
      name: "photo.png",
      type: "image/png",
      size: 64,
      slice: () => ({ arrayBuffer: () => new Promise<ArrayBuffer>(() => {}) }),
      arrayBuffer: () => new Promise<ArrayBuffer>(() => {}),
    } as unknown as File;

    const shape = draftShapeMod.draftShapeOf(hangingFile, false);
    let paintCount = 0;
    const unsubscribe = shape.subscribe(() => {
      paintCount += 1;
    });
    expect(queued.size).toBe(1);

    // Step frame 1 (2 remaining).
    const first = [...queued.entries()][0]!;
    queued.delete(first[0]);
    first[1](16);
    expect(queued.size).toBe(1);
    expect(shape.read()).toBe(0);

    // Hide tab: active rAF is cancelled immediately.
    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    // Unhide tab: resumes remaining 2 frames and settles to fallback ratio 1.
    vis.setHidden(false);
    expect(queued.size).toBe(1);
    while (queued.size > 0) {
      const [id, cb] = [...queued.entries()][0]!;
      queued.delete(id);
      cb(32);
    }
    expect(shape.read()).toBe(1);
    expect(paintCount).toBe(1);
    unsubscribe();
  });
});

describe("inlineCaretPlugin parked-tab hibernation", () => {
  test("skips caret layout work while hidden and cleans up on destroy", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, true);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const plugin = inlineCaretMod.inlineCaretPlugin();
    const field = doc.createElement("div");
    field.className = "acpmux-md-field";
    const editorDom = doc.createElement("div");
    field.append(editorDom);
    doc.body.append(field);

    let focusReads = 0;
    const fakeView = {
      dom: editorDom,
      state: {
        doc: { resolve: () => ({}) },
        selection: { empty: false, head: 0 },
      },
      hasFocus: () => {
        focusReads += 1;
        return true;
      },
      nodeDOM: () => null,
    };

    const viewSpec = plugin.spec.view!(fakeView as never);
    // Resize while hidden must skip draw().
    resizeCb?.([{ target: editorDom } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    expect(focusReads).toBe(0);

    // Unhide triggers one deferred draw().
    vis.setHidden(false);
    // Still does not throw and runs draw path (selection.empty is false so caretLine returns null cleanly).
    expect(field.querySelector(".acpmux-md-caret")).toBeNull();
    viewSpec.destroy?.();
  });
});

describe("hot-path allocation elimination: paint, htmlPreview, htmlPreviewModel, diagrams, richClipboard", () => {
  test("chatSnapshot paint strips blocked tags/handlers, layers theme attrs, and restores scroll incl. end", () => {
    const { dom } = setupDom(
      '<!doctype html><html data-cmux-motion="off" data-glass="on"><body><div id="root"></div><link id="cmux-pane-styles" rel="stylesheet" href="http://localhost/pane.css" data-copy="pane-copy.css"></body></html>',
    );
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & Record<string, unknown>;

    // Layer host theme removes stale look attributes and copies root data-* attributes.
    const stand = doc.createElement("div");
    stand.setAttribute("data-working-look", "old");
    stand.setAttribute("data-keep-me", "yes");
    paintMod.layerHostTheme(stand, doc.documentElement);
    expect(stand.hasAttribute("data-working-look")).toBe(false);
    expect(stand.getAttribute("data-keep-me")).toBe("yes");
    expect(stand.getAttribute("data-cmux-motion")).toBe("off");
    expect(stand.getAttribute("data-glass")).toBe("on");

    // Provide a lightweight CSSStyleSheet stub to exercise paintSnapshot end-to-end.
    class FakeSheet {
      cssRules: Array<{ selectorText: string; cssRules?: Array<{ selectorText: string }> }> = [];
      replaceSync(text: string) {
        if (text.includes("BAD_SHEET")) throw new Error("bad");
        this.cssRules = [
          {
            selectorText: ":root",
            cssRules: [{ selectorText: "body > .ok" }],
          },
        ];
      }
    }
    win.CSSStyleSheet = FakeSheet;
    win[paintSharedMod.SNAPSHOT_THEME_GLOBAL] = "dark";
    Object.defineProperty(win, "innerWidth", { configurable: true, value: 800 });
    Object.defineProperty(win, "innerHeight", { configurable: true, value: 600 });

    const scrollAttr = paintSharedMod.SNAPSHOT_SCROLL_ATTRIBUTE;
    const painted = paintMod.paintSnapshot(doc, {
      v: paintSharedMod.SNAPSHOT_VERSION,
      savedAt: 1,
      width: 800,
      height: 600,
      theme: "dark",
      root: { id: "ignored", onclick: "alert(1)", "data-theme": "dark" },
      body: { onload: "evil()", class: "pane-body" },
      styles: [":root { color: red; }"],
      sheets: [],
      html: `<div class="acpmux-scroll" ${scrollAttr}="12,34"><script>evil()</script><button onclick="boom()" onmouseover="x()">ok</button></div><div class="end-box" ${scrollAttr}="0,5,end"></div>`,
    });
    expect(painted).toBe(true);

    const host = doc.querySelector(paintSharedMod.SNAPSHOT_HOST_TAG)!;
    const shadow = host.shadowRoot!;
    const htmlNode = shadow.querySelector(paintSharedMod.SNAPSHOT_HTML_TAG)!;
    expect(htmlNode.hasAttribute("id")).toBe(false);
    expect(htmlNode.hasAttribute("onclick")).toBe(false);
    expect(htmlNode.getAttribute("data-theme")).toBe("dark");
    expect(shadow.querySelector("script")).toBeNull();
    const btn = shadow.querySelector("button")!;
    expect(btn.hasAttribute("onclick")).toBe(false);
    expect(btn.hasAttribute("onmouseover")).toBe(false);

    // Simulate scroll metrics on .end-box and trigger stylesheet load events to run restoreScroll.
    const scroller = shadow.querySelector<HTMLElement>(".acpmux-scroll")!;
    const endBox = shadow.querySelector<HTMLElement>(".end-box")!;
    Object.defineProperty(endBox, "scrollHeight", { configurable: true, value: 500 });
    Object.defineProperty(endBox, "clientHeight", { configurable: true, value: 200 });
    for (const link of shadow.querySelectorAll("link")) {
      link.dispatchEvent(new dom.window.Event("load"));
    }
    expect(scroller.scrollTop).toBe(12);
    expect(scroller.scrollLeft).toBe(34);
    expect(endBox.scrollTop).toBe(300);
    expect(endBox.scrollLeft).toBe(5);
  });

  test("htmlPreview and htmlPreviewModel sanitize cleanly without per-node array churn", () => {
    setupDom();
    const blocked: Array<[string, string]> = [];
    const frag = htmlPreviewMod.htmlPreview(
      '<custom-wrap><script>x()</script><a href="javascript:alert(1)" aria-label="Go">bad</a><a href="https://example.com" aria-label="Safe"><img src="https://remote.test/a.png" alt="pic"></a></custom-wrap>',
      (src) => (src.startsWith("https://remote.test/") ? "" : src),
      (src, alt) => {
        blocked.push([src, alt]);
        const span = document.createElement("span");
        span.textContent = "blocked";
        return span;
      },
    );
    expect(frag).not.toBeNull();
    const container = document.createElement("div");
    container.append(frag!);
    expect(container.querySelector("script")).toBeNull();
    const anchors = container.querySelectorAll("a");
    expect(anchors.length).toBe(2);
    expect(anchors[0]!.hasAttribute("href")).toBe(false);
    expect(anchors[0]!.getAttribute("aria-label")).toBe("Go");
    expect(anchors[1]!.getAttribute("href")).toBe("https://example.com");
    expect(blocked).toEqual([["https://remote.test/a.png", "pic"]]);

    const docHtml = htmlPreviewModelMod.previewDocument(
      '<script>bad()</script><svg><animateMotion href="#x" /><path d="M0 0" onclick="x()" /></svg><a href="https://evil.test" target="_blank" onclick="y()">out</a><a href="#local" target="_blank">in</a><img src="data:image/png;base64,AA==" srcset="https://evil.test/a.png 2x" />',
      "",
    );
    expect(docHtml).not.toContain("<script");
    expect(docHtml).not.toContain("animatemotion");
    expect(docHtml).not.toContain("onclick");
    expect(docHtml).not.toContain("target=");
    expect(docHtml).not.toContain("srcset");
    expect(docHtml).not.toContain("https://evil.test");
    expect(docHtml).toContain('href="#local"');
    expect(docHtml).toContain("data:image/png;base64,AA==");
  });

  test("cleanSVG sanitizes root and descendants without spreading NodeLists", () => {
    setupDom();
    const svg = diagramsMod.cleanSVG(
      '<svg onload="evil()" viewBox="0 0 10 10"><script><path id="inside-script" /></script><a href="  \t\njavascript:alert(1)" onclick="x()"><rect width="5" height="5" /></a><form action="data:text/html,hi"><input /></form></svg>',
    );
    expect(svg.hasAttribute("onload")).toBe(false);
    expect(svg.querySelector("script")).toBeNull();
    expect(svg.querySelector("form")).toBeNull();
    const link = svg.querySelector("a")!;
    expect(link.hasAttribute("href")).toBe(false);
    expect(link.hasAttribute("onclick")).toBe(false);
    expect(svg.querySelector("rect")).not.toBeNull();
  });

  test("richClipboard handles escaped HTML, mailto links, Docs wrappers, and uneven tables", () => {
    setupDom();
    expect(richClipboardMod.copyHref("mailto:test@example.com")).toBe("mailto:test@example.com");
    expect(richClipboardMod.copyHref("javascript:alert(1)")).toBeUndefined();
    expect(richClipboardMod.markdownHtml("<span>a & b</span>")).toContain("&lt;span&gt;a &amp; b&lt;/span&gt;");

    const md = richClipboardMod.htmlMarkdown(
      '<b style="font-weight:normal"><span style="font-weight:700">Bold</span> and <span style="font-style:italic">Italic</span></b><table><tr><th>A</th><th>B</th></tr><tr><td>x | y</td></tr></table>',
    );
    expect(md).toContain("**Bold** and *Italic*");
    expect(md).toContain("| A | B |\n| --- | --- |\n| x \\| y |  |");
  });
});
