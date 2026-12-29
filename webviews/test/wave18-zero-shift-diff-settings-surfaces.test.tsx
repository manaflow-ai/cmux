import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useLayoutEffect, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ROEntry = { target: Element; contentRect: DOMRectReadOnly };
type ResizeHarness = {
  trigger: (targets: Element[]) => void;
};

function makeRect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON() {
      return {};
    },
  } as DOMRect;
}

function installJsdomDom(html = `<div id="root"></div>`) {
  const dom = new JSDOM(`<!doctype html><html><body>${html}</body></html>`, { url: "https://cmux.test/" });
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "ResizeObserver",
    "IntersectionObserver",
    "MutationObserver",
    "Event",
    "CustomEvent",
    "MouseEvent",
    "KeyboardEvent",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
    "getComputedStyle",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
  const w = dom.window as unknown as Record<string, unknown>;
  w.matchMedia = () => ({
    matches: false,
    media: "",
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
    dispatchEvent: () => false,
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  w.requestAnimationFrame = scope.requestAnimationFrame;
  w.cancelAnimationFrame = scope.cancelAnimationFrame;
  w.IntersectionObserver = scope.IntersectionObserver;
  return {
    dom,
    restore: () => teardownDom(saved, { scope }),
  };
}

function installResizeHarness(): ResizeHarness {
  const instances = new Set<{ cb: ResizeObserverCallback; targets: Set<Element> }>();
  class FakeRO {
    private rec: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.rec = { cb, targets: new Set() };
      instances.add(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      instances.delete(this.rec);
    }
  }
  (globalThis as Record<string, unknown>).ResizeObserver = FakeRO;
  (window as unknown as Record<string, unknown>).ResizeObserver = FakeRO;
  return {
    trigger(targets: Element[]) {
      for (const inst of Array.from(instances)) {
        const entries: ROEntry[] = [];
        for (const t of targets) {
          if (inst.targets.has(t)) {
            entries.push({ target: t, contentRect: t.getBoundingClientRect() });
          }
        }
        if (entries.length > 0) {
          inst.cb(entries as unknown as ResizeObserverEntry[], {} as ResizeObserver);
        }
      }
    },
  };
}

describe("Wave 18 zero-shift diff popovers, update scroll edges, RunElsewhere scroll, and BackgroundShelf resize", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("DiffToolbar FileMenuButton positions pre-paint in useLayoutEffect, tracks anchor resize in Phase 2, and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { FileMenuButton } = await import("../src/DiffToolbar");

    Object.defineProperty(window, "innerWidth", { value: 1200, configurable: true });
    Object.defineProperty(window, "innerHeight", { value: 800, configurable: true });

    let buttonRect = makeRect(120, 40, 22, 22);
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("file-header-menu-button")) return buttonRect;
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <FileMenuButton
          label="File options"
          items={[{ id: "copy", icon: "dots", label: "Copy path", onChoose: () => {} }]}
        />,
      );
    });

    const button = mount.querySelector<HTMLButtonElement>(".file-header-menu-button")!;
    // Opening inside flushSync runs useLayoutEffect synchronously before paint (passive useEffect would NOT run!).
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        button.click();
      });
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }

    const menu = document.body.querySelector<HTMLElement>(".file-header-menu");
    expect(menu).not.toBeNull();
    expect(menu!.style.left).toBe("120px");
    expect(menu!.style.top).toBe("68px");

    // Split-pane resize moves the anchor without firing window.resize: Phase 1 must NOT mutate menu.style.left yet.
    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let leftInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      leftInPhase1 = document.body.querySelector<HTMLElement>(".file-header-menu")?.style.left ?? "";
    });

    // Files sidebar resize changes the enclosing container width while the 22x22 button itself stays fixed size.
    buttonRect = makeRect(340, 40, 22, 22);
    act(() => {
      harness.trigger([mount, probe]);
    });
    expect(leftInPhase1).toBe("120px");
    expect(document.body.querySelector<HTMLElement>(".file-header-menu")?.style.left).toBe("340px");

    // Hidden-tab 0x0 collapse from ResizeObserver must NOT snap popover to (8px, 6px).
    buttonRect = makeRect(0, 0, 0, 0);
    act(() => {
      harness.trigger([mount]);
    });
    expect(document.body.querySelector<HTMLElement>(".file-header-menu")?.style.left).toBe("340px");
    expect(document.body.querySelector<HTMLElement>(".file-header-menu")?.style.top).toBe("68px");

    stopProbe();
  });

  test("UpdateReadyHighlights installs scroll-edge attributes synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    installResizeHarness();
    const { UpdateReadyHighlights } = await import("../src/pages/changelog/UpdateSurfaces");
    const { MORE_BELOW_ATTRIBUTE } = await import("../src/scrollers");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;

    const origScrollHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", { configurable: true, get: () => 500 });
    Object.defineProperty(HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 200 });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origScrollHeight) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origScrollHeight);
      if (origClientHeight) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientHeight);
      await env.restore();
    };

    let hasMoreBelowDuringLayout = false;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        const scroller = mount.querySelector<HTMLElement>("[data-cmux-card-scroll]");
        hasMoreBelowDuringLayout = scroller?.hasAttribute(MORE_BELOW_ATTRIBUTE) ?? false;
      });
      return <>{children}</>;
    }

    // Parent useLayoutEffect runs right after child useLayoutEffect and strictly before passive useEffect.
    act(() => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <UpdateReadyHighlights
            data={{
              version: "2.0.0-nightly.3845050428001",
              build: "3845050428001",
              fromVersion: "2.0.0-nightly.3801702344901",
              fromBuild: "3801702344901",
              date: "2026-12-28",
              source: "whatsNew",
              language: "en",
              items: [
                { id: "chat", title: "Zero-shift resize", summary: null, category: "new" },
                { id: "diff", title: "Instant menus", summary: null, category: "improved" },
              ],
              moreCount: 2,
              changelog: { from: "2.0.0-nightly.3801702344901", to: "2.0.0-nightly.3845050428001" },
            }}
            strings={createStrings(table)}
            actions={{ openChangelog: () => undefined }}
          />
        </LayoutProbe>,
      );
    });

    expect(hasMoreBelowDuringLayout).toBe(true);
  });

  test("RunElsewhereBelow auto-scrolls streamed output synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const { RunElsewhereBelow } = await import("../src/agent-session/acpmux/conversation/RunElsewhere");
    const { RunElsewhereContext, RunElsewhereStore } =
      await import("../src/agent-session/acpmux/conversation/runElsewhereModel");

    const store = new RunElsewhereStore();
    store.set("tc-1", {
      phase: "ended",
      machine: "remote-box",
      taskId: "t-1",
      output: "line 1\n",
      exitCode: 0,
      state: "exited",
    });

    let scrollHeight = 220;
    const origScrollHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", { configurable: true, get: () => scrollHeight });
    Object.defineProperty(HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 200 });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origScrollHeight) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origScrollHeight);
      if (origClientHeight) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientHeight);
      await env.restore();
    };

    const runs = {
      store,
      client: {
        plan: async () => ({ eligible: false, machines: [] }),
        start: async () => ({ id: "t-1" }),
        output: async () => ({ data: "", nextByte: 0, state: "exited", exitCode: 0 }),
        stop: async () => ({}),
      },
    };

    let scrollTopDuringLayout = -1;
    function ScrollProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        scrollTopDuringLayout = mount.querySelector<HTMLElement>(".cv-run-elsewhere__output")?.scrollTop ?? -1;
      });
      return <>{children}</>;
    }

    act(() => {
      root = createRoot(mount);
      root.render(
        <RunElsewhereContext.Provider value={runs}>
          <ScrollProbe>
            <RunElsewhereBelow toolCallId="tc-1" command="npm install" />
          </ScrollProbe>
        </RunElsewhereContext.Provider>,
      );
    });

    expect(scrollTopDuringLayout).toBe(220);

    // Append streamed output: child useLayoutEffect must update scrollTop BEFORE parent layout/paint.
    scrollHeight = 250;
    scrollTopDuringLayout = -1;
    act(() => {
      store.set("tc-1", {
        phase: "ended",
        machine: "remote-box",
        taskId: "t-1",
        output: "line 1\nline 2\n",
        exitCode: 0,
        state: "exited",
      });
      root!.render(
        <RunElsewhereContext.Provider value={runs}>
          <ScrollProbe>
            <RunElsewhereBelow toolCallId="tc-1" command="npm install" />
          </ScrollProbe>
        </RunElsewhereContext.Provider>,
      );
    });
    expect(scrollTopDuringLayout).toBe(250);
  });

  test("BackgroundShelf popover tracks card ResizeObserver in Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div class="content"><div class="rows"><div id="root"></div></div></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { SettingsContext } = await import("../src/pages/settings/context");
    const { BackgroundShelf } = await import("../src/pages/settings/components/BackgroundShelf");

    Object.defineProperty(window, "innerWidth", { value: 1200, configurable: true });
    Object.defineProperty(window, "innerHeight", { value: 900, configurable: true });

    let cardRect = makeRect(80, 100, 520, 180);
    let trigRect = makeRect(80, 240, 120, 32);
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("rows")) return cardRect;
      if (this.classList.contains("content")) return makeRect(0, 0, 1200, 900);
      if (this.classList.contains("bg-more-btn")) return trigRect;
      return origRect.call(this);
    };

    const snapshot = {
      connected: true,
      readable: true,
      rows: new Map([
        ["background", { value: "none", default: "none", customized: false }],
        ["background.opacity", { value: 1, default: 1, customized: false }],
      ]),
      host: { backdrops: [], derived: {} },
    };
    const fakeStore = {
      subscribe: () => () => {},
      getSnapshot: () => snapshot,
      subscribeLive: () => () => {},
      liveValue: () => undefined,
      setValue: () => {},
      preview: () => {},
      clearPreview: () => {},
    };

    const mount = document.getElementById("root")!;
    const card = document.querySelector<HTMLElement>(".rows")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
          <BackgroundShelf />
        </SettingsContext.Provider>,
      );
    });

    const viewMore = mount.querySelector<HTMLButtonElement>(".bg-more-btn") ?? undefined;
    expect(viewMore).toBeDefined();

    act(() => {
      viewMore!.click();
    });

    const pop = document.body.querySelector<HTMLElement>(".bg-popover");
    expect(pop).not.toBeNull();
    expect(pop!.style.width).toBe("520px");

    // Split-pane resize changes card width without window.resize: ResizeObserver must update popover width in Phase 2!
    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let widthInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      widthInPhase1 = document.body.querySelector<HTMLElement>(".bg-popover")?.style.width ?? "";
    });

    cardRect = makeRect(80, 100, 640, 180);
    act(() => {
      harness.trigger([card, probe]);
    });
    expect(widthInPhase1).toBe("520px");
    expect(document.body.querySelector<HTMLElement>(".bg-popover")?.style.width).toBe("640px");

    // Hidden-tab 0x0 collapse must NOT collapse popover width/left to 0!
    cardRect = makeRect(0, 0, 0, 0);
    trigRect = makeRect(0, 0, 0, 0);
    act(() => {
      harness.trigger([card]);
    });
    expect(document.body.querySelector<HTMLElement>(".bg-popover")?.style.width).toBe("640px");

    stopProbe();
  });
});
