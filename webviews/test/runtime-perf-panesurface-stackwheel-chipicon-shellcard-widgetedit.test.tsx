import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

function setupDom() {
  const dom = new JSDOM('<!doctype html><html><head></head><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  let hidden = false;
  Object.defineProperty(win.document, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    localStorage: win.localStorage,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as [string, boolean, unknown]);
  Object.assign(scope, replacements);

  const setHidden = (next: boolean) => {
    hidden = next;
    win.document.dispatchEvent(new win.Event("visibilitychange"));
  };
  return { dom, saved, setHidden };
}

describe("Wave 4Y parked-tab hibernation", () => {
  test("paneSurface hibernates useEscapeToDismiss keydown listener while hidden and scans surfaces without spread", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let keyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { escapeSurfaceOpen, useEscapeToDismiss } = await importWithDom(
        () => import("../src/agent-session/acpmux/paneSurface"),
      );
      expect(escapeSurfaceOpen(doc)).toBe(false);
      const menu = doc.createElement("div");
      menu.setAttribute("role", "menu");
      doc.body.appendChild(menu);
      expect(escapeSurfaceOpen(doc)).toBe(true);
      menu.remove();

      let dismissed = 0;
      function Probe() {
        useEscapeToDismiss(true, () => (dismissed += 1));
        return createElement("div");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      await Promise.resolve();
      expect(dismissed).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      await Promise.resolve();
      expect(dismissed).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("stackWheel hibernates blocking wheel listener while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const stack = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(stack);
    let wheelListeners = 0;
    const origAdd = stack.addEventListener.bind(stack);
    const origRemove = stack.removeEventListener.bind(stack);
    stack.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof stack.addEventListener;
    stack.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof stack.removeEventListener;

    try {
      const { installStackWheel } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/stackWheel"),
      );
      const stop = installStackWheel(stack);
      expect(wheelListeners).toBe(1);

      setHidden(true);
      expect(wheelListeners).toBe(0);

      setHidden(false);
      expect(wheelListeners).toBe(1);

      stop();
      expect(wheelListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("modelChipIcon hibernates storage listener while hidden and syncs on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let storageListeners = 0;
    const origAdd = globalThis.addEventListener;
    const origRemove = globalThis.removeEventListener;
    (globalThis as unknown as { addEventListener: unknown }).addEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners += 1;
      return origAdd?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };
    (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners -= 1;
      return origRemove?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };

    try {
      const { useModelChipIcon } = await importWithDom(() => import("../src/agent-session/acpmux/modelChipIcon"));
      function Probe() {
        return createElement("div", null, useModelChipIcon() ? "on" : "off");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("on");

      setHidden(true);
      expect(storageListeners).toBe(0);
      dom.window.localStorage.setItem("cmux.acpmux.modelChipIcon", "off");
      expect(host.textContent).toBe("on");

      act(() => setHidden(false));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("off");

      dom.window.localStorage.removeItem("cmux.acpmux.modelChipIcon");
      act(() => root.unmount());
      expect(storageListeners).toBe(0);
    } finally {
      (globalThis as unknown as { addEventListener: unknown }).addEventListener = origAdd;
      (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = origRemove;
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("shellCard hibernates cmux-theme listener while hidden and catches up on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & { cmuxTheme?: { current?: { variables?: Record<string, string> } } };
    let themeListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { useShellCardHeaderHeight } = await importWithDom(
        () => import("../src/agent-session/acpmux/header/shellCard"),
      );
      function Probe() {
        return createElement("div", null, String(useShellCardHeaderHeight()));
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(themeListeners).toBe(1);
      expect(host.textContent).toBe("0");

      setHidden(true);
      expect(themeListeners).toBe(0);
      win.cmuxTheme = { current: { variables: { "--cmux-card-header-height": "36px" } } };
      expect(host.textContent).toBe("0");

      act(() => setHidden(false));
      expect(themeListeners).toBe(1);
      expect(host.textContent).toBe("36");

      act(() => root.unmount());
      expect(themeListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("widgetEditingModel hibernates Escape keydown listener while hidden and compares moveEdit without join", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let keyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { moveEdit, useWidgetEditing } = await importWithDom(
        () => import("../src/agent-session/acpmux/newtab/widgetEditingModel"),
      );
      expect(moveEdit(["a", "b"], ["a", "b"], "a")).toBeUndefined();
      expect(moveEdit(["a", "b"], ["b", "a"], "b")).toEqual({ op: "move", instance: "b", before: "a" });

      function Probe() {
        const { editing } = useWidgetEditing(true);
        return createElement("div", null, editing ? "edit" : "view");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);
      expect(host.textContent).toBe("edit");

      setHidden(true);
      expect(keyListeners).toBe(0);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      expect(host.textContent).toBe("edit");

      setHidden(false);
      expect(keyListeners).toBe(1);
      act(() => {
        doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      });
      expect(host.textContent).toBe("view");
      expect(keyListeners).toBe(0);

      act(() => root.unmount());
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("readerWheel hibernates capture passive wheel listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const scroller = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(scroller);
    let wheelListeners = 0;
    const origAdd = scroller.addEventListener.bind(scroller);
    const origRemove = scroller.removeEventListener.bind(scroller);
    scroller.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof scroller.addEventListener;
    scroller.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof scroller.removeEventListener;

    try {
      const { hideOnReaderWheel } = await importWithDom(
        () => import("../src/agent-session/acpmux/threadMinimap/readerWheel"),
      );
      let hides = 0;
      const stop = hideOnReaderWheel(scroller, () => (hides += 1));
      expect(wheelListeners).toBe(1);

      setHidden(true);
      expect(wheelListeners).toBe(0);
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20 }));
      expect(hides).toBe(0);

      setHidden(false);
      expect(wheelListeners).toBe(1);
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20 }));
      expect(hides).toBe(1);

      stop();
      expect(wheelListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("hoverSurface onHoverSurfaceOpen hibernates custom event listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let hoverListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux:hover-surface-open") hoverListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux:hover-surface-open") hoverListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { announceHoverSurface, onHoverSurfaceOpen } = await importWithDom(() => import("../src/ui/hoverSurface"));
      const el = doc.createElement("div");
      let opens = 0;
      const stop = onHoverSurfaceOpen(doc, () => (opens += 1));
      expect(hoverListeners).toBe(1);

      setHidden(true);
      expect(hoverListeners).toBe(0);
      announceHoverSurface(el);
      expect(opens).toBe(0);

      setHidden(false);
      expect(hoverListeners).toBe(1);
      announceHoverSurface(el);
      expect(opens).toBe(1);

      stop();
      expect(hoverListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("dismissedFailures hibernates storage listener while hidden and syncs on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let storageListeners = 0;
    const origAdd = globalThis.addEventListener;
    const origRemove = globalThis.removeEventListener;
    (globalThis as unknown as { addEventListener: unknown }).addEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners += 1;
      return origAdd?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };
    (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners -= 1;
      return origRemove?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };

    try {
      const { useFailureDismissed } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/dismissedFailures"),
      );
      function Probe() {
        return createElement("div", null, useFailureDismissed("c1", "r1") ? "yes" : "no");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("no");

      setHidden(true);
      expect(storageListeners).toBe(0);
      dom.window.localStorage.setItem("cmux.agent.dismissedFailures", JSON.stringify(["c1:r1"]));
      expect(host.textContent).toBe("no");

      act(() => setHidden(false));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("yes");

      dom.window.localStorage.removeItem("cmux.agent.dismissedFailures");
      act(() => root.unmount());
      expect(storageListeners).toBe(0);
    } finally {
      (globalThis as unknown as { addEventListener: unknown }).addEventListener = origAdd;
      (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = origRemove;
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4Y hot-path allocation & ??= equivalence", () => {
  test("editor/syntax SyntaxEngine initializes highlighter once without ??=", async () => {
    const { SyntaxEngine } = await import("../src/pages/editor/syntax");
    let created = 0;
    const engine = new SyntaxEngine(
      {
        bundledLanguages: {},
        bundledThemes: {},
        extensionMap: { ts: "typescript" },
        createHighlighter: async () => {
          created += 1;
          return { loadLanguage: async () => {}, loadTheme: async () => {} } as never;
        },
      },
      Promise.resolve([]),
    );
    await Promise.all([engine.getHighlighter(), engine.getHighlighter()]);
    expect(created).toBe(1);
  });

  test("ui/pageLoops counts running infinite animations in a single pass without ??=", async () => {
    const { dom, saved } = setupDom();
    try {
      const { installPageLoops, pageLoops } = await importWithDom(() => import("../src/ui/pageLoops"));
      (dom.window.document as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [
        {
          playState: "running",
          animationName: "spin",
          effect: { getComputedTiming: () => ({ iterations: Infinity }), target: dom.window.document.body },
        },
        {
          playState: "paused",
          animationName: "idle",
          effect: { getComputedTiming: () => ({ iterations: Infinity }), target: dom.window.document.body },
        },
      ];
      installPageLoops(dom.window.document);
      const result = pageLoops(dom.window.document);
      expect(result.animations).toHaveLength(1);
      expect(result.animations[0]!.animationName).toBe("spin");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("promptSurface uses zero-regex deviceName and shared empty meta without ??=", async () => {
    const { deviceName, promptSurfaceMeta, setPromptSurfaces } =
      await import("../src/agent-session/acpmux/surfaces/promptSurface");
    expect(deviceName("Mozilla/5.0 (iPhone; CPU iPhone OS)")).toBe("iPhone");
    expect(deviceName("Mozilla/5.0 (Macintosh; Intel Mac OS X)", 5)).toBe("iPad");
    expect(deviceName("Mozilla/5.0 (Macintosh; Intel Mac OS X)", 0)).toBe("Mac");
    expect(deviceName("Mozilla/5.0 (X11; Linux x86_64)")).toBe("Web");

    setPromptSurfaces(false);
    expect(promptSurfaceMeta()).toBe(promptSurfaceMeta());
    setPromptSurfaces(true);
    const meta = promptSurfaceMeta();
    expect("surface" in meta && meta.surface.kind).toBe("app");
    setPromptSurfaces(false);
  });

  test("home-channels/paneStrings and nativeSessionInfoLoader export loaders cleanly without ??=", async () => {
    const ps = await import("../src/pages/home-channels/paneStrings");
    const ns = await import("../src/agent-session/acpmux/session-info/native/nativeSessionInfoLoader");
    expect(typeof ps.ensurePaneStrings).toBe("function");
    expect(typeof ns.loadNativeSessionInfo).toBe("function");
  });

  test("startFailure formats causes and detects prose without split or filter chains", async () => {
    const { startFailureCause } = await import("../src/agent-session/acpmux/startFailure");
    expect(
      startFailureCause({
        message: "boom",
        detail: "bad arg",
        code: "E_FAIL",
        reason: "denied",
        errorKind: "policy",
        method: "start",
      }),
    ).toBe("bad arg (code E_FAIL, reason denied, kind policy, method start)");
    const err = new Error("spawn failed");
    Object.assign(err, { code: 42, detail: "spawn failed" });
    expect(startFailureCause(err)).toBe("spawn failed (code 42)");
  });
});
