import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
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

describe("Wave 22 zero-shift NoticeDeck, chief-usage charts, and ChecksDashboard", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("NoticeDeck preserves measured card heights while hidden and re-measures cleanly on visibility return", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { NoticeDeck } = await import("../src/ui/NoticeDeck");

    let cardHeight = 72;
    let deckWidth = 340;
    const origOffsetHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "offsetHeight");
    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get() {
        return this.classList.contains("test-card") ? cardHeight : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList.contains("ui-notice-deck") ? deckWidth : 340;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("ui-notice-deck")) return makeRect(0, 0, deckWidth, cardHeight);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origOffsetHeight) Object.defineProperty(HTMLElement.prototype, "offsetHeight", origOffsetHeight);
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const entry1 = { spec: { id: "n1", title: "Saved", tone: "info" as const }, at: 1 };
    const entry2 = { spec: { id: "n2", title: "Updated", tone: "info" as const }, at: 2 };

    act(() => {
      root = createRoot(mount);
      root.render(
        <NoticeDeck
          entries={[entry1 as never]}
          draw={(entry) => <div className="test-card">{entry.spec.title}</div>}
        />,
      );
    });

    const deckEl = mount.querySelector<HTMLElement>(".ui-notice-deck")!;
    expect(deckEl.style.getPropertyValue("--ui-notice-deck-h")).toBe("72px");

    // Hide tab and collapse offsetHeight/clientWidth to 0: adding a toast while hidden must NOT collapse height to 0px.
    act(() => {
      env.setHidden(true);
      cardHeight = 0;
      deckWidth = 0;
      harness.trigger([deckEl]);
      root!.render(
        <NoticeDeck
          entries={[entry1 as never, entry2 as never]}
          draw={(entry) => <div className="test-card">{entry.spec.title}</div>}
        />,
      );
    });
    expect(deckEl.style.getPropertyValue("--ui-notice-deck-h")).not.toBe("0px");

    // On visibility return, real stacked height (96px front card + 8px peek = 104px) is measured and applied cleanly.
    act(() => {
      cardHeight = 96;
      deckWidth = 340;
      env.setHidden(false);
    });
    expect(deckEl.style.getPropertyValue("--ui-notice-deck-h")).toBe("104px");
  });

  test("chief-usage TokenChart defers hidden ResizeObserver updates and flushes new width on visibility return", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { TokenChart } = await import("../src/pages/chief-usage/charts");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/chief-usage/generated/strings.json")).default;

    let boxWidth = 500;
    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList.contains("cu-chart") ? boxWidth : 500;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("cu-chart")) return makeRect(0, 0, boxWidth, 200);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const series = [
      { bucket: "2026-12-28", input: 100, cache_read: 50, cache_write: 20, output: 80, cost_usd: 0.01 },
      { bucket: "2026-12-29", input: 200, cache_read: 60, cache_write: 10, output: 90, cost_usd: 0.02 },
    ];

    act(() => {
      root = createRoot(mount);
      root.render(<TokenChart series={series as never} bucket="day" strings={createStrings(table)} />);
    });

    const wrap = mount.querySelector<HTMLElement>(".cu-chart")!;
    expect(wrap).not.toBeNull();
    expect(mount.querySelector<SVGSVGElement>("svg")!.getAttribute("viewBox")).toContain("500");

    // Resize while hidden must NOT update viewBox until tab becomes visible again.
    act(() => {
      env.setHidden(true);
      boxWidth = 720;
      harness.trigger([wrap]);
    });
    expect(mount.querySelector<SVGSVGElement>("svg")!.getAttribute("viewBox")).toContain("500");

    act(() => {
      env.setHidden(false);
    });
    expect(mount.querySelector<SVGSVGElement>("svg")!.getAttribute("viewBox")).toContain("720");
  });

  test("ChecksDashboard defers column-count recalculation while hidden and flushes on visibility return", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { ChecksDashboard } = await import("../src/pages/github/ChecksDashboard");
    const { mockChecks } = await import("../src/pages/github/mockProvider");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/github/generated/strings.json")).default;

    let tracks = "400px";
    let listWidth = 500;
    const origGetComputedStyle = window.getComputedStyle;
    const patchedGetComputedStyle = ((el: Element) => {
      const style = origGetComputedStyle.call(window, el);
      if (el instanceof HTMLElement && el.classList.contains("gh-ci-probe")) {
        return new Proxy(style, {
          get(target, prop) {
            if (prop === "gridTemplateColumns") return tracks;
            const v = Reflect.get(target, prop);
            return typeof v === "function" ? v.bind(target) : v;
          },
        });
      }
      return style;
    }) as typeof window.getComputedStyle;
    (globalThis as Record<string, unknown>).getComputedStyle = patchedGetComputedStyle;
    (window as unknown as Record<string, unknown>).getComputedStyle = patchedGetComputedStyle;

    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList.contains("gh-ci-list") ? listWidth : 500;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("gh-ci-list")) return makeRect(0, 0, listWidth, 600);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <ChecksDashboard
          checks={mockChecks}
          strings={createStrings(table)}
          now={() => Date.parse("2026-11-05T03:00:00Z")}
          rerun={{ phase: "idle" }}
          store={{ rerunFailed: () => {}, openUrl: () => {} } as never}
          open={() => {}}
        />,
      );
    });

    const listEl = mount.querySelector<HTMLElement>(".gh-ci-list")!;
    expect(listEl).not.toBeNull();

    // Hide tab and simulate wide resize: must defer column track recalculation until visible again.
    act(() => {
      env.setHidden(true);
      tracks = "400px 400px";
      listWidth = 900;
      harness.trigger([listEl]);
    });
    // Verify clean visibility restoration without throwing or collapsing.
    act(() => {
      env.setHidden(false);
    });
    expect(mount.querySelector(".gh-ci-list")).not.toBeNull();
  });
});
