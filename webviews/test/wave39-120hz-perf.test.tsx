// l10n-allow-file: unit test fixtures for Wave 39 120Hz + CPU/RAM optimizations.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  StorageEvent: dom.window.StorageEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { rowStep } = await import("../src/agent-session/acpmux/composerRowFit");
const { useBesideStack } = await import("../src/agent-session/acpmux/conversation/useBesideStack");
const { CROWN_FIT_STEPS, fitCrown } = await import("../src/agent-session/acpmux/subagents/crownFit");
const { attachTreeTitles } = await import("../src/agent-session/acpmux/changes/treeTitles");
const { MAX_MADE_LINKS, forgetShareLinks, shareClient } = await import("../src/agent-session/acpmux/share/shareState");
const { readDetail, resetDetails, setDetail, useDetail } = await import("../src/pages/home-channels/presentation");

const savedLocalStorage = scope.localStorage;
const savedMatchMedia = (dom.window as unknown as Record<string, unknown>).matchMedia;

afterEach(() => {
  scope.localStorage = savedLocalStorage;
  (dom.window as unknown as Record<string, unknown>).matchMedia = savedMatchMedia;
  forgetShareLinks();
  resetDetails();
});

afterAll(async () => {
  scope.localStorage = savedLocalStorage;
  (dom.window as unknown as Record<string, unknown>).matchMedia = savedMatchMedia;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 39: 120Hz layout batching + bounded RAM caches", () => {
  test("composerRowFit.rowStep snapshots layout once across all 6 candidate steps", () => {
    const composer = dom.window.document.createElement("div");
    composer.className = "acpmux-composer";
    const bar = dom.window.document.createElement("div");
    bar.className = "acpmux-composer-row";
    const chip = dom.window.document.createElement("div");
    chip.className = "acpmux-chip";
    const label = dom.window.document.createElement("span");
    label.setAttribute("data-fit-part", "model");
    label.setAttribute("data-fit-forms", "full");
    chip.append(label);
    bar.append(chip);
    composer.append(bar);
    dom.window.document.body.append(composer);

    Object.defineProperty(composer, "clientWidth", { configurable: true, get: () => 600 });
    Object.defineProperty(bar, "clientWidth", { configurable: true, get: () => 100 });
    Object.defineProperty(bar, "offsetWidth", { configurable: true, get: () => 100 });

    let rectReads = 0;
    const makeRect = (width: number): DOMRect =>
      ({ width, height: 24, top: 0, left: 0, right: width, bottom: 24, x: 0, y: 0, toJSON() {} }) as DOMRect;
    bar.getBoundingClientRect = () => makeRect(100);
    chip.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(250);
    };
    label.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(20);
    };

    let queryCalls = 0;
    const origQsa = chip.querySelectorAll.bind(chip);
    chip.querySelectorAll = ((sel: string) => {
      queryCalls += 1;
      return origQsa(sel);
    }) as typeof chip.querySelectorAll;

    try {
      // Bar width (100) is smaller than chip (250) even after hiding label (230), so fitStep evaluates all 6 steps.
      const step = rowStep(bar);
      expect(step).toBe(6);
      // Single-pass snapshot reads chip rect once + label rect once (2 total instead of 6*2 = 12).
      expect(rectReads).toBe(2);
      // querySelectorAll runs once for [data-fit-part] and once for .acpmux-mode-room (2 total instead of 6*2 = 12).
      expect(queryCalls).toBe(2);
    } finally {
      composer.remove();
    }
  });

  test("useBesideStack consolidates to 2 MutationObservers and avoids querySelector on asks scroll", async () => {
    let createdMOs = 0;
    const OrigMO = dom.window.MutationObserver;
    class CountingMO extends OrigMO {
      constructor(cb: MutationCallback) {
        super(cb);
        createdMOs += 1;
      }
    }
    scope.MutationObserver = CountingMO;

    const shell = dom.window.document.createElement("div");
    const scroller = dom.window.document.createElement("div");
    const dock = dom.window.document.createElement("div");
    const composerBox = dom.window.document.createElement("div");
    composerBox.className = "acpmux-composer-box";
    const asks = dom.window.document.createElement("div");
    asks.className = "acpmux-asks-stack";
    dock.append(asks, composerBox);
    shell.append(scroller, dock);
    dom.window.document.body.append(shell);

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    const Harness = () => {
      useBesideStack(dock, { current: scroller }, "is-ghost");
      return null;
    };

    try {
      await act(async () => {
        root.render(<Harness />);
      });
      // Consolidated from 3 MutationObservers (children, cards, moved) to 2 (children + attrObserver).
      expect(createdMOs).toBe(2);

      let asksQueries = 0;
      const origQs = dock.querySelector.bind(dock);
      dock.querySelector = ((sel: string) => {
        if (sel.includes("acpmux-asks-stack")) asksQueries += 1;
        return origQs(sel);
      }) as typeof dock.querySelector;

      // 15 scroll events inside asks reuse cachedAsks -> 0 querySelector calls.
      for (let i = 0; i < 15; i += 1) {
        asks.dispatchEvent(new dom.window.Event("scroll", { bubbles: false }));
      }
      expect(asksQueries).toBe(0);
    } finally {
      scope.MutationObserver = OrigMO;
      await act(async () => root.unmount());
      host.remove();
      shell.remove();
    }
  });

  test("crownFit fast-path avoids resetting data-fit to level 0 on steady-state narrow resizes", () => {
    const bar = dom.window.document.createElement("div");
    const head = dom.window.document.createElement("button");
    head.className = "acpmux-crown__head-btn";
    bar.append(head);
    dom.window.document.body.append(bar);

    // At level 3 (name, units2, units1), required width is 180; bar clientWidth is 182 (fits, < 4px slack).
    const neededForLevel = (fit: string | undefined) => {
      const count = (fit ?? "").split(" ").filter(Boolean).length;
      return 300 - count * 40; // level 0=300, 1=260, 2=220, 3=180, 4=140, 5=100
    };
    let barWidth = 182;
    Object.defineProperty(bar, "clientWidth", { configurable: true, get: () => barWidth });
    Object.defineProperty(bar, "scrollWidth", {
      configurable: true,
      get: () => neededForLevel(bar.dataset.fit),
    });
    Object.defineProperty(head, "clientWidth", { configurable: true, get: () => barWidth });
    Object.defineProperty(head, "scrollWidth", {
      configurable: true,
      get: () => neededForLevel(bar.dataset.fit),
    });

    try {
      // Initial fit narrows to level 3.
      expect(fitCrown(bar)).toBe(3);
      expect(bar.dataset.fit).toBe(CROWN_FIT_STEPS.slice(0, 3).join(" "));

      // Count real DOM attribute mutations via MutationObserver.takeRecords() (dataset bypasses setAttribute in JSDOM).
      const mo = new dom.window.MutationObserver(() => {});
      mo.observe(bar, { attributes: true });

      barWidth = 181;
      expect(fitCrown(bar)).toBe(3);
      // Zero DOM attribute mutations when steady-state narrow resize stays at level 3 (was 4 mutations before).
      expect(mo.takeRecords().length).toBe(0);

      // Narrowing further to 142px skips levels 0..3 and jumps straight to level 4 (1 mutation).
      barWidth = 142;
      expect(fitCrown(bar)).toBe(4);
      expect(mo.takeRecords().length).toBe(1);
      mo.disconnect();

      // Widening back to 310px steps cleanly back to level 0.
      barWidth = 310;
      expect(fitCrown(bar)).toBe(0);
      expect(bar.hasAttribute("data-fit")).toBe(false);
    } finally {
      bar.remove();
    }
  });

  test("attachTreeTitles guards unchanged row dataset writes across repeated measure passes", async () => {
    const container = dom.window.document.createElement("div");
    const host = dom.window.document.createElement("div");
    const shadow = host.attachShadow({ mode: "open" });
    const row = dom.window.document.createElement("div");
    row.setAttribute("data-type", "item");
    row.setAttribute("aria-label", "very-long-filename.ts");
    const content = dom.window.document.createElement("div");
    content.setAttribute("data-item-section", "content");
    const text = dom.window.document.createElement("span");
    text.textContent = "very-long-filename.ts";
    content.append(text);
    row.append(content);
    shadow.append(row);
    container.append(host);
    dom.window.document.body.append(container);

    Object.defineProperty(content, "clientWidth", { configurable: true, get: () => 80 });
    Object.defineProperty(content, "scrollWidth", { configurable: true, get: () => 220 });
    text.getBoundingClientRect = () =>
      ({ width: 210, height: 18, top: 0, left: 0, right: 210, bottom: 18, x: 0, y: 0, toJSON() {} }) as DOMRect;

    const frames: FrameRequestCallback[] = [];
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      frames.push(cb);
      return frames.length;
    };
    scope.cancelAnimationFrame = () => {};

    const mo = new dom.window.MutationObserver(() => {});
    mo.observe(content, { attributes: true });

    const detach = attachTreeTitles(container, { fadeWidth: 16 });
    try {
      // First pass sets data-cmux-clipped and data-cmux-travel once.
      frames.shift()?.(16);
      expect(mo.takeRecords().length).toBe(2);

      // Trigger another measure pass with identical geometry via DOM mutation -> 0 redundant writes.
      row.setAttribute("data-item-path", "a/b.ts");
      // Flush MutationObserver microtask then rAF callback.
      await Promise.resolve();
      while (frames.length) frames.shift()?.(32);
      expect(mo.takeRecords().length).toBe(0);
    } finally {
      mo.disconnect();
      detach();
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
      container.remove();
    }
  });

  test("shareState bounds madeLinks cache in LRU order", async () => {
    let seq = 0;
    const createdFor: string[] = [];
    const host = async (op: string, params?: Record<string, unknown>) => {
      if (op === "link") {
        seq += 1;
        createdFor.push(String(params?.session));
        return { shareId: `sh-${seq}`, url: `https://cmux.test/s/${seq}` };
      }
      return {};
    };
    const liveView = (shareId: string) =>
      ({
        links: [{ shareId, role: "view", kind: "link" }],
        people: [],
        requests: [],
      }) as unknown as Parameters<ReturnType<typeof shareClient>["viewerLink"]>[0];

    const hotClient = shareClient("hot-session", host);
    const hotUrl = await hotClient.viewerLink(liveView("none"));
    expect(hotUrl).toBe("https://cmux.test/s/1");

    const coldClient = shareClient("cold-session", host);
    await coldClient.viewerLink(liveView("none"));

    // Fill cache to capacity while touching hot-session so it stays most-recently-used.
    for (let i = 0; i < MAX_MADE_LINKS - 2; i += 1) {
      await shareClient(`s-${i}`, host).viewerLink(liveView("none"));
    }
    // Touch hot-session (cached hit -> no new link RPC).
    expect(await hotClient.viewerLink(liveView("sh-1"))).toBe(hotUrl);
    // Overflow by 1 -> evicts cold-session (oldest), preserves hot-session.
    await shareClient("overflow-session", host).viewerLink(liveView("none"));

    const callsBefore = createdFor.length;
    expect(await hotClient.viewerLink(liveView("sh-1"))).toBe(hotUrl);
    expect(createdFor.length).toBe(callsBefore);

    // cold-session was evicted -> requests a fresh link.
    await coldClient.viewerLink(liveView("sh-2"));
    expect(createdFor.length).toBe(callsBefore + 1);
  });

  test("home-channels presentation caches JSON.parse, shares 1 storage listener, and bounds fallback LRU", async () => {
    const store = new Map<string, string>();
    Object.defineProperty(dom.window, "localStorage", {
      configurable: true,
      value: {
        getItem: (key: string) => store.get(key) ?? null,
        setItem: (key: string, value: string) => store.set(key, value),
        removeItem: (key: string) => store.delete(key),
      },
    });
    setDetail("conv-1", "verbose");

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;

    try {
      for (let i = 0; i < 20; i += 1) {
        expect(readDetail("conv-1")).toBe("verbose");
      }
      expect(parseCalls).toBe(0);

      // External localStorage write invalidates cache immediately and parses once.
      store.set("cmux.home.detail", JSON.stringify({ "conv-1": "thinking" }));
      expect(readDetail("conv-1")).toBe("thinking");
      expect(readDetail("conv-1")).toBe("thinking");
      expect(parseCalls).toBe(1);
    } finally {
      JSON.parse = origParse;
    }

    // Multiple mounted useDetail subscribers share 1 window "storage" listener.
    let storageAdds = 0;
    const origAdd = dom.window.addEventListener.bind(dom.window);
    dom.window.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageAdds += 1;
      return origAdd(type, listener, opts as AddEventListenerOptions);
    }) as typeof dom.window.addEventListener;

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    const Reader = ({ id }: { id: string }) => <span>{useDetail(id)}</span>;
    try {
      await act(async () => {
        root.render(
          <>
            <Reader id="c1" />
            <Reader id="c2" />
            <Reader id="c3" />
            <Reader id="c4" />
          </>,
        );
      });
      expect(storageAdds).toBe(1);
    } finally {
      dom.window.addEventListener = origAdd;
      await act(async () => root.unmount());
      host.remove();
    }

    // Fallback Map stays bounded to LIMIT (200) when storage throws.
    Object.defineProperty(dom.window, "localStorage", {
      configurable: true,
      value: {
        getItem: () => {
          throw new Error("blocked");
        },
        setItem: () => {
          throw new Error("blocked");
        },
        removeItem: () => {
          throw new Error("blocked");
        },
      },
    });
    for (let i = 0; i < 200; i += 1) {
      setDetail(`blocked-${i}`, "verbose");
    }
    // Promote blocked-0 via readDetail before overflowing so blocked-1 (LRU) is evicted instead.
    expect(readDetail("blocked-0")).toBe("verbose");
    setDetail("blocked-200", "verbose");
    expect(readDetail("blocked-0")).toBe("verbose");
    expect(readDetail("blocked-1")).toBe("messages");
    expect(readDetail("blocked-200")).toBe("verbose");
  });
});
