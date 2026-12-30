import { afterEach, describe, expect, test } from "bun:test";
import React, { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { MachineDetail } from "../src/pages/cloud/detail";
import type { CloudStore } from "../src/pages/cloud/store";
import type { Strings } from "../src/pages/shared/i18n";
import { settleReact } from "./support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

let roCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }> = [];

class MockMutationObserver implements MutationObserver {
  observe() {}
  disconnect() {}
  takeRecords(): MutationRecord[] {
    return [];
  }
}

function triggerResizeBatch(targets: Element[]) {
  for (const entry of roCallbacks) {
    const matched = targets.filter((t) => entry.targets.has(t));
    if (matched.length === 0) continue;
    entry.cb(
      matched.map(
        (target) =>
          ({
            target,
            contentRect: target.getBoundingClientRect(),
            borderBoxSize: [],
            contentBoxSize: [],
            devicePixelContentBoxSize: [],
          }) as unknown as ResizeObserverEntry,
      ),
      {} as ResizeObserver,
    );
  }
}

function installDom(): HTMLElement {
  roCallbacks = [];
  class TestResizeObserver implements ResizeObserver {
    private readonly record: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.record = { cb, targets: new Set() };
      roCallbacks.push(this.record);
    }
    observe(target: Element) {
      this.record.targets.add(target);
    }
    unobserve(target: Element) {
      this.record.targets.delete(target);
    }
    disconnect() {
      this.record.targets.clear();
    }
  }
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    ResizeObserver: TestResizeObserver,
    MutationObserver: MockMutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function defineBox(
  el: HTMLElement,
  dims: {
    top?: () => number;
    width?: () => number;
    height?: () => number;
    offsetTop?: () => number;
  },
) {
  if (dims.width) {
    Object.defineProperty(el, "clientWidth", { configurable: true, get: dims.width });
    Object.defineProperty(el, "offsetWidth", { configurable: true, get: dims.width });
  }
  if (dims.height) {
    Object.defineProperty(el, "clientHeight", { configurable: true, get: dims.height });
    Object.defineProperty(el, "offsetHeight", { configurable: true, get: dims.height });
  }
  if (dims.offsetTop) {
    Object.defineProperty(el, "offsetTop", { configurable: true, get: dims.offsetTop });
  }
  el.getBoundingClientRect = () =>
    ({
      x: 0,
      y: dims.top?.() ?? 0,
      left: 0,
      top: dims.top?.() ?? 0,
      width: dims.width?.() ?? 0,
      height: dims.height?.() ?? 0,
      right: dims.width?.() ?? 0,
      bottom: (dims.top?.() ?? 0) + (dims.height?.() ?? 0),
      toJSON: () => ({}),
    }) as DOMRect;
}

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

describe("Wave 8 zero-shift resize & two-phase sharedResizeObserver", () => {
  test("GridViewport ignores 0x0 hidden resize deliveries and commits width/height updates in Phase 2", async () => {
    const mount = installDom();
    const { GridViewport } = await import("../src/icon-picker/VirtualGrid");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const widths: number[] = [];
    const vp = new GridViewport(32);
    vp.onWidth = (w) => widths.push(w);
    const el = document.createElement("div");
    mount.appendChild(el);

    let w = 360;
    let h = 420;
    defineBox(el, { width: () => w, height: () => h });
    vp.attach(el);
    expect(widths).toEqual([360]);
    expect(vp.getSnapshot().height).toBe(420);

    // Hidden tab (0x0): must NOT report 0 width or collapse height to 0.
    w = 0;
    h = 0;
    triggerResizeBatch([el]);
    expect(widths).toEqual([360]);
    expect(vp.getSnapshot().height).toBe(420);

    // Visible resize: sibling Phase-1 observer must see old snapshot (420), then Phase 2 commits 500.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let heightInPhase1: number | undefined;
    let widthsLenInPhase1: number | undefined;
    const stopProbe = observeElementResize(probe, () => {
      heightInPhase1 = vp.getSnapshot().height;
      widthsLenInPhase1 = widths.length;
    });

    w = 480;
    h = 500;
    triggerResizeBatch([el, probe]);
    stopProbe();
    vp.attach(null);

    expect(heightInPhase1).toBe(420);
    expect(widthsLenInPhase1).toBe(1);
    expect(widths).toEqual([360, 480]);
    expect(vp.getSnapshot().height).toBe(500);
  });

  test("VirtualList ignores 0-height hidden viewport resize and commits scrollMargin synchronously in Phase 2", async () => {
    const mount = installDom();
    const { VirtualList } = await import("../src/ui/VirtualList");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 200;
    let listTop = 50;
    const scroller = document.createElement("div");
    scroller.className = "vl-scroller";
    mount.appendChild(scroller);
    defineBox(scroller, { top: () => 0, width: () => 400, height: () => scrollerH });

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("ui-virtual-space")) {
        return {
          x: 0,
          y: listTop,
          left: 0,
          top: listTop,
          width: 400,
          height: scrollerH,
          right: 400,
          bottom: listTop + scrollerH,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      root = createRoot(scroller);
      await act(async () => {
        root!.render(
          <VirtualList
            count={100}
            estimateSize={() => 30}
            scrollParent=".vl-scroller"
            overscan={0}
            renderRow={(index, style) => (
              <div key={index} style={style} data-row-index={index}>
                Row {index}
              </div>
            )}
          />,
        );
      });

      const listEl = scroller.querySelector<HTMLElement>(".ui-virtual")!;
      expect(listEl).not.toBeNull();
      const rowsAtTop50 = Array.from(scroller.querySelectorAll("[data-row-index]")).map((n) =>
        n.getAttribute("data-row-index"),
      );
      expect(rowsAtTop50.length).toBeGreaterThan(0);

      // Push list far below viewport (listTop = 900) so rows go offscreen synchronously in Phase 2.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let countInPhase1: number | undefined;
      let countSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        countInPhase1 = scroller.querySelectorAll("[data-row-index]").length;
      });

      listTop = 900;
      await act(async () => {
        triggerResizeBatch([listEl, probe]);
        countSyncAfter = scroller.querySelectorAll("[data-row-index]").length;
      });
      stopProbe();

      expect(countInPhase1).toBe(rowsAtTop50.length);
      expect(countSyncAfter).toBe(0);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("useCardWindow ignores 0-height hidden scroller resize and commits scrollMargin synchronously in Phase 2", async () => {
    const mount = installDom();
    const { useCardWindow } = await import("../src/pages/settings/cardWindow");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const scroller = document.createElement("main");
    scroller.className = "content";
    const column = document.createElement("div");
    column.className = "column";
    scroller.appendChild(column);
    mount.appendChild(scroller);

    let scrollerH = 200;
    let listTop = 20;
    defineBox(scroller, { top: () => 0, width: () => 500, height: () => scrollerH });
    defineBox(column, { top: () => 0, width: () => 500, height: () => 2000 });

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.hasAttribute("data-card-rows") || this.getAttribute("data-index") === "0") {
        return {
          x: 0,
          y: listTop,
          left: 0,
          top: listTop,
          width: 500,
          height: 1000,
          right: 500,
          bottom: listTop + 1000,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      const keys = Array.from({ length: 80 }, (_, i) => `k-${i}`);
      function Harness() {
        const win = useCardWindow(keys, 40);
        return (
          <div ref={win.list} data-card-rows="" data-item-count={win.items.length}>
            {win.items.map((item) => (
              <div key={item.key} data-index={item.index}>
                {item.key}
              </div>
            ))}
          </div>
        );
      }

      root = createRoot(column);
      await act(async () => {
        root!.render(<Harness />);
      });

      const host = column.querySelector<HTMLElement>("[data-card-rows]")!;
      const initialCount = Number(host.getAttribute("data-item-count"));
      expect(initialCount).toBeGreaterThan(2);

      // Push list far below viewport (listTop = 1800): Phase 1 sees initialCount, Phase 2 commits fewer rows synchronously.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let countInPhase1: number | undefined;
      let countSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        countInPhase1 = Number(host.getAttribute("data-item-count"));
      });

      listTop = 1800;
      await act(async () => {
        triggerResizeBatch([column, probe]);
        countSyncAfter = Number(host.getAttribute("data-item-count"));
      });
      stopProbe();

      expect(countInPhase1).toBe(initialCount);
      expect(countSyncAfter).toBeLessThan(initialCount);

      // Hidden tab (scrollerH = 0, listTop = 0): must NOT reset scrollMargin to 0 and remount top rows.
      const hiddenBaseline = countSyncAfter!;
      scrollerH = 0;
      listTop = 0;
      await act(async () => {
        triggerResizeBatch([column]);
      });
      expect(Number(host.getAttribute("data-item-count"))).toBe(hiddenBaseline);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("FilesSection ignores 0-height hidden scroller resize and commits scrollMargin/viewportHeight synchronously in Phase 2", async () => {
    const mount = installDom();
    const { FilesSection } = await import("../src/pages/cloud/FilesSection");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const scroller = document.createElement("div");
    scroller.className = "body";
    scroller.style.overflowY = "auto";
    mount.appendChild(scroller);

    let scrollerH = 240;
    let listTop = 40;
    defineBox(scroller, { top: () => 0, width: () => 600, height: () => scrollerH });

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("cloud-files")) {
        return {
          x: 0,
          y: listTop,
          left: 0,
          top: listTop,
          width: 600,
          height: 2000,
          right: 600,
          bottom: listTop + 2000,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      const entries = Array.from({ length: 250 }, (_, i) => ({
        name: `file-${i}.txt`,
        path: `/home/cmux/file-${i}.txt`,
        kind: "file" as const,
        size: 100,
      }));
      const detail: MachineDetail = {
        machine: "machine-w8",
        loading: false,
        files: {
          path: "/home/cmux",
          loading: false,
          entries,
        },
      };
      const store = { files: {} } as unknown as CloudStore;

      root = createRoot(scroller);
      await act(async () => {
        root!.render(<FilesSection detail={detail} store={store} unavailable={[]} transfers={[]} strings={strings} />);
      });

      const listEl = scroller.querySelector<HTMLElement>(".cloud-files")!;
      expect(listEl).not.toBeNull();
      const rowsAt240 = scroller.querySelectorAll(".cloud-file").length;
      expect(rowsAt240).toBeGreaterThan(0);

      // Push list far below viewport (listTop = 5000): Phase 1 sees old rows, Phase 2 commits synchronously.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let rowsInPhase1: number | undefined;
      let rowsSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        rowsInPhase1 = scroller.querySelectorAll(".cloud-file").length;
      });

      listTop = 5000;
      await act(async () => {
        triggerResizeBatch([listEl, probe]);
        rowsSyncAfter = scroller.querySelectorAll(".cloud-file").length;
      });
      stopProbe();

      expect(rowsInPhase1).toBe(rowsAt240);
      expect(rowsSyncAfter).toBeLessThan(rowsAt240);

      // Hidden tab (0-height, listTop = 0): must preserve scrollMargin & viewportHeight instead of resetting to top.
      const hiddenBaseline = rowsSyncAfter!;
      scrollerH = 0;
      listTop = 0;
      await act(async () => {
        triggerResizeBatch([listEl]);
      });
      expect(scroller.querySelectorAll(".cloud-file").length).toBe(hiddenBaseline);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("PasswordsPage WindowedList ignores 0-height hidden scroller resize and commits offsetTop synchronously in Phase 2", async () => {
    const mount = installDom();
    const { PasswordsPage } = await import("../src/pages/passwords/PasswordsPage");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 260;
    let spaceOffsetTop = 40;
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    const origOffsetTop = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetTop");
    const origClientHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientHeight");

    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("pw-scroll")) return scrollerH;
        return origClientHeight?.get?.call(this) ?? 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.getAttribute("role") === "list" || this.classList.contains("pw-list")) return spaceOffsetTop;
        return origOffsetTop?.get?.call(this) ?? 0;
      },
    });
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("pw-scroll")) {
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: 600,
          height: scrollerH,
          right: 600,
          bottom: scrollerH,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      const logins = Array.from({ length: 80 }, (_, i) => ({
        id: `login-${i}`,
        site: `site-${i}.example`,
        url: `https://site-${i}.example`,
        username: `user-${i}`,
        createdAt: 1,
        updatedAt: 1,
      }));
      const snapshot = {
        connection: "connected" as const,
        loading: false,
        profiles: [{ id: "default", name: "Default" }],
        profile: "default",
        sections: { passwords: true, passkeys: true, exceptions: true, export: false },
        text: "",
        sort: "site" as const,
        passwords: logins,
        passkeys: [],
        exceptions: [],
      };
      const store = {
        subscribe: () => () => {},
        getSnapshot: () => snapshot,
        setQuery: () => {},
      } as any;

      root = createRoot(mount);
      await act(async () => {
        root!.render(<PasswordsPage store={store} strings={strings} />);
      });

      const scroller = mount.querySelector<HTMLElement>(".pw-scroll")!;
      const sectionChild = scroller?.firstElementChild as HTMLElement | null;
      expect(sectionChild).not.toBeNull();
      const rowsInitially = mount.querySelectorAll("[data-size]").length;
      expect(rowsInitially).toBeGreaterThan(0);

      // Push section far down (spaceOffsetTop = 2400): Phase 1 sees old rows, Phase 2 commits reduced rows synchronously.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let rowsInPhase1: number | undefined;
      let rowsSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        rowsInPhase1 = mount.querySelectorAll("[data-size]").length;
      });

      spaceOffsetTop = 2400;
      await act(async () => {
        triggerResizeBatch([sectionChild!, probe]);
        rowsSyncAfter = mount.querySelectorAll("[data-size]").length;
      });
      stopProbe();

      expect(rowsInPhase1).toBe(rowsInitially);
      expect(rowsSyncAfter).toBeLessThan(rowsInitially);

      // Hidden tab (scrollerH = 0, offsetTop = 0): must NOT reset margin back to 0.
      const hiddenBaseline = rowsSyncAfter!;
      scrollerH = 0;
      spaceOffsetTop = 0;
      await act(async () => {
        triggerResizeBatch([sectionChild!]);
      });
      expect(mount.querySelectorAll("[data-size]").length).toBe(hiddenBaseline);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
      if (origOffsetTop) Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", origOffsetTop);
      if (origClientHeight) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("UpdatedNotes GroupRows ignores 0-height hidden scroller resize and commits place synchronously in Phase 2", async () => {
    const mount = installDom();
    const { UpdatedNotes } = await import("../src/pages/changelog/UpdatedNotes");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 220;
    let ulTop = 20;
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    const origClientHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("wn-notes-scroll")) return scrollerH;
        return origClientHeight?.get?.call(this) ?? 0;
      },
    });
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("wn-notes-scroll")) {
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: 500,
          height: scrollerH,
          right: 500,
          bottom: scrollerH,
          toJSON: () => ({}),
        } as DOMRect;
      }
      if (this.tagName === "UL") {
        return {
          x: 0,
          y: ulTop,
          left: 0,
          top: ulTop,
          width: 500,
          height: 3000,
          right: 500,
          bottom: ulTop + 3000,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      const items = Array.from({ length: 160 }, (_, i) => ({
        id: `n-${i}`,
        category: "new" as const,
        title: `Unique change number ${i} for wave 8`,
        summary: `Details for change ${i}`,
      }));
      const data = {
        version: "1.2.3",
        build: "100",
        fromVersion: "1.2.2",
        fromBuild: "99",
        items,
        rest: [],
        moreCount: 0,
      };
      const actions = {
        openChangelog: () => {},
        openUrl: () => {},
        copyVersion: () => {},
        runAction: () => {},
        goBack: () => {},
      };
      root = createRoot(mount);
      await act(async () => {
        root!.render(
          <UpdatedNotes data={data as any} look="sections" strings={strings as any} actions={actions as any} />,
        );
      });

      const listWrap = mount.querySelector<HTMLElement>(".wn-notes-list")!;
      expect(listWrap).not.toBeNull();
      const initialItems = mount.querySelectorAll("li").length;
      expect(initialItems).toBeGreaterThan(0);

      const probe = document.createElement("div");
      mount.appendChild(probe);
      let itemsInPhase1: number | undefined;
      let itemsSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        itemsInPhase1 = mount.querySelectorAll("li").length;
      });

      ulTop = 2600;
      await act(async () => {
        triggerResizeBatch([listWrap, probe]);
        itemsSyncAfter = mount.querySelectorAll("li").length;
      });
      stopProbe();

      expect(itemsInPhase1).toBe(initialItems);
      expect(itemsSyncAfter).toBeLessThan(initialItems);

      // Hidden tab (scrollerH = 0, ulTop = 0): must NOT reset place.top back to 0.
      const hiddenBaseline = itemsSyncAfter!;
      scrollerH = 0;
      ulTop = 0;
      await act(async () => {
        triggerResizeBatch([listWrap]);
      });
      expect(mount.querySelectorAll("li").length).toBe(hiddenBaseline);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
      if (origClientHeight) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("useDayWindow ignores 0x0 hidden resize and commits top offset synchronously in Phase 2", async () => {
    const mount = installDom();
    const { useDayWindow } = await import("../src/pages/changelog/journalDays");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const main = document.createElement("main");
    mount.appendChild(main);

    let listTop = 40;
    let listW = 600;
    let listH = 4000;
    Object.defineProperty(dom!.window, "innerHeight", { configurable: true, value: 260 });

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.hasAttribute("data-day-list")) {
        return {
          x: 0,
          y: listTop,
          left: 0,
          top: listTop,
          width: listW,
          height: listH,
          right: listW,
          bottom: listTop + listH,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      const days = Array.from({ length: 60 }, (_, i) => ({
        day: `2026-12-${String((i % 28) + 1).padStart(2, "0")}-${i}`,
        builds: [{ build: `b-${i}`, version: `1.0.${i}`, date: "2026-12-01" }] as any,
      }));

      function Harness() {
        const ref = useRef<HTMLDivElement | null>(null);
        const win = useDayWindow(ref, days, 120);
        return <div ref={ref} data-day-list="" data-count={win.days.length} />;
      }

      root = createRoot(main);
      await act(async () => {
        root!.render(<Harness />);
      });

      const listEl = main.querySelector<HTMLElement>("[data-day-list]")!;
      const initialCount = Number(listEl.getAttribute("data-count"));
      expect(initialCount).toBeGreaterThan(0);

      const probe = document.createElement("div");
      mount.appendChild(probe);
      let countInPhase1: number | undefined;
      let countSyncAfter: number | undefined;
      const stopProbe = observeElementResize(probe, () => {
        countInPhase1 = Number(listEl.getAttribute("data-count"));
      });

      listTop = 3200;
      await act(async () => {
        triggerResizeBatch([main, probe]);
        countSyncAfter = Number(listEl.getAttribute("data-count"));
      });
      stopProbe();

      expect(countInPhase1).toBe(initialCount);
      expect(countSyncAfter).toBeLessThan(initialCount);

      // Hidden tab (0x0 rect, listTop = 0): must preserve top offset instead of remounting top days.
      const hiddenBaseline = countSyncAfter!;
      listW = 0;
      listH = 0;
      listTop = 0;
      await act(async () => {
        triggerResizeBatch([main]);
      });
      expect(Number(listEl.getAttribute("data-count"))).toBe(hiddenBaseline);
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });
});
