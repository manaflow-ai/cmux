// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import React, { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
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
  for (const entry of roCallbacks.slice()) {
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
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.defineProperty(dom.window, "matchMedia", {
    configurable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent: () => false,
    }),
  });
  dom.window.HTMLElement.prototype.scrollIntoView = () => undefined;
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

const rectOf = (left: number, top: number, width: number, height: number): DOMRect =>
  ({
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON: () => ({}),
  }) as DOMRect;

describe("Wave 10 zero-shift lists, trees, and pages two-phase resize", () => {
  test("Tree defers scrollMargin flushSync commit to Phase 2 and ignores 0x0 hidden-tab collapse", async () => {
    const mount = installDom();
    const { Tree } = await import("../src/ui/Tree");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 240;
    let scrollerW = 300;
    let treeTop = 60;

    const scroller = document.createElement("div");
    scroller.style.overflowY = "auto";
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => scrollerH });
    Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => scrollerW });
    scroller.getBoundingClientRect = () => rectOf(0, 0, scrollerW, scrollerH);
    mount.appendChild(scroller);

    const lines = Array.from({ length: 80 }, (_, i) => ({
      kind: "item" as const,
      key: `file-${i}`,
      depth: 0,
      text: `file-${i}.ts`,
      expandable: false,
      expanded: false,
      content: <span>{`file-${i}.ts`}</span>,
    }));

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.getAttribute("role") === "tree") return rectOf(0, treeTop, scrollerW, 2000);
      return origRect.call(this);
    };

    root = createRoot(scroller);
    await act(async () => {
      root!.render(
        <Tree
          lines={lines}
          selected="file-0"
          label="Files"
          autoFocus={false}
          onSelect={() => {}}
          onExpand={() => {}}
          onActivate={() => {}}
        />,
      );
    });

    const treeEl = scroller.querySelector<HTMLElement>('[role="tree"]')!;
    expect(treeEl).not.toBeNull();
    scroller.scrollTop = 1000;
    await act(async () => {
      scroller.dispatchEvent(new dom!.window.Event("scroll"));
    });
    const lastItemText = () => {
      const items = treeEl.querySelectorAll<HTMLElement>('[role="treeitem"]');
      return items[items.length - 1]?.textContent;
    };
    const lastBefore = lastItemText();
    expect(lastBefore).toBeDefined();

    // Hide tab (0x0): scrollMargin must NOT collapse to 0 and shift mounted window.
    scrollerH = 0;
    scrollerW = 0;
    treeTop = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([treeEl, scroller]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(lastItemText()).toBe(lastBefore);

    // Visible resize moving treeTop down by 500px: sibling Phase-1 observer sees old rows; Phase 2 commits synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let lastInPhase1: string | null | undefined;
    const stopProbe = observeElementResize(probe, () => {
      lastInPhase1 = lastItemText();
    });

    scrollerH = 240;
    scrollerW = 300;
    treeTop = 560;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([treeEl, scroller, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(lastInPhase1).toBe(lastBefore);
    expect(lastItemText()).not.toBe(lastBefore);
  });

  test("DrillList ignores 0-height hidden resize and commits viewport growth synchronously in Phase 2", async () => {
    const mount = installDom();
    const { DrillList } = await import("../src/ui/DrillList");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let listH = 140;
    const items = Array.from({ length: 120 }, (_, i) => ({ id: `item-${i}`, name: `Item ${i}` }));

    const origHeight = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.getAttribute("role") === "listbox") return listH;
        return origHeight?.get ? origHeight.get.call(this) : 0;
      },
    });

    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <DrillList
          sections={[{ id: "all", items }]}
          getKey={(item) => item.id}
          renderItem={(item) => <span>{item.name}</span>}
          highlight={0}
          onHighlight={() => {}}
          query=""
          onQueryChange={() => {}}
          onEnter={() => {}}
          onUp={() => {}}
          onChoose={() => {}}
          onCancel={() => {}}
          onActivate={() => {}}
          label="Search"
          listLabel="Items"
          autoFocus={false}
        />,
      );
    });

    const listbox = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    const countInitial = listbox.querySelectorAll('[role="option"]').length;
    expect(countInitial).toBeGreaterThan(0);
    expect(countInitial).toBeLessThan(120);

    // Hide tab (listH -> 0): must keep existing mounted options instead of collapsing viewport to 0.
    listH = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([listbox]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(listbox.querySelectorAll('[role="option"]').length).toBe(countInitial);

    // Grow listbox to 600px: sibling Phase-1 observer sees old count; Phase 2 commits expanded window synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let countInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = listbox.querySelectorAll('[role="option"]').length;
    });

    listH = 600;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([listbox, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(countInPhase1).toBe(countInitial);
    expect(listbox.querySelectorAll('[role="option"]').length).toBeGreaterThan(countInitial);
  });

  test("Listbox ignores 0-height hidden resize and commits viewport growth synchronously in Phase 2", async () => {
    const mount = installDom();
    const { Listbox } = await import("../src/ui/Listbox");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let listH = 140;
    const items = Array.from({ length: 120 }, (_, i) => ({ id: `row-${i}`, name: `Row ${i}` }));

    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.getAttribute("role") === "listbox" ? listH : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.getAttribute("role") === "option" ? 28 : 0;
      },
    });

    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <Listbox
          items={items}
          getKey={(item) => item.id}
          textValue={(item) => item.name}
          renderItem={(item) => <span>{item.name}</span>}
          label="Rows"
          autoFocus={false}
          onOpen={() => {}}
        />,
      );
    });

    const listbox = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    const countInitial = listbox.querySelectorAll('[role="option"]').length;
    expect(countInitial).toBeGreaterThan(0);
    expect(countInitial).toBeLessThan(120);

    // Hide tab (listH -> 0): must preserve existing mounted window.
    listH = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([listbox]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(listbox.querySelectorAll('[role="option"]').length).toBe(countInitial);

    // Grow listbox to 600px: sibling Phase-1 observer sees old count; Phase 2 commits expanded window synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let countInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = listbox.querySelectorAll('[role="option"]').length;
    });

    listH = 600;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([listbox, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(countInPhase1).toBe(countInitial);
    expect(listbox.querySelectorAll('[role="option"]').length).toBeGreaterThan(countInitial);
  });

  test("ModelRowWindow ignores 0x0 hidden resize and commits height growth synchronously in Phase 2", async () => {
    const mount = installDom();
    const { ModelRowWindow } = await import("../src/agent-session/acpmux/ModelRowWindow");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let listH = 120;
    let listW = 320;
    const list = document.createElement("div");
    Object.defineProperty(list, "clientHeight", { configurable: true, get: () => listH });
    Object.defineProperty(list, "clientWidth", { configurable: true, get: () => listW });
    list.getBoundingClientRect = () => rectOf(0, 0, listW, listH);
    mount.appendChild(list);

    const items = Array.from({ length: 120 }, (_, i) => ({ key: `m-${i}`, kind: "row" as const }));

    function Harness() {
      const [host] = useState<HTMLElement>(() => list);
      return (
        <ModelRowWindow
          list={host}
          items={items}
          focus={0}
          followKey="m-0"
          resetKey=""
          marksKey=""
          renderItem={(index) => (
            <div key={items[index]!.key} data-model-row={index}>
              {items[index]!.key}
            </div>
          )}
          onShown={() => {}}
          onOwnCommit={() => {}}
        />
      );
    }

    root = createRoot(list);
    await act(async () => {
      root!.render(<Harness />);
    });
    const initialCount = list.querySelectorAll("[data-model-row]").length;
    expect(initialCount).toBeGreaterThan(0);
    expect(initialCount).toBeLessThan(120);

    // Hide tab (0x0): must not collapse width to 0 or alter mounted window.
    listH = 0;
    listW = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([list]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(list.querySelectorAll("[data-model-row]").length).toBe(initialCount);

    // Grow list height to 560px: sibling Phase-1 observer sees old count; Phase 2 commits expanded window synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let countInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = list.querySelectorAll("[data-model-row]").length;
    });

    listH = 560;
    listW = 320;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([list, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(countInPhase1).toBe(initialCount);
    expect(list.querySelectorAll("[data-model-row]").length).toBeGreaterThan(initialCount);
  });

  test("WindowedRows ignores 0x0 hidden scroller collapse and commits resize synchronously in Phase 2", async () => {
    const mount = installDom();
    Object.defineProperty(dom!.window, "innerHeight", { configurable: true, value: 1200 });
    const { WindowedRows } = await import("../src/agent-session/acpmux/session-info/WindowedRows");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 160;
    let scrollerW = 300;
    const scroller = document.createElement("div");
    scroller.style.overflowY = "auto";
    scroller.getBoundingClientRect = () => rectOf(0, 0, scrollerW, scrollerH);
    mount.appendChild(scroller);

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.hasAttribute("data-win-row")) {
        const idx = Number(this.dataset.winRow);
        return rectOf(0, idx * 28, scrollerW, 28);
      }
      return origRect.call(this);
    };

    root = createRoot(scroller);
    await act(async () => {
      root!.render(
        <ul>
          <WindowedRows
            count={200}
            renderAt={(index) => (
              <li key={`r-${index}`} data-win-row={index}>
                Row {index}
              </li>
            )}
          />
        </ul>,
      );
    });

    await act(async () => {
      scroller.dispatchEvent(new dom!.window.Event("scroll"));
    });
    const initialCount = scroller.querySelectorAll("li[data-win-row]").length;
    expect(initialCount).toBeGreaterThan(0);
    expect(initialCount).toBeLessThan(200);

    // Hide tab (0x0 scroller): must NOT fall back to full window height (1200px) and expand mounted rows.
    scrollerH = 0;
    scrollerW = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([scroller]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(scroller.querySelectorAll("li[data-win-row]").length).toBe(initialCount);

    // Grow scroller to 900px: sibling Phase-1 probe sees old count; Phase 2 commits expanded window synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let countInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = scroller.querySelectorAll("li[data-win-row]").length;
    });

    scrollerH = 900;
    scrollerW = 300;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([scroller, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(countInPhase1).toBe(initialCount);
    expect(scroller.querySelectorAll("li[data-win-row]").length).toBeGreaterThan(initialCount);
  });

  test("AppsPage ignores 0-width hidden resize and defers column-change commit to Phase 2", async () => {
    const mount = installDom();
    const { AppsPage } = await import("../src/pages/apps/AppsPage");
    const { AppsStore } = await import("../src/pages/apps/store");
    const { MockAppsProvider, storeApps } = await import("../src/pages/apps/mockProvider");
    const generated = (await import("../src/pages/apps/generated/strings.json")).default as Record<
      string,
      Record<string, string>
    >;
    const en = generated.en!;
    const strings = {
      language: "en",
      t: (key: string) => en[key] ?? key,
      format: (key: string, ...args: string[]) => args.reduce((text, arg) => text.replace("%@", arg), en[key] ?? key),
    };
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let listW = 960;
    let scrollerH = 600;
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("apps-discover-list") || this.closest(".apps-discover-list") ? listW : 960;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get: () => scrollerH,
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.hasAttribute("data-app") ? 120 : scrollerH;
      },
    });
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      return rectOf(0, 0, listW, this.hasAttribute("data-app") ? 120 : scrollerH);
    };

    const sample = storeApps();
    const template = Object.values(sample.details)[0]!;
    const details: typeof sample.details = {};
    for (let i = 0; i < 48; i += 1) {
      const id = `demo-app-${i}`;
      details[id] = { ...template, id, name: `Demo App ${i}` };
    }
    const store = new AppsStore(new MockAppsProvider({ ...sample, details }), "#/discover?layout=grid");
    await store.start();
    store.setQuery("Demo");
    try {
      root = createRoot(mount);
      await act(async () => {
        root!.render(<AppsPage store={store} strings={strings} />);
      });
      const listing = mount.querySelector<HTMLElement>(".apps-discover-list");
      const scrollEl = mount.querySelector<HTMLElement>(".apps-scroll");
      expect(listing).not.toBeNull();
      expect(scrollEl).not.toBeNull();
      await act(async () => {
        triggerResizeBatch([scrollEl!, listing!]);
      });
      const cardsBefore = listing!.querySelectorAll("[data-app]").length;
      expect(cardsBefore).toBeGreaterThan(4);

      // Hide tab (0x0): grid must keep multi-column mounted card count instead of collapsing to 1 column.
      listW = 0;
      scrollerH = 0;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([listing!]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      expect(listing!.querySelectorAll("[data-app]").length).toBe(cardsBefore);

      // Narrow pane visibly to 360px (1 column): sibling Phase-1 probe sees old cards; Phase 2 commits narrowed column count synchronously.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let cardsInPhase1 = -1;
      const stopProbe = observeElementResize(probe, () => {
        cardsInPhase1 = listing!.querySelectorAll("[data-app]").length;
      });

      listW = 360;
      scrollerH = 600;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([listing!, probe]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      stopProbe();

      expect(cardsInPhase1).toBe(cardsBefore);
      expect(listing!.querySelectorAll("[data-app]").length).toBeLessThan(cardsBefore);
    } finally {
      store.stop();
    }
  });

  test("KeybindingsPage ignores 0x0 hidden head resize and commits scrollMargin synchronously in Phase 2", async () => {
    const mount = installDom();
    const { UiProvider } = await import("../src/ui/UiProvider");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const stringsTable = (await import("../src/pages/keybindings/generated/strings.json")).default;
    const { KeybindingsPage } = await import("../src/pages/keybindings/KeybindingsPage");
    const { MockKeybindingsProvider } = await import("../src/pages/keybindings/mockProvider");
    const { KeybindingsStore } = await import("../src/pages/keybindings/store");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let headH = 80;
    let headW = 700;
    let bodyTop = 80;
    let scrollerH = 400;

    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("keys-flat-head")) return headH;
        return scrollerH;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return headW;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("keys-body") ? bodyTop : 0;
      },
    });
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function () {
      return rectOf(0, 0, headW, scrollerH);
    };

    const layers = {
      base: Array.from({ length: 120 }, (_, i) => ({
        command: `demo.action.${i}`,
        key: `cmd+shift+${i}`,
        when: null,
        source: "default" as const,
      })),
      user: [],
      removals: [],
    };
    const store = new KeybindingsStore(new MockKeybindingsProvider(layers));
    await store.start();
    store.setText("demo");
    try {
      const strings = createStrings(stringsTable, ["en"]);
      root = createRoot(mount);
      await act(async () => {
        root!.render(
          <UiProvider container={mount}>
            <KeybindingsPage store={store} strings={strings} />
          </UiProvider>,
        );
      });
      const scrollerEl = mount.querySelector<HTMLElement>(".keys-scroll")!;
      const bodyEl = mount.querySelector<HTMLElement>(".keys-body")!;
      const headEl = bodyEl.previousElementSibling as HTMLElement;
      expect(headEl).not.toBeNull();
      await act(async () => {
        triggerResizeBatch([scrollerEl]);
      });
      scrollerEl.scrollTop = 900;
      await act(async () => {
        scrollerEl.dispatchEvent(new dom!.window.Event("scroll"));
      });
      const firstRowKey = () => {
        const slots = bodyEl.querySelectorAll<HTMLElement>(".keys-slot[data-row]");
        return slots[slots.length - 1]?.dataset.row;
      };
      const beforeKey = firstRowKey();
      expect(beforeKey).toBeDefined();

      // Hide tab (0x0 head and body): scrollMargin must NOT collapse to SCROLL_PAD and shift mounted rows.
      headH = 0;
      headW = 0;
      bodyTop = 0;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([headEl]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      expect(firstRowKey()).toBe(beforeKey);

      // Visible head growth (+600px): Phase-1 sibling sees old first row; Phase 2 commits shifted rows synchronously.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let keyInPhase1: string | undefined;
      const stopProbe = observeElementResize(probe, () => {
        keyInPhase1 = firstRowKey();
      });

      headH = 680;
      headW = 700;
      bodyTop = 680;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([headEl, probe]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      stopProbe();

      expect(keyInPhase1).toBe(beforeKey);
      expect(firstRowKey()).not.toBe(beforeKey);
    } finally {
      store.stop();
    }
  });

  test("planQuantizePickerRail ignores 0-width hidden container without clearing quantized width", async () => {
    const mod = (await import("../src/agent-session/acpmux/pickerRailGeometry")) as Record<string, unknown>;
    const planQuantizePickerRail = mod.planQuantizePickerRail as (
      container: { clientWidth: number; scrollWidth: number },
      viewport: { clientWidth: number; scrollWidth: number },
      narrow: boolean,
    ) => string | null | undefined;
    expect(typeof planQuantizePickerRail).toBe("function");
    expect(planQuantizePickerRail({ clientWidth: 0, scrollWidth: 0 }, { clientWidth: 0, scrollWidth: 0 }, true)).toBe(
      undefined,
    );
    expect(
      planQuantizePickerRail({ clientWidth: 160, scrollWidth: 160 }, { clientWidth: 160, scrollWidth: 320 }, true),
    ).toBe("152px");
    expect(
      planQuantizePickerRail({ clientWidth: 160, scrollWidth: 160 }, { clientWidth: 160, scrollWidth: 320 }, false),
    ).toBe(null);
  });
});
