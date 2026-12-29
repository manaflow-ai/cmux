// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { observeElementResize } from "../src/ui/sharedResizeObserver";
import { installStickyScrollClip } from "../src/pages/editor/stickyScrollClip";
import { CardOps, useCardSize } from "../src/pages/server-cards/host";
import { mountUpdateSurface, SurfaceOps } from "../src/pages/changelog/surface";
import { settleReact } from "./support/domTeardown";

type ROCallback = (entries: ResizeObserverEntry[], observer: ResizeObserver) => void;

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "Event",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
let roCallbacks: Array<{ cb: ROCallback; targets: Set<Element> }> = [];
let pendingRafs: Array<{ id: number; cb: FrameRequestCallback }> = [];
let nextRafId = 1;

function installDom(bodyHtml = "<main id=root></main>") {
  dom = new JSDOM(`<!doctype html><html><body>${bodyHtml}</body></html>`, {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  roCallbacks = [];
  pendingRafs = [];
  nextRafId = 1;

  class MockResizeObserver {
    private readonly rec: { cb: ROCallback; targets: Set<Element> };
    constructor(cb: ROCallback) {
      this.rec = { cb, targets: new Set<Element>() };
      roCallbacks.push(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      roCallbacks = roCallbacks.filter((r) => r !== this.rec);
    }
  }

  const win = dom.window;
  const mockRaf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    pendingRafs.push({ id, cb });
    return id;
  };
  const mockCancelRaf = (id: number) => {
    pendingRafs = pendingRafs.filter((r) => r.id !== id);
  };

  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: MockResizeObserver });
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, writable: true, value: mockRaf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, writable: true, value: mockCancelRaf });

  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MutationObserver: win.MutationObserver,
    ResizeObserver: MockResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: mockRaf,
    cancelAnimationFrame: mockCancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return {
    win,
    doc: win.document,
    mount: win.document.getElementById("root")!,
  };
}

function triggerResizeBatch(targets: Element[]) {
  const entries = targets.map(
    (target) =>
      ({
        target,
        contentRect: target.getBoundingClientRect(),
        borderBoxSize: [],
        contentBoxSize: [],
        devicePixelContentBoxSize: [],
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roCallbacks.slice()) {
    const matched = entries.filter((entry) => rec.targets.has(entry.target));
    if (matched.length > 0) rec.cb(matched, {} as ResizeObserver);
  }
}

function setBoxMetrics(
  el: HTMLElement,
  {
    width,
    height,
    offsetWidth,
    offsetHeight,
  }: { width: number; height: number; offsetWidth?: number; offsetHeight?: number },
) {
  Object.defineProperty(el, "clientWidth", { configurable: true, get: () => width });
  Object.defineProperty(el, "clientHeight", { configurable: true, get: () => height });
  if (offsetWidth !== undefined) {
    Object.defineProperty(el, "offsetWidth", { configurable: true, get: () => offsetWidth });
  }
  if (offsetHeight !== undefined) {
    Object.defineProperty(el, "offsetHeight", { configurable: true, get: () => offsetHeight });
  }
  el.getBoundingClientRect = () =>
    ({
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      right: width,
      bottom: height,
      width,
      height,
      toJSON: () => ({}),
    }) as DOMRect;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  for (const key of KEYS) {
    const value = saved.get(key);
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
  roCallbacks = [];
  pendingRafs = [];
});

describe("Wave 14 zero-shift sheets, Monaco sticky clip, server cards, and update surfaces", () => {
  test("CloudPricingSheetPage reports height synchronously in useLayoutEffect, deduplicates, retries failures, and defers resize RPC to Phase 2", async () => {
    const { doc, mount } = installDom();
    const { CloudPricingSheetPage } = await import("../src/pages/cloud-pricing/CloudPricingSheetPage");

    const readyHeights: number[] = [];
    let failNextReady = false;
    const client = {
      async call<R>(op: string, params: unknown) {
        if (op === "cmux.cloudPricing.ready") {
          readyHeights.push((params as { height: number }).height);
          if (failNextReady) {
            failNextReady = false;
            throw new Error("host busy");
          }
        }
        return null as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    let currentHeight = 460;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-pricing-studio")) {
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          right: 680,
          bottom: currentHeight,
          width: 680,
          height: currentHeight,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      root = createRoot(mount);
      act(() => {
        root!.render(<CloudPricingSheetPage client={client} />);
      });

      // Must report 460 synchronously in useLayoutEffect WITHOUT waiting for rAF!
      expect(readyHeights).toEqual([460]);

      const card = mount.querySelector<HTMLElement>(".acpmux-pricing-studio")!;
      expect(card).not.toBeNull();

      // Same-height resize must NOT spam duplicate RPCs.
      triggerResizeBatch([card]);
      expect(readyHeights).toEqual([460]);

      // Height change to 520: Phase-1 probe must NOT see 520 yet; Phase 2 sends 520.
      currentHeight = 520;
      const probe = doc.createElement("div");
      doc.body.appendChild(probe);
      let countInPhase1 = -1;
      const stopProbe = observeElementResize(probe, () => {
        countInPhase1 = readyHeights.length;
      });

      triggerResizeBatch([card, probe]);
      expect(countInPhase1).toBe(1);
      expect(readyHeights).toEqual([460, 520]);

      // Rejected RPC clears cached height so next resize retries.
      failNextReady = true;
      currentHeight = 560;
      triggerResizeBatch([card]);
      expect(readyHeights).toEqual([460, 520, 560]);
      await Promise.resolve();
      await Promise.resolve();
      triggerResizeBatch([card]);
      expect(readyHeights).toEqual([460, 520, 560, 560]);

      stopProbe();
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("installStickyScrollClip defers --cmux-sticky-height and clipPath writes to Phase 2 and ignores hidden 0x0 collapse", () => {
    const { doc } = installDom(
      `<div id="host" class="monaco-editor">
        <div class="overflow-guard">
          <div class="overlayWidgets"><div class="sticky-widget" id="sticky" style="height: 22px"></div></div>
          <div class="margin" id="margin" style="top: 0px"></div>
          <div class="monaco-scrollable-element"><div class="lines-content" id="lines" style="top: 0px"></div></div>
        </div>
      </div>`,
    );
    const host = doc.getElementById("host")!;
    const sticky = doc.getElementById("sticky")!;
    const margin = doc.getElementById("margin")!;
    setBoxMetrics(host, { width: 800, height: 600 });
    setBoxMetrics(sticky, { width: 800, height: 22 });

    const dispose = installStickyScrollClip(host);
    expect(host.style.getPropertyValue("--cmux-sticky-height")).toBe("22px");
    expect(margin.style.clipPath).toBe("inset(22px 0 0 0)");

    // Grow sticky widget to 44px: Phase-1 probe must still see "22px"; Phase 2 writes "44px".
    sticky.style.height = "44px";
    setBoxMetrics(sticky, { width: 800, height: 44 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let heightInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      heightInPhase1 = host.style.getPropertyValue("--cmux-sticky-height");
    });

    triggerResizeBatch([sticky, probe]);
    expect(heightInPhase1).toBe("22px");
    expect(host.style.getPropertyValue("--cmux-sticky-height")).toBe("44px");
    expect(margin.style.clipPath).toBe("inset(44px 0 0 0)");

    // Hidden-tab 0x0 collapse: host & sticky collapse to 0x0 while sticky.style.height stays 44px.
    // Must preserve "44px" instead of flashing 0px!
    setBoxMetrics(host, { width: 0, height: 0 });
    setBoxMetrics(sticky, { width: 0, height: 0 });
    triggerResizeBatch([sticky]);
    expect(host.style.getPropertyValue("--cmux-sticky-height")).toBe("44px");

    stopProbe();
    dispose();
  });

  test("useCardSize defers CardOps.resize to Phase 2 and clears cache on rejected RPC", async () => {
    const { doc, mount } = installDom();
    const calls: Array<{ card: string; width: number; height: number }> = [];
    let failNext = false;
    const client = {
      async call<R>(op: string, params: unknown) {
        if (op === CardOps.resize) {
          calls.push(params as { card: string; width: number; height: number });
          if (failNext) {
            failNext = false;
            throw new Error("popover closed");
          }
        }
        return null as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    function Harness() {
      const ref = useRef<HTMLDivElement>(null);
      useCardSize(client, "server-panel", ref);
      return <div ref={ref} id="card" />;
    }

    root = createRoot(mount);
    act(() => {
      root!.render(<Harness />);
    });

    const card = doc.getElementById("card")!;
    setBoxMetrics(card, { width: 320, height: 200, offsetWidth: 320, offsetHeight: 200 });
    triggerResizeBatch([card]);
    expect(calls).toEqual([{ card: "server-panel", width: 320, height: 200 }]);

    // Resize to 320x260: Phase-1 probe must NOT see the new call yet; Phase 2 sends it.
    setBoxMetrics(card, { width: 320, height: 260, offsetWidth: 320, offsetHeight: 260 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let callsInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      callsInPhase1 = calls.length;
    });

    triggerResizeBatch([card, probe]);
    expect(callsInPhase1).toBe(1);
    expect(calls).toEqual([
      { card: "server-panel", width: 320, height: 200 },
      { card: "server-panel", width: 320, height: 260 },
    ]);

    // Rejected RPC clears cached size so next resize retries.
    failNext = true;
    setBoxMetrics(card, { width: 320, height: 300, offsetWidth: 320, offsetHeight: 300 });
    triggerResizeBatch([card]);
    expect(calls.length).toBe(3);
    await Promise.resolve();
    await Promise.resolve();
    triggerResizeBatch([card]);
    expect(calls.length).toBe(4);

    stopProbe();
  });

  test("mountUpdateSurface defers SurfaceOps.size to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const { doc, mount } = installDom();
    const sizes: Array<{ height: number; width: number }> = [];
    const client = {
      async call<R>(op: string, params: unknown) {
        if (op === SurfaceOps.size) sizes.push(params as { height: number; width: number });
        if (op === SurfaceOps.get) {
          return {
            version: "2.0.0",
            previousVersion: "1.9.9",
            changelog: { from: "1.9.9", to: "2.0.0" },
            items: [{ id: "1", title: "Faster", summary: "Zero shift" }],
          } as unknown as R;
        }
        return null as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    setBoxMetrics(mount, { width: 360, height: 180 });
    mountUpdateSurface(mount, "ready", client);
    await Promise.resolve();
    await Promise.resolve();
    await act(async () => {
      for (let i = 0; i < 10 && sizes.length === 0; i += 1) {
        await new Promise<void>((r) => queueMicrotask(r));
      }
    });

    const initialCount = sizes.length;
    expect(initialCount).toBeGreaterThan(0);
    expect(sizes.at(-1)?.height).toBe(180);

    // Resize to 240: Phase-1 probe must NOT see 240 yet; Phase 2 sends 240.
    setBoxMetrics(mount, { width: 360, height: 240 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let countInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = sizes.length;
    });

    triggerResizeBatch([mount, probe]);
    expect(countInPhase1).toBe(initialCount);
    expect(sizes.at(-1)?.height).toBe(240);

    // Hidden 0x0 collapse: must NOT report height 0!
    setBoxMetrics(mount, { width: 0, height: 0 });
    triggerResizeBatch([mount]);
    expect(sizes.at(-1)?.height).toBe(240);

    stopProbe();
  });
});
