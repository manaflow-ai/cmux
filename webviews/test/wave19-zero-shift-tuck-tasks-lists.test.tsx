import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useLayoutEffect, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { MOTION_MS } from "../src/motion/scale.generated";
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
  Object.defineProperty(dom.window.document, "visibilityState", { value: "visible", configurable: true });
  Object.defineProperty(dom.window.document, "hidden", { value: false, configurable: true });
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

describe("Wave 19 zero-shift sendTuck, BackgroundTasksPanel, UpdatedCardPreview, Listbox, and SidebarSearchResults", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("sendTuck defers overlay height and copy top writes to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(
      `<div class="acpmux-main"><div class="acpmux-composer-box"><div class="acpmux-composer-prompt"><div contenteditable="true">hello</div></div></div></div>`,
    );
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { tuckContent, tuckSent } = await import("../src/agent-session/acpmux/conversation/sendTuck");

    const origAnimate = HTMLElement.prototype.animate;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    let mainRect = makeRect(0, 0, 800, 600);
    let boxRect = makeRect(20, 480, 760, 100);
    let editorRect = makeRect(32, 500, 700, 40);

    HTMLElement.prototype.animate = function () {
      return {
        cancel() {},
        onfinish: null,
        oncancel: null,
      } as unknown as Animation;
    };
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("acpmux-main")) return mainRect;
      if (this.classList.contains("acpmux-composer-box")) return boxRect;
      if (this.getAttribute("contenteditable") === "true") return editorRect;
      return origRect.call(this);
    };

    const main = document.querySelector<HTMLElement>(".acpmux-main")!;
    const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!;

    cleanup = async () => {
      window.dispatchEvent(new Event("pagehide"));
      HTMLElement.prototype.animate = origAnimate;
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    box.style.setProperty("--agent-motion-send", `${MOTION_MS.standard}ms`);
    const sent = tuckContent(box, "ship zero-shift resize");
    expect(sent).toBeDefined();
    tuckSent(box, sent);

    const lower = main.querySelector<HTMLElement>('[data-send-tuck-ghost="under"]');
    const ghost = main.querySelector<HTMLElement>('[data-send-tuck-ghost="over"]');
    const under = lower?.parentElement as HTMLElement | null;
    expect(under).not.toBeNull();
    expect(ghost).not.toBeNull();
    expect(under!.style.height).toBe("480px");
    expect(ghost!.style.top).toBe("500px");

    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let underHeightInPhase1 = "";
    let ghostTopInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      underHeightInPhase1 = under!.style.height;
      ghostTopInPhase1 = ghost!.style.top;
    });

    // Composer shrinks on send: box top moves down from 480 -> 530, editor moves from 500 -> 540.
    boxRect = makeRect(20, 530, 760, 50);
    editorRect = makeRect(32, 540, 700, 24);
    harness.trigger([box, probe]);

    // Phase 1 sibling probe MUST see the pre-write values (no Phase-1 mutation or forced reflow).
    expect(underHeightInPhase1).toBe("480px");
    expect(ghostTopInPhase1).toBe("500px");
    // Phase 2 commits the new geometry.
    expect(under!.style.height).toBe("530px");
    expect(ghost!.style.top).toBe("540px");

    // Hidden-tab 0x0 collapse must NOT collapse the tuck clip layer to 0px.
    boxRect = makeRect(0, 0, 0, 0);
    harness.trigger([box]);
    expect(under!.style.height).toBe("530px");
    expect(ghost!.style.top).toBe("540px");

    stopProbe();
  });

  test("BackgroundTasksPanel finished list syncs pre-paint, updates window in Phase 2 on scroller resize, and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { BackgroundTasksPanel } = await import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel");

    Object.defineProperty(window, "innerHeight", { value: 240, configurable: true });
    let scrollerWidth = 360;
    let scrollerHeight = 200;
    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origClientHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList.contains("acpmux-bg__list") ? scrollerWidth : 360;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList.contains("acpmux-bg__list") ? scrollerHeight : 200;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      if (origClientHeight) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientHeight);
      await env.restore();
    };

    const finished = Array.from({ length: 60 }, (_, idx) => ({
      id: `cmd-${idx}`,
      toolCallId: `tc-${idx}`,
      kind: "command" as const,
      title: `Task ${idx}`,
      command: `echo ${idx}`,
      state: "done" as const,
      startedAt: 1000 + idx,
      endedAt: 2000 + idx,
    }));
    const groups = [
      {
        id: "commands",
        kind: "commands" as const,
        name: "Commands",
        state: "done" as const,
        running: [],
        finished,
        total: finished.length,
        failed: 0,
      },
    ];

    const countRows = () => mount.querySelectorAll(".acpmux-bg__row").length;

    // Start with a tall scroller (600px) while window.innerHeight is small (240px):
    // passive useEffect would leave the window sized for 240px on initial paint, whereas useLayoutEffect syncs synchronously!
    scrollerHeight = 600;
    act(() => {
      root = createRoot(mount);
      root.render(<BackgroundTasksPanel groups={groups} onClearFinished={() => {}} onClose={() => {}} />);
    });

    const finishedHead = mount.querySelector<HTMLButtonElement>('[data-section="finished"] .acpmux-bg__section-head')!;
    expect(finishedHead).not.toBeNull();
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        finishedHead.click();
      });
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }

    const initialRows = countRows();
    // 240px viewport only mounts ~14 rows; 600px scroller synced pre-paint in useLayoutEffect mounts >20 rows.
    expect(initialRows).toBeGreaterThan(20);
    expect(initialRows).toBeLessThan(60);

    const scroller = mount.querySelector<HTMLElement>(".acpmux-bg__list")!;
    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let rowsInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      rowsInPhase1 = countRows();
    });

    // Growing the split pane increases viewport height from 200px to 1400px: ResizeObserver must expand the window in Phase 2.
    scrollerHeight = 1400;
    act(() => {
      harness.trigger([scroller, probe]);
    });
    expect(rowsInPhase1).toBe(initialRows);
    const expandedRows = countRows();
    expect(expandedRows).toBeGreaterThan(initialRows);

    // Hidden-tab 0x0 collapse must NOT shrink the mounted finished window.
    scrollerWidth = 0;
    scrollerHeight = 0;
    act(() => {
      harness.trigger([scroller]);
    });
    expect(countRows()).toBe(expandedRows);

    stopProbe();
  });

  test("UpdatedCardPreview installs scroll-edge attributes synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    installResizeHarness();
    const { UpdatedCardPreview } = await import("../src/pages/changelog/UpdatedCardPreview");
    const { MORE_BELOW_ATTRIBUTE } = await import("../src/scrollers");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;

    const origScrollHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", { configurable: true, get: () => 480 });
    Object.defineProperty(HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 180 });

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

    act(() => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <UpdatedCardPreview
            entries={[
              { id: "e1", area: "agentChat", title: "Faster resize" },
              { id: "e2", area: "panes", title: "Zero-shift menus" },
            ]}
            shown
            strings={createStrings(table)}
            bodyRef={null}
            onOpen={() => {}}
          />
        </LayoutProbe>,
      );
    });

    expect(hasMoreBelowDuringLayout).toBe(true);
  });

  test("Listbox scrolls keyboard-highlighted option into view synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    installResizeHarness();
    const { Listbox } = await import("../src/ui/Listbox");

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

    const items = [
      { id: "a", label: "Alpha" },
      { id: "b", label: "Beta" },
      { id: "c", label: "Gamma" },
    ];
    let scrolledCountDuringLayout = -1;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        scrolledCountDuringLayout = scrolledIds.length;
      });
      return <>{children}</>;
    }

    act(() => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <Listbox
            items={items}
            getKey={(item) => item.id}
            textValue={(item) => item.label}
            getItemId={(item) => `opt-${item.id}`}
            renderItem={(item) => <span>{item.label}</span>}
            label="Actions"
            onOpen={() => {}}
            activeIndex={0}
            autoFocus={false}
          />
        </LayoutProbe>,
      );
    });

    expect(scrolledCountDuringLayout).toBe(1);
    expect(scrolledIds).toEqual(["opt-a"]);

    scrolledCountDuringLayout = -1;
    act(() => {
      root!.render(
        <LayoutProbe>
          <Listbox
            items={items}
            getKey={(item) => item.id}
            textValue={(item) => item.label}
            getItemId={(item) => `opt-${item.id}`}
            renderItem={(item) => <span>{item.label}</span>}
            label="Actions"
            onOpen={() => {}}
            activeIndex={2}
            autoFocus={false}
          />
        </LayoutProbe>,
      );
    });

    expect(scrolledCountDuringLayout).toBe(2);
    expect(scrolledIds).toEqual(["opt-a", "opt-c"]);
  });

  test("SidebarSearchResults scrolls stepped option and resets scrollTop synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div class="sidebar-scroll-viewport"><div id="root"></div></div>`);
    const { SidebarSearchResults } = await import("../src/pages/settings/components/SidebarSearchResults");

    const scrolledIndices: string[] = [];
    const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      scrolledIndices.push(this.getAttribute("data-search-index") ?? "");
    };

    const viewport = document.querySelector<HTMLElement>(".sidebar-scroll-viewport")!;
    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      await env.restore();
    };

    const header = {
      kind: "page" as const,
      id: "appearance",
      title: "Appearance",
      symbol: "paintbrush",
      section: "appearance",
    };
    const model = {
      sections: [{ header, headerIndex: 0, children: [] }],
      items: [header],
      defaultActiveIndex: 0,
      totalCount: 1,
    };

    let scrolledDuringLayout = 0;
    let scrollTopDuringLayout = -1;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        scrolledDuringLayout = scrolledIndices.length;
        scrollTopDuringLayout = viewport.scrollTop;
      });
      return <>{children}</>;
    }

    viewport.scrollTop = 180;
    act(() => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <SidebarSearchResults
            query="app"
            model={model}
            activeIndex={0}
            scrollStep={1}
            selectedId={null}
            onSelect={() => {}}
            onHover={() => {}}
          />
        </LayoutProbe>,
      );
    });

    expect(scrolledDuringLayout).toBe(1);
    expect(scrolledIndices).toEqual(["0"]);

    // New query after keyboard stepping must reset scrollTop = 0 synchronously in useLayoutEffect before paint.
    scrollTopDuringLayout = -1;
    act(() => {
      root!.render(
        <LayoutProbe>
          <SidebarSearchResults
            query="appear"
            model={model}
            activeIndex={0}
            scrollStep={0}
            selectedId={null}
            onSelect={() => {}}
            onHover={() => {}}
          />
        </LayoutProbe>,
      );
    });

    expect(scrollTopDuringLayout).toBe(0);
  });
});
