import { afterEach, describe, expect, test } from "bun:test";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { JSDOM } from "jsdom";
import { act, useLayoutEffect, type ReactNode } from "react";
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
  let visState: DocumentVisibilityState = "visible";
  let isHidden = false;
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => visState,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => isHidden,
  });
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
    setHidden(next: boolean) {
      isHidden = next;
      visState = next ? "hidden" : "visible";
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    },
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

describe("Wave 21 zero-shift Combobox resize, ChannelsCard scroll, NewTabPage, and MarkdownFilePane", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("Combobox inline keepHeight tracks split-pane width ResizeObserver in Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { Combobox } = await import("../src/ui/Combobox");

    let listWidth = 320;
    let listHeight = 220;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.getAttribute("role") === "listbox") return makeRect(0, 0, listWidth, listHeight);
      return origRect.call(this);
    };
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.getAttribute("role") === "listbox" ? listWidth : 320;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      await env.restore();
    };

    const many = ["Alpha", "Beta", "Gamma"];
    const few = ["Alpha"];

    act(() => {
      root = createRoot(mount);
      root.render(
        <Combobox
          inline
          keepHeight
          label="Filter"
          suggestions={many}
          onQuery={() => {}}
          onSubmit={() => {}}
          onCancel={() => {}}
        />,
      );
    });

    const listbox = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(listbox).not.toBeNull();
    expect(listbox.style.minHeight).toBe("220px");

    // Narrowing suggestions keeps tallest minHeight (220px) even when natural height drops to 120px.
    listHeight = 120;
    act(() => {
      root!.render(
        <Combobox
          inline
          keepHeight
          label="Filter"
          suggestions={few}
          onQuery={() => {}}
          onSubmit={() => {}}
          onCancel={() => {}}
        />,
      );
    });
    expect(listbox.style.minHeight).toBe("220px");

    // Split-pane width resize (320 -> 460) must NOT mutate minHeight during Phase 1,
    // and in Phase 2 resets tallest so layout re-measures to 120px.
    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let minHeightInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      minHeightInPhase1 = listbox.style.minHeight;
    });

    listWidth = 460;
    act(() => {
      harness.trigger([listbox, probe]);
    });
    expect(minHeightInPhase1).toBe("220px");
    expect(listbox.style.minHeight).toBe("120px");

    // Hidden-tab 0x0 collapse must NOT reset minHeight.
    listWidth = 0;
    listHeight = 0;
    act(() => {
      harness.trigger([listbox]);
    });
    expect(listbox.style.minHeight).toBe("120px");

    // Background window resize while hidden defers reset until visibility returns.
    listWidth = 460;
    listHeight = 96;
    act(() => {
      env.setHidden(true);
      window.dispatchEvent(new window.Event("resize"));
    });
    expect(listbox.style.minHeight).toBe("120px");

    act(() => {
      env.setHidden(false);
    });
    expect(listbox.style.minHeight).toBe("96px");

    stopProbe();
  });

  test("ChannelsCard scrolls into view synchronously in useLayoutEffect before paint when focused", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const { SettingsContext } = await import("../src/pages/settings/context");
    const { ChannelsCard } = await import("../src/pages/settings/components/ChannelsCard");

    let scrolledCount = 0;
    const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      scrolledCount += 1;
    };

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    const channelsState = {
      title: "Channels",
      installed: "2.0.0-nightly.1",
      switch: null,
      labels: {
        you_are_here: "You are here",
        following: "Following",
        kept: "Kept",
        compare: "Compare",
        commit: "Commit",
        release: "Release",
      },
      tracks: [],
    };
    queryClient.setQueryData(["settings", "channels", "nightly"], channelsState);

    const snapshot = {
      connected: true,
      readable: true,
      rows: new Map([["updates.channel", { value: "nightly", default: "nightly", customized: false }]]),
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
      channelsState: async () => channelsState,
      channelsGoBack: async () => null,
      channelsSwitchBuild: async () => null,
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      queryClient.clear();
      HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      await env.restore();
    };

    let scrolledDuringLayout = -1;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        scrolledDuringLayout = scrolledCount;
      });
      return <>{children}</>;
    }

    act(() => {
      root = createRoot(mount);
      root.render(
        <QueryClientProvider client={queryClient}>
          <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
            <LayoutProbe>
              <ChannelsCard focus="channels" />
            </LayoutProbe>
          </SettingsContext.Provider>
        </QueryClientProvider>,
      );
    });

    expect(scrolledDuringLayout).toBe(1);
  });
});
