import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { HatQuestions, type HatQuestionActions } from "../src/agent-session/acpmux/question/HatQuestions";
import type { HatQuestion } from "../src/agent-session/acpmux/question/hatModel";
import { WindowedRows } from "../src/agent-session/acpmux/session-info/WindowedRows";
import { StatusIsland, type StatusIslandActions } from "../src/agent-session/acpmux/statusIsland/StatusIsland";
import type { IslandState } from "../src/agent-session/acpmux/statusIsland/model";
import { AppsPage } from "../src/pages/apps/AppsPage";
import generatedStrings from "../src/pages/apps/generated/strings.json";
import { MockAppsProvider, storeApps } from "../src/pages/apps/mockProvider";
import { AppsStore } from "../src/pages/apps/store";
import type { Strings } from "../src/pages/shared/i18n";

const scope = globalThis as Record<string, unknown>;
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "Event",
  "KeyboardEvent",
  "FocusEvent",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "getComputedStyle",
  "matchMedia",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | null = null;
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let saved: Array<[string, boolean, unknown]> = [];
let activeStore: AppsStore | null = null;
let hiddenFlag = false;

type ObservedRecord = {
  observer: ResizeObserver;
  callback: ResizeObserverCallback;
  targets: Set<Element>;
};
const observedRecords = new Set<ObservedRecord>();

function makeMockResizeObserver(): typeof ResizeObserver {
  return class MockResizeObserver implements ResizeObserver {
    private readonly record: ObservedRecord;
    constructor(callback: ResizeObserverCallback) {
      this.record = { observer: this, callback, targets: new Set() };
      observedRecords.add(this.record);
    }
    observe(target: Element) {
      this.record.targets.add(target);
    }
    unobserve(target: Element) {
      this.record.targets.delete(target);
    }
    disconnect() {
      this.record.targets.clear();
      observedRecords.delete(this.record);
    }
  };
}

function fireResize(target: Element, width: number, height: number) {
  const entry = {
    target,
    contentRect: { width, height, top: 0, left: 0, right: width, bottom: height, x: 0, y: 0, toJSON: () => ({}) },
    borderBoxSize: [{ blockSize: height, inlineSize: width }],
    contentBoxSize: [{ blockSize: height, inlineSize: width }],
    devicePixelContentBoxSize: [{ blockSize: height, inlineSize: width }],
  } as unknown as ResizeObserverEntry;
  for (const record of Array.from(observedRecords)) {
    if (record.targets.has(target)) {
      record.callback([entry], record.observer);
    }
  }
}

function setDocumentHidden(doc: Document, hidden: boolean) {
  hiddenFlag = hidden;
  doc.dispatchEvent(new dom!.window.Event("visibilitychange"));
}

function rectOf(width: number, height: number, top = 0, left = 0): DOMRect {
  return {
    width,
    height,
    top,
    left,
    right: left + width,
    bottom: top + height,
    x: left,
    y: top,
    toJSON: () => ({}),
  } as DOMRect;
}

const en = (generatedStrings as Record<string, Record<string, string>>).en!;
const appsStrings: Strings = {
  language: "en",
  t: (key) => en[key] ?? key,
  format: (key, ...args) => args.reduce((text, arg) => text.replace("%@", arg), en[key] ?? key),
};

beforeEach(() => {
  hiddenFlag = false;
  observedRecords.clear();
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 400 });
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent() {
        return false;
      },
    }),
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    ResizeObserver: makeMockResizeObserver(),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    getComputedStyle: win.getComputedStyle.bind(win),
    matchMedia: win.matchMedia.bind(win),
    localStorage: win.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = GLOBALS.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
  container = win.document.createElement("div");
  win.document.body.appendChild(container);
  root = createRoot(container);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = null;
  container?.remove();
  container = null;
  activeStore?.stop();
  activeStore = null;
  await settleReact();
  dom?.window.close();
  dom = null;
  observedRecords.clear();
  for (const [key, existed, value] of saved) {
    if (existed) scope[key] = value;
    else delete scope[key];
  }
  saved = [];
});

describe("Wave 32 hidden-tab resize flushSync guards", () => {
  test("WindowedRows defers hidden-tab scroller resizes and reconciles on visibility restore", async () => {
    let winHeight = 200;
    Object.defineProperty(dom!.window, "innerHeight", { configurable: true, get: () => winHeight });
    let scrollerHeight = 160;
    const scroller = dom!.window.document.createElement("div");
    scroller.style.overflowY = "auto";
    scroller.getBoundingClientRect = () => rectOf(320, scrollerHeight, 0, 0);
    container!.appendChild(scroller);
    const listRoot = createRoot(scroller);
    const listRef = { current: null as HTMLUListElement | null };

    const items = Array.from({ length: 200 }, (_, i) => i);
    await act(async () => {
      listRoot.render(
        <ul
          ref={(el) => {
            listRef.current = el;
          }}
        >
          <WindowedRows
            items={items}
            render={(index) => (
              <li key={index} data-row={index}>
                Row {index}
              </li>
            )}
          />
        </ul>,
      );
    });

    const firstRow = scroller.querySelector("li[data-row]") as HTMLElement;
    expect(firstRow).toBeTruthy();
    firstRow.getBoundingClientRect = () => rectOf(320, 24, 0, 0);

    const initialCount = scroller.querySelectorAll("li[data-row]").length;

    // Hide the tab and expand the viewport & scroller dramatically: no hidden-tab flushSync range expansion.
    setDocumentHidden(dom!.window.document, true);
    winHeight = 1200;
    scrollerHeight = 1200;
    await act(async () => {
      fireResize(scroller, 320, scrollerHeight);
    });
    expect(scroller.querySelectorAll("li[data-row]").length).toBe(initialCount);

    // Returning to visible reconciles synchronously on visibilitychange.
    await act(async () => {
      setDocumentHidden(dom!.window.document, false);
    });
    expect(scroller.querySelectorAll("li[data-row]").length).toBeGreaterThan(initialCount);

    await act(async () => {
      listRoot.unmount();
    });
  });

  test("WindowedRows defers pitch/spacer geometry reads and scrollersOf computed style on hidden mount until visible", async () => {
    hiddenFlag = true;
    let computedStyleReads = 0;
    let rectReads = 0;
    const origGetCS = dom!.window.getComputedStyle.bind(dom!.window);
    const origGetBCR = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      computedStyleReads += 1;
      return origGetCS(el, pseudo);
    }) as typeof dom.window.getComputedStyle;
    scope.getComputedStyle = dom!.window.getComputedStyle;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      if (this.hasAttribute("data-row")) {
        const idx = Number(this.getAttribute("data-row"));
        return rectOf(320, 30, idx * 30, 0);
      }
      if (this.classList.contains("hidden-mount-scroller")) {
        return rectOf(320, 600, 0, 0);
      }
      return origGetBCR.call(this);
    };

    try {
      const scroller = dom!.window.document.createElement("div");
      scroller.className = "hidden-mount-scroller";
      scroller.style.overflowY = "auto";
      container!.appendChild(scroller);
      const listRoot = createRoot(scroller);
      const items = Array.from({ length: 120 }, (_, i) => i);

      await act(async () => {
        listRoot.render(
          <ul>
            <WindowedRows
              items={items}
              render={(index) => (
                <li key={index} data-row={index}>
                  Row {index}
                </li>
              )}
            />
          </ul>,
        );
      });

      // Mounted while hidden: zero computed-style scroller walks and zero row rect measurements.
      expect(computedStyleReads).toBe(0);
      expect(rectReads).toBe(0);
      const bottomSpacer = scroller.querySelector("li[aria-hidden='true']:last-child") as HTMLElement;
      expect(bottomSpacer.style.height).toBe("");

      // Becoming visible refreshes row pitch, spacer heights, and scroller observation.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(computedStyleReads).toBeGreaterThan(0);
      expect(rectReads).toBeGreaterThan(0);
      expect(bottomSpacer.style.height).not.toBe("");

      await act(async () => {
        listRoot.unmount();
      });
    } finally {
      dom!.window.getComputedStyle = origGetCS;
      scope.getComputedStyle = origGetCS;
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origGetBCR;
    }
  });

  test("StatusIsland defers hidden-tab content and pane resizes and reconciles when visible", async () => {
    const pane = dom!.window.document.createElement("div");
    let paneHeight = 500;
    Object.defineProperty(pane, "clientHeight", { configurable: true, get: () => paneHeight });
    container!.appendChild(pane);
    const paneRoot = createRoot(pane);

    let contentW = 140;
    let contentH = 36;
    const state: IslandState = {
      running: 1,
      waiting: 0,
      attention: undefined,
      tone: "running",
      focus: undefined,
    };
    const actions: StatusIslandActions = {
      answer: () => Promise.resolve(),
      goTo: () => undefined,
      openSession: () => undefined,
    };

    await act(async () => {
      paneRoot.render(<StatusIsland state={state} actions={actions} />);
    });

    const island = pane.querySelector(".acpmux-status-island") as HTMLElement;
    const inner = pane.querySelector(".acpmux-status-island__content") as HTMLElement;
    expect(island).toBeTruthy();
    expect(inner).toBeTruthy();
    Object.defineProperty(island, "offsetParent", { configurable: true, get: () => pane });
    Object.defineProperty(island, "offsetTop", { configurable: true, get: () => 20 });
    Object.defineProperty(inner, "offsetWidth", { configurable: true, get: () => contentW });
    Object.defineProperty(inner, "offsetHeight", { configurable: true, get: () => contentH });

    // Re-mount cleanly so offsetParent & initial dimensions are observed during mount.
    await act(async () => {
      paneRoot.unmount();
    });
    const host = dom!.window.document.createElement("div");
    Object.defineProperty(host, "clientHeight", { configurable: true, get: () => paneHeight });
    container!.appendChild(host);
    const hostRoot = createRoot(host);
    const protoOffsetParent = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetParent");
    const protoOffsetTop = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetTop");
    const protoOffsetWidth = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetWidth");
    const protoOffsetHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetHeight");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetParent", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-status-island") ? host : null;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-status-island") ? 20 : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-status-island__content") ? contentW : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-status-island__content") ? contentH : 0;
      },
    });

    try {
      await act(async () => {
        hostRoot.render(<StatusIsland state={state} actions={actions} />);
      });
      const liveIsland = host.querySelector(".acpmux-status-island") as HTMLElement;
      const liveInner = host.querySelector(".acpmux-status-island__content") as HTMLElement;
      expect(liveIsland.style.width).toBe("140px");
      expect(liveIsland.style.getPropertyValue("--acpmux-status-island-room")).toBe("480px");

      // Hide tab and fire resizes for both content and pane.
      setDocumentHidden(dom!.window.document, true);
      contentW = 260;
      contentH = 120;
      paneHeight = 320;
      await act(async () => {
        fireResize(liveInner, contentW, contentH);
        fireResize(host, 600, paneHeight);
      });
      expect(liveIsland.style.width).toBe("140px");
      expect(liveIsland.style.getPropertyValue("--acpmux-status-island-room")).toBe("480px");

      // Visibility restore reconciles both size and room synchronously.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(liveIsland.style.width).toBe("260px");
      expect(liveIsland.style.height).toBe("120px");
      expect(liveIsland.style.getPropertyValue("--acpmux-status-island-room")).toBe("300px");

      await act(async () => {
        hostRoot.unmount();
      });
    } finally {
      if (protoOffsetParent)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetParent", protoOffsetParent);
      if (protoOffsetTop) Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", protoOffsetTop);
      if (protoOffsetWidth) Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", protoOffsetWidth);
      if (protoOffsetHeight)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", protoOffsetHeight);
    }
  });

  test("HatQuestions defers hidden-tab height and overflow resizes and reconciles when visible", async () => {
    let innerHeight = 64;
    let scrollHeight = 20;
    let clientHeight = 20;
    const protoOffsetHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetHeight");
    const protoClientWidth = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientWidth");
    const protoClientHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientHeight");
    const protoScrollHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "scrollHeight");

    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-hat-questions__room") ? innerHeight : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-hat-questions__question") ||
          this.classList.contains("acpmux-hat-questions__prompt")
          ? 240
          : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-hat-questions__prompt") ? clientHeight : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-hat-questions__prompt") ? scrollHeight : 0;
      },
    });

    const questions: HatQuestion[] = [
      {
        id: "q-1",
        source: "own",
        prompt: "Long prompt that may wrap when narrow",
        answers: [{ id: "yes", label: "Yes" }],
        typed: true,
      },
    ];
    const actions: HatQuestionActions = {
      answer: () => Promise.resolve(),
      reply: () => Promise.resolve(),
      type: () => undefined,
      showCard: () => undefined,
      open: () => undefined,
      dismiss: () => undefined,
    };

    try {
      await act(async () => {
        root!.render(<HatQuestions questions={questions} actions={actions} />);
      });
      const band = container!.querySelector(".acpmux-hat-questions") as HTMLElement;
      const inner = container!.querySelector(".acpmux-hat-questions__room") as HTMLElement;
      const questionEl = container!.querySelector(".acpmux-hat-questions__question") as HTMLElement;
      expect(band).toBeTruthy();
      expect(inner).toBeTruthy();
      expect(questionEl).toBeTruthy();
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("64px");

      // Hide tab and grow content height + trigger text cut overflow.
      setDocumentHidden(dom!.window.document, true);
      innerHeight = 112;
      scrollHeight = 80;
      clientHeight = 20;
      await act(async () => {
        fireResize(inner, 240, innerHeight);
        fireResize(questionEl, 240, 20);
      });
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("64px");

      // Returning to visible reconciles height and overflow synchronously.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("112px");
    } finally {
      if (protoOffsetHeight)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", protoOffsetHeight);
      if (protoClientWidth) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", protoClientWidth);
      if (protoClientHeight)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", protoClientHeight);
      if (protoScrollHeight)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollHeight", protoScrollHeight);
    }
  });

  test("AppsPage defers hidden-tab catalog resize and reconciles columns on visibility restore", async () => {
    let catalogWidth = 360;
    const protoOffsetWidth = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetWidth");
    const protoClientHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("apps-catalog-space") ? catalogWidth : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("apps-discover-list") || this.classList.contains("apps-scroll") ? 600 : 0;
      },
    });
    const origGetBCR = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("apps-discover-list") || this.classList.contains("apps-scroll")) {
        return rectOf(catalogWidth, 600);
      }
      if (this.classList.contains("apps-catalog-space")) {
        return rectOf(catalogWidth, 1200);
      }
      return origGetBCR.call(this);
    };

    try {
      const sample = storeApps();
      const seed = Object.values(sample.details)[0]!;
      const extraDetails: typeof sample.details = { ...sample.details };
      for (let i = 0; i < 24; i += 1) {
        const id = `wave32-app-${i}`;
        extraDetails[id] = {
          ...seed,
          id,
          name: `Wave32 App ${i}`,
        };
      }
      activeStore = new AppsStore(new MockAppsProvider({ ...sample, details: extraDetails }), "#/discover?layout=grid");
      await activeStore.start();
      activeStore.setQuery("Wave32");
      await act(async () => {
        root!.render(<AppsPage store={activeStore!} strings={appsStrings} />);
      });
      const listing = container!.querySelector(".apps-discover-list") as HTMLElement;
      expect(listing).toBeTruthy();
      const countCards = () => container!.querySelectorAll("[data-app]").length;
      const initialCards = countCards();
      expect(initialCards).toBeGreaterThan(0);

      // Hide tab and widen the catalog from 1-column to multi-column width (mounts more cards per virtual viewport).
      setDocumentHidden(dom!.window.document, true);
      catalogWidth = 1040;
      await act(async () => {
        fireResize(listing, catalogWidth, 600);
      });
      expect(countCards()).toBe(initialCards);

      // Returning to visible reconciles the catalog column count immediately.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(countCards()).toBeGreaterThan(initialCards);
    } finally {
      if (protoOffsetWidth) Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", protoOffsetWidth);
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origGetBCR;
      if (protoClientHeight)
        Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", protoClientHeight);
    }
  });
});
