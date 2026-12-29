import { afterEach, describe, expect, test } from "bun:test";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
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

  test("Combobox re-attaches ResizeObserver when crossing into windowed mode and flushes minHeight reset synchronously", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { Combobox } = await import("../src/ui/Combobox");

    let listWidth = 320;
    let listHeight = 260;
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

    const few = ["Item 1", "Item 2"];
    const many = Array.from({ length: 55 }, (_, i) => `Item ${i + 1}`);

    act(() => {
      root = createRoot(mount);
      root.render(
        <Combobox
          inline
          keepHeight
          label="Items"
          suggestions={few}
          onQuery={() => {}}
          onSubmit={() => {}}
          onCancel={() => {}}
        />,
      );
    });
    const firstList = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(firstList.style.minHeight).toBe("260px");

    // Crossing COMBOBOX_VIRTUAL_AFTER (50) replaces the list DOM node with the virtualized container.
    act(() => {
      root!.render(
        <Combobox
          inline
          keepHeight
          label="Items"
          suggestions={many}
          onQuery={() => {}}
          onSubmit={() => {}}
          onCancel={() => {}}
        />,
      );
    });
    const nextList = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(nextList).not.toBe(firstList);

    // Split-pane resize on the replacement node must flush synchronously (outside act!) before paint.
    listWidth = 480;
    listHeight = 140;
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      harness.trigger([nextList]);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(nextList.style.minHeight).toBe("140px");
  });

  test("NewTabPage omnibar scrolls selected row into view synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    installResizeHarness();
    const { noChat } = await import("../src/gallery/fixtures/acpmux");
    const { NewTabPage } = await import("../src/agent-session/acpmux/NewTabPage");

    const scrolledIds: string[] = [];
    const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      scrolledIds.push(this.id);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      await env.restore();
    };

    const base = noChat();
    const snapshot = {
      ...base,
      sessions: [
        { sessionId: "s-1", displayTitle: "First chat", cwd: "/repo/a", updatedAt: 100 },
        { sessionId: "s-2", displayTitle: "Second chat", cwd: "/repo/b", updatedAt: 90 },
      ],
    };

    await act(async () => {
      root = createRoot(mount);
      root.render(
        <NewTabPage
          snapshot={snapshot as never}
          cwd="/repo/a"
          takeDraft={() => ({ text: "chat", attachments: [] })}
          onSubmit={() => {}}
          onOpenSession={() => {}}
          onShowAll={() => {}}
        />,
      );
      for (let i = 0; i < 10; i += 1) await Promise.resolve();
    });

    const input =
      mount.querySelector<HTMLElement>('[aria-controls="acpmux-omni"]') ??
      mount.querySelector<HTMLElement>('[contenteditable="true"]') ??
      mount.querySelector<HTMLInputElement>("input");
    expect(input).not.toBeNull();

    // Focus the field so the omnibar opens, then step with ArrowDown inside flushSync:
    // useLayoutEffect scrolls the active omnibar row synchronously before paint (passive useEffect would NOT).
    act(() => {
      input!.focus();
      input!.dispatchEvent(new window.FocusEvent("focusin", { bubbles: true }));
    });

    const omniItems = mount.querySelectorAll('[id^="acpmux-omni-"]');
    expect(omniItems.length).toBeGreaterThan(0);

    scrolledIds.length = 0;
    let scrolledBeforePassiveEffect = false;
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        input!.dispatchEvent(
          new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }),
        );
      });
      // flushSync flushes useLayoutEffect synchronously before paint and BEFORE passive useEffect runs.
      scrolledBeforePassiveEffect = scrolledIds.some((id) => id.startsWith("acpmux-omni-"));
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(scrolledBeforePassiveEffect).toBe(true);
    expect(scrolledIds[scrolledIds.length - 1]).toBe("acpmux-omni-0");
    scrolledIds.length = 0;
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        input!.dispatchEvent(
          new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }),
        );
      });
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(scrolledIds[scrolledIds.length - 1]).toBe("acpmux-omni-1");
  });

  test("MarkdownFilePane resets scrollTop and reloads document synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    installResizeHarness();
    const { MarkdownFilePane } = await import("../src/pages/files/MarkdownFilePane");

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      await env.restore();
    };

    const file1 = {
      path: "A.md",
      name: "A.md",
      text: "# File A\n\nFirst content",
      savedText: "# File A\n\nFirst content",
      hash: "h1",
      navSeq: 1,
      loadSeq: 1,
      size: 24,
      binary: false,
      readOnly: true,
      loading: false,
      saving: false,
      dirty: false,
    };
    const file2 = {
      ...file1,
      path: "B.md",
      name: "B.md",
      text: "# File B\n\nSecond content",
      savedText: "# File B\n\nSecond content",
      hash: "h2",
      navSeq: 2,
      loadSeq: 2,
    };
    const reading = { font: "sans" as const, size: 15 as const, width: "68ch" as const };

    let scrollTopDuringLayout = -1;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        const scroller =
          mount.querySelector<HTMLElement>(".md-pane-scroll") ?? mount.querySelector<HTMLElement>('[class*="scroll"]');
        scrollTopDuringLayout = scroller?.scrollTop ?? -1;
      });
      return <>{children}</>;
    }

    await act(async () => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <MarkdownFilePane file={file1} reading={reading} onChange={() => {}} onSave={() => {}} />
        </LayoutProbe>,
      );
    });

    // Wait for async Milkdown editor mount (createMarkdownEditor) to attach editorRef.current.
    for (let i = 0; i < 200 && !mount.querySelector(".ProseMirror"); i += 1) {
      await act(async () => {
        await new Promise<void>((resolve) => queueMicrotask(resolve));
      });
    }
    expect(mount.querySelector(".ProseMirror")).not.toBeNull();

    const scroller =
      mount.querySelector<HTMLElement>(".md-pane-scroll") ?? mount.querySelector<HTMLElement>('[class*="scroll"]');
    expect(scroller).not.toBeNull();
    scroller!.scrollTop = 240;
    scrollTopDuringLayout = -1;

    await act(async () => {
      root!.render(
        <LayoutProbe>
          <MarkdownFilePane file={file2} reading={reading} onChange={() => {}} onSave={() => {}} />
        </LayoutProbe>,
      );
    });

    expect(scrollTopDuringLayout).toBe(0);
  });
});
