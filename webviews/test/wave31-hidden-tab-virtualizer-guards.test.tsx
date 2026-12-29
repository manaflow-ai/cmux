// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import React, { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { MachineDetail } from "../src/pages/cloud/detail";
import type { CloudStore } from "../src/pages/cloud/store";
import type { Strings } from "../src/pages/shared/i18n";
import { settleReact } from "./support/domTeardown";

type ROCallback = ResizeObserverCallback;

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
let saved: Array<[string, boolean, unknown]> = [];
let roRecords: Array<{ cb: ROCallback; targets: Set<Element> }> = [];
let docHidden = false;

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
      return this;
    },
  } as DOMRect;
}

function setVisibility(hidden: boolean) {
  docHidden = hidden;
  if (!dom) return;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

function triggerResize(targets: Element[]) {
  const emptyRect = makeRect(0, 0, 0, 0);
  for (const rec of roRecords.slice()) {
    const matched = targets.filter((t) => rec.targets.has(t));
    if (matched.length === 0) continue;
    rec.cb(
      matched.map(
        (target) =>
          ({
            target,
            contentRect: emptyRect,
            borderBoxSize: [],
            contentBoxSize: [],
            devicePixelContentBoxSize: [],
          }) as unknown as ResizeObserverEntry,
      ),
      {} as ResizeObserver,
    );
  }
}

function installDom() {
  roRecords = [];
  docHidden = false;
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => docHidden,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (docHidden ? "hidden" : "visible"),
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
      dispatchEvent: () => false,
    }),
  });
  win.HTMLElement.prototype.scrollIntoView = () => undefined;

  class MockResizeObserver implements ResizeObserver {
    private readonly rec: { cb: ROCallback; targets: Set<Element> };
    constructor(cb: ROCallback) {
      this.rec = { cb, targets: new Set() };
      roRecords.push(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      roRecords = roRecords.filter((r) => r !== this.rec);
    }
  }
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: MockResizeObserver });

  saved = KEYS.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: MockResizeObserver,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = undefined;
  }
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  saved = [];
  roRecords = [];
  dom?.window.close();
  dom = undefined;
});

const STRINGS: Strings = { language: "en", t: (key: string) => key, format: (key: string) => key };

describe("Wave 31 hidden-tab flushSync guards across virtualized lists", () => {
  test("Tree skips ResizeObserver margin updates while hidden and reconciles on visibility restore", async () => {
    const win = installDom();
    const { Tree } = await import("../src/ui/Tree");
    const host = win.document.getElementById("root")!;

    const scroller = win.document.createElement("div");
    scroller.style.overflowY = "auto";
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 400 });
    Object.defineProperty(scroller, "clientWidth", { configurable: true, value: 300 });
    scroller.getBoundingClientRect = () => makeRect(0, 0, 300, 400);
    host.appendChild(scroller);

    let treeTop = 24;
    let marginReads = 0;
    const lines = Array.from({ length: 40 }, (_, i) => ({
      kind: "item" as const,
      key: `file-${i}`,
      text: `file-${i}.ts`,
      depth: 0,
      expandable: false,
      expanded: false,
      content: <span>{`file-${i}.ts`}</span>,
    }));

    const origRect = win.HTMLElement.prototype.getBoundingClientRect;
    win.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.getAttribute("role") === "tree") {
        marginReads += 1;
        return makeRect(0, treeTop, 300, 1000);
      }
      return origRect.call(this);
    };

    try {
      root = createRoot(scroller);
      await act(async () => {
        root!.render(
          <Tree
            label="Files"
            lines={lines}
            selected="file-0"
            onSelect={() => {}}
            onExpand={() => {}}
            onActivate={() => {}}
          />,
        );
      });
      const treeEl = scroller.querySelector<HTMLElement>("[role=tree]")!;
      expect(treeEl).not.toBeNull();

      setVisibility(true);
      const readsBeforeHiddenResize = marginReads;
      treeTop = 180;
      act(() => {
        triggerResize([treeEl, scroller]);
      });
      expect(marginReads).toBe(readsBeforeHiddenResize);

      act(() => {
        setVisibility(false);
      });
      expect(marginReads).toBeGreaterThan(readsBeforeHiddenResize);
    } finally {
      win.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("FilesSection skips ResizeObserver metric updates while hidden and reconciles on visibility restore", async () => {
    const win = installDom();
    const { FilesSection } = await import("../src/pages/cloud/FilesSection");
    const host = win.document.getElementById("root")!;

    const scroller = win.document.createElement("div");
    scroller.className = "body";
    scroller.style.overflowY = "auto";
    let viewportH = 240;
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => viewportH });
    Object.defineProperty(scroller, "clientWidth", { configurable: true, value: 600 });
    scroller.getBoundingClientRect = () => makeRect(0, 0, 600, viewportH);
    host.appendChild(scroller);

    let listTop = 40;
    let reads = 0;
    const origRect = win.HTMLElement.prototype.getBoundingClientRect;
    win.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("cloud-files")) {
        reads += 1;
        return makeRect(0, listTop, 600, 2000);
      }
      return origRect.call(this);
    };

    const entries = Array.from({ length: 120 }, (_, i) => ({
      name: `file-${i}.txt`,
      path: `/home/cmux/file-${i}.txt`,
      kind: "file" as const,
      size: 100,
    }));
    const detail: MachineDetail = {
      machine: "machine-w31",
      loading: false,
      files: {
        path: "/home/cmux",
        loading: false,
        entries,
      },
    };
    const store = { files: {} } as unknown as CloudStore;

    try {
      root = createRoot(scroller);
      await act(async () => {
        root!.render(<FilesSection detail={detail} store={store} unavailable={[]} transfers={[]} strings={STRINGS} />);
      });
      const listEl = scroller.querySelector<HTMLElement>(".cloud-files")!;
      expect(listEl).not.toBeNull();
      const rowsBefore = scroller.querySelectorAll(".cloud-file").length;
      expect(rowsBefore).toBeGreaterThan(0);

      setVisibility(true);
      const readsBefore = reads;
      listTop = 5000;
      act(() => {
        triggerResize([listEl, scroller]);
      });
      expect(reads).toBe(readsBefore);
      expect(scroller.querySelectorAll(".cloud-file").length).toBe(rowsBefore);

      act(() => {
        setVisibility(false);
      });
      expect(reads).toBeGreaterThan(readsBefore);
      expect(scroller.querySelectorAll(".cloud-file").length).toBeLessThan(rowsBefore);
    } finally {
      win.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("PasswordsPage WindowedList skips ResizeObserver updates while hidden and reconciles on visibility restore", async () => {
    const win = installDom();
    const { PasswordsPage } = await import("../src/pages/passwords/PasswordsPage");
    const host = win.document.getElementById("root")!;

    let spaceOffsetTop = 40;
    let offsetReads = 0;
    const origRect = win.HTMLElement.prototype.getBoundingClientRect;
    const origOffsetTop = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "offsetTop");
    const origClientHeight = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "clientHeight");

    Object.defineProperty(win.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("pw-scroll")) return 260;
        return origClientHeight?.get?.call(this) ?? 0;
      },
    });
    Object.defineProperty(win.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.getAttribute("role") === "list" || this.classList.contains("pw-list")) {
          offsetReads += 1;
          return spaceOffsetTop;
        }
        return origOffsetTop?.get?.call(this) ?? 0;
      },
    });
    win.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("pw-scroll")) return makeRect(0, 0, 600, 260);
      return origRect.call(this);
    };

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
    } as never;

    try {
      root = createRoot(host);
      await act(async () => {
        root!.render(<PasswordsPage store={store} strings={STRINGS} />);
      });
      const scroller = host.querySelector<HTMLElement>(".pw-scroll")!;
      const sectionChild = scroller.firstElementChild as HTMLElement;
      expect(sectionChild).not.toBeNull();
      const rowsBefore = host.querySelectorAll("[data-size]").length;
      expect(rowsBefore).toBeGreaterThan(0);

      setVisibility(true);
      const readsBefore = offsetReads;
      spaceOffsetTop = 2400;
      act(() => {
        triggerResize([sectionChild]);
      });
      expect(offsetReads).toBe(readsBefore);
      expect(host.querySelectorAll("[data-size]").length).toBe(rowsBefore);

      act(() => {
        setVisibility(false);
      });
      expect(offsetReads).toBeGreaterThan(readsBefore);
      expect(host.querySelectorAll("[data-size]").length).toBeLessThan(rowsBefore);
    } finally {
      win.HTMLElement.prototype.getBoundingClientRect = origRect;
      if (origOffsetTop) Object.defineProperty(win.HTMLElement.prototype, "offsetTop", origOffsetTop);
      if (origClientHeight) Object.defineProperty(win.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("KeybindingsPage skips head ResizeObserver updates while hidden and reconciles on visibility restore", async () => {
    const win = installDom();
    const { UiProvider } = await import("../src/ui/UiProvider");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const stringsTable = (await import("../src/pages/keybindings/generated/strings.json")).default;
    const { KeybindingsPage } = await import("../src/pages/keybindings/KeybindingsPage");
    const { MockKeybindingsProvider } = await import("../src/pages/keybindings/mockProvider");
    const { KeybindingsStore } = await import("../src/pages/keybindings/store");
    const host = win.document.getElementById("root")!;

    let bodyTop = 80;
    let offsetReads = 0;
    const origOffsetTop = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "offsetTop");
    const origClientH = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "clientHeight");
    const origClientW = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "clientWidth");
    Object.defineProperty(win.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("keys-flat-head") ? 80 : 400;
      },
    });
    Object.defineProperty(win.HTMLElement.prototype, "clientWidth", { configurable: true, value: 700 });
    Object.defineProperty(win.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("keys-body")) {
          offsetReads += 1;
          return bodyTop;
        }
        return 0;
      },
    });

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
    const strings = createStrings(stringsTable, ["en"]);

    try {
      await store.start();
      store.setText("demo");
      root = createRoot(host);
      await act(async () => {
        root!.render(
          <UiProvider container={host}>
            <KeybindingsPage store={store} strings={strings} />
          </UiProvider>,
        );
      });
      const kbBody = host.querySelector<HTMLElement>(".keys-body")!;
      const kbHead = kbBody.previousElementSibling as HTMLElement;
      expect(kbBody).not.toBeNull();
      expect(kbHead).not.toBeNull();

      setVisibility(true);
      const readsBefore = offsetReads;
      bodyTop = 240;
      act(() => {
        triggerResize([kbHead]);
      });
      expect(offsetReads).toBe(readsBefore);

      act(() => {
        setVisibility(false);
      });
      expect(offsetReads).toBeGreaterThan(readsBefore);
    } finally {
      store.stop();
      if (origOffsetTop) Object.defineProperty(win.HTMLElement.prototype, "offsetTop", origOffsetTop);
      if (origClientH) Object.defineProperty(win.HTMLElement.prototype, "clientHeight", origClientH);
      if (origClientW) Object.defineProperty(win.HTMLElement.prototype, "clientWidth", origClientW);
    }
  });

  test("useDayWindow skips ResizeObserver top measurement while hidden and reconciles on visibility restore", async () => {
    const win = installDom();
    const { useDayWindow } = await import("../src/pages/changelog/journalDays");
    const host = win.document.getElementById("root")!;

    let listTop = 120;
    let reads = 0;
    let daySlots = 0;
    const days = Array.from({ length: 50 }, (_, i) => ({
      day: `2026-11-${String((i % 28) + 1).padStart(2, "0")}-${i}`,
      builds: [{ build: String(1000 - i), version: `1.0.${1000 - i}`, date: "2026-12-28", channel: "nightly" }],
    }));

    function Harness() {
      const ref = useRef<HTMLDivElement | null>(null);
      const winState = useDayWindow(ref, days as never, 120);
      daySlots = winState.days.length;
      return (
        <main>
          <div
            ref={(el) => {
              ref.current = el;
              if (el) {
                el.getBoundingClientRect = () => {
                  reads += 1;
                  return makeRect(0, listTop, 700, 1200);
                };
              }
            }}
            data-testid="day-list"
          />
        </main>
      );
    }

    root = createRoot(host);
    await act(async () => {
      root!.render(<Harness />);
    });
    expect(daySlots).toBeLessThan(days.length);
    expect(reads).toBeGreaterThan(0);
    const mainEl = host.querySelector("main")!;

    setVisibility(true);
    const readsBefore = reads;
    listTop = 240;
    act(() => {
      triggerResize([mainEl]);
    });
    expect(reads).toBe(readsBefore);

    act(() => {
      setVisibility(false);
    });
    expect(reads).toBeGreaterThan(readsBefore);
  });
});
