// l10n-allow-file: test fixtures.
import { afterEach, beforeEach, describe, expect, jest, test } from "bun:test";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerQueue } from "../src/agent-session/acpmux/ComposerQueue";
import { QuickModelColumns } from "../src/agent-session/acpmux/QuickModelColumns";
import type { QuickFamily } from "../src/agent-session/acpmux/quickModelMenuModel";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { WorkingCountsContext } from "../src/agent-session/acpmux/conversation/workingForModel";
import { mountUpdateSurface, SurfaceOps } from "../src/pages/changelog/surface";
import type { UpdateHighlights } from "../src/pages/changelog/updateHighlights";
import type { PageClient } from "../src/pages/shared/pageClient";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
let saved: Map<string, unknown>;
let dom: JSDOM;
let root: Root;
let hiddenFlag = false;

interface ResizeRecord {
  target: Element;
  callback: ResizeObserverCallback;
}

let resizeRecords: ResizeRecord[] = [];

function makeMockResizeObserver() {
  return class MockResizeObserver {
    private readonly callback: ResizeObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(callback: ResizeObserverCallback) {
      this.callback = callback;
    }
    observe(target: Element) {
      this.targets.add(target);
      resizeRecords.push({ target, callback: this.callback });
    }
    unobserve(target: Element) {
      this.targets.delete(target);
      resizeRecords = resizeRecords.filter((r) => !(r.target === target && r.callback === this.callback));
    }
    disconnect() {
      for (const target of this.targets) this.unobserve(target);
    }
  };
}

function fireResize(target: Element, width = 400, height = 300) {
  const entry = {
    target,
    contentRect: {
      width,
      height,
      top: 0,
      left: 0,
      right: width,
      bottom: height,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    } as DOMRectReadOnly,
    borderBoxSize: [{ inlineSize: width, blockSize: height }],
    contentBoxSize: [{ inlineSize: width, blockSize: height }],
    devicePixelContentBoxSize: [],
  } as unknown as ResizeObserverEntry;
  const snapshot = resizeRecords.slice();
  for (const record of snapshot) {
    if (record.target === target) {
      record.callback([entry], {} as ResizeObserver);
    }
  }
}

function setVisibility(hidden: boolean) {
  hiddenFlag = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

beforeEach(() => {
  hiddenFlag = false;
  resizeRecords = [];
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  const MockRO = makeMockResizeObserver();
  (dom.window as unknown as Record<string, unknown>).ResizeObserver = MockRO;

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLInputElement",
    "Event",
    "MouseEvent",
    "PointerEvent",
    "FocusEvent",
    "KeyboardEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  saved = new Map(keys.map((k) => [k, scope[k]]));
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
    FocusEvent: dom.window.FocusEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: MockRO,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  jest.useRealTimers();
  await act(async () => {
    root.unmount();
  });
  await settleReact();
  for (const [k, v] of saved) {
    if (v === undefined) delete scope[k];
    else scope[k] = v;
  }
  dom.window.close();
});

describe("Wave 35 hidden-tab resize & measurement guards", () => {
  test("ComposerQueue skips hidden-tab resize fitting and reconciles on visibility restore", async () => {
    await act(async () => {
      root.render(
        <ComposerQueue
          queue={[
            { id: "p-1", prompt: "First queued prompt" },
            { id: "p-2", prompt: "Second queued prompt" },
          ]}
          chat="c"
          t={(key) => key}
          onChange={async () => true}
          onRemove={async () => true}
        />,
      );
    });

    const list = dom.window.document.querySelector<HTMLElement>("ol")!;
    const rows = [...list.querySelectorAll<HTMLElement>(":scope > .acpmux-queued")];
    expect(rows.length).toBe(2);

    let widthReads = 0;
    let currentWidth = 420;
    Object.defineProperty(list, "clientWidth", {
      configurable: true,
      get: () => {
        widthReads += 1;
        return currentWidth;
      },
    });
    for (const row of rows) {
      row.getBoundingClientRect = () =>
        ({
          top: 0,
          left: 0,
          right: currentWidth,
          bottom: 44,
          width: currentWidth,
          height: 44,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        }) as DOMRect;
    }

    await act(async () => {
      setVisibility(true);
    });
    const readsBeforeHidden = widthReads;
    await act(async () => {
      currentWidth = 560;
      fireResize(list, 560, 120);
      fireResize(rows[0]!, 560, 44);
    });
    expect(widthReads).toBe(readsBeforeHidden);

    await act(async () => {
      setVisibility(false);
    });
    expect(widthReads).toBeGreaterThan(readsBeforeHidden);
  });

  test("QuickModelColumns defers frame minHeight measurement while hidden and reconciles on restore", async () => {
    const family: QuickFamily = {
      id: "claude",
      name: "Claude",
      models: [
        { family: "claude", id: "sonnet", name: "Sonnet" },
        { family: "claude", id: "opus", name: "Opus" },
      ],
      more: [],
    };
    const triggerRef = createRef<HTMLButtonElement>();

    await act(async () => {
      root.render(
        <div className="acpmux-chat-col">
          <QuickModelColumns
            open
            onOpenChange={() => {}}
            trigger={triggerRef}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={{
              models: [],
              current: "sonnet",
              onModel() {},
              families: {
                list: [family],
                current: "claude",
                onPick() {},
                stars: { has: () => false, toggle() {} },
              },
            }}
            onMore={() => {}}
          >
            Model
          </QuickModelColumns>
        </div>,
      );
    });

    const frame = dom.window.document.querySelector<HTMLElement>(".acpmux-cols-frame");
    expect(frame).toBeTruthy();
    if (!frame) return;
    frame.dataset.panel = "models";

    let rectCalls = 0;
    let frameHeight = 320;
    frame.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        top: 0,
        left: 0,
        right: 480,
        bottom: frameHeight,
        width: 480,
        height: frameHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    await act(async () => {
      setVisibility(true);
    });
    const beforeHidden = rectCalls;
    await act(async () => {
      frameHeight = 410;
      fireResize(frame, 480, 410);
    });
    expect(rectCalls).toBe(beforeHidden);
    expect(frame.style.minHeight).toBe("");

    await act(async () => {
      setVisibility(false);
    });
    expect(rectCalls).toBeGreaterThan(beforeHidden);
    expect(frame.style.minHeight).toContain("410px");
  });

  test("Thinking LineBoxes defers hidden-tab count offset reads and reconciles on visibility restore", async () => {
    await act(async () => {
      root.render(
        <WorkingCountsContext.Provider value={{ preview: { url: "http://localhost:5173", open: () => {} } }}>
          <Thinking since={1_000} now={() => 5_000} />
        </WorkingCountsContext.Provider>,
      );
    });

    const countSpan = dom.window.document.querySelector<HTMLElement>(".cv-worked__count")!;
    const line = countSpan.parentElement as HTMLDivElement;
    expect(line).toBeTruthy();
    expect(countSpan).toBeTruthy();

    let offsetReads = 0;
    Object.defineProperty(countSpan, "offsetLeft", {
      configurable: true,
      get: () => {
        offsetReads += 1;
        return 120;
      },
    });

    await act(async () => {
      setVisibility(true);
    });
    const beforeHidden = offsetReads;
    await act(async () => {
      fireResize(line, 520, 20);
    });
    expect(offsetReads).toBe(beforeHidden);

    await act(async () => {
      setVisibility(false);
    });
    expect(offsetReads).toBeGreaterThan(beforeHidden);
  });

  test("mountUpdateSurface sends initial size report while hidden, then defers subsequent hidden resizes until visible", async () => {
    jest.useFakeTimers();
    const surfaceRoot = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(surfaceRoot);
    let rootHeight = 140;
    let rectCalls = 0;
    surfaceRoot.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        top: 0,
        left: 0,
        right: 320,
        bottom: rootHeight,
        width: 320,
        height: rootHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const sizeCalls: Array<{ height: number }> = [];
    const data: UpdateHighlights = {
      version: "2.0.0-nightly.101",
      build: "101",
      fromVersion: "2.0.0-nightly.100",
      fromBuild: "100",
      source: "whatsNew",
      language: "en",
      items: [{ id: "i-1", title: "Faster tabs", summary: "Instant switch", category: "improved" }],
      rest: [],
      moreCount: 0,
      changelog: { from: "2.0.0-nightly.100", to: "2.0.0-nightly.101" },
    };

    const client: PageClient = {
      async call<R>(op: string, params?: unknown): Promise<R> {
        if (op === SurfaceOps.get) return data as unknown as R;
        if (op === SurfaceOps.size) {
          sizeCalls.push(params as { height: number });
          return {} as R;
        }
        throw new Error("no span notes in test");
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    // Initial presentation report must still fire while hidden so the host can show the card.
    hiddenFlag = true;
    await act(async () => {
      mountUpdateSurface(surfaceRoot, "ready", client);
      for (let i = 0; i < 8; i++) await Promise.resolve();
    });
    expect(sizeCalls.length).toBe(1);
    expect(sizeCalls[0]!.height).toBe(140);

    // Subsequent resizes while hidden must not read layout or send IPC.
    const callsBeforeResize = rectCalls;
    await act(async () => {
      rootHeight = 220;
      fireResize(surfaceRoot, 320, 220);
    });
    expect(rectCalls).toBe(callsBeforeResize);
    expect(sizeCalls.length).toBe(1);

    // Restoring visibility reconciles and reports the new height.
    await act(async () => {
      setVisibility(false);
      for (let i = 0; i < 4; i++) await Promise.resolve();
    });
    expect(sizeCalls.length).toBe(2);
    expect(sizeCalls[1]!.height).toBe(220);
    jest.clearAllTimers();
    surfaceRoot.remove();
  });

  test("mountUpdateSurface still reports first positive height while hidden after an initial empty resize before get resolves", async () => {
    jest.useFakeTimers();
    const surfaceRoot = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(surfaceRoot);
    let rootHeight = 0;
    surfaceRoot.getBoundingClientRect = () =>
      ({
        top: 0,
        left: 0,
        right: 320,
        bottom: rootHeight,
        width: 320,
        height: rootHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    const sizeCalls: Array<{ height: number }> = [];
    let resolveGet: ((data: UpdateHighlights) => void) | undefined;
    const data: UpdateHighlights = {
      version: "2.0.0-nightly.102",
      build: "102",
      fromVersion: "2.0.0-nightly.101",
      fromBuild: "101",
      source: "whatsNew",
      language: "en",
      items: [{ id: "i-2", title: "Instant popover", summary: "Opens reliably", category: "fixed" }],
      rest: [],
      moreCount: 0,
      changelog: { from: "2.0.0-nightly.101", to: "2.0.0-nightly.102" },
    };

    const client: PageClient = {
      async call<R>(op: string, params?: unknown): Promise<R> {
        if (op === SurfaceOps.get) {
          return new Promise<R>((resolve) => {
            resolveGet = (value) => resolve(value as unknown as R);
          });
        }
        if (op === SurfaceOps.size) {
          sizeCalls.push(params as { height: number });
          return {} as R;
        }
        throw new Error("no span notes in test");
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    hiddenFlag = true;
    await act(async () => {
      mountUpdateSurface(surfaceRoot, "ready", client);
      // Empty root resize fires before SurfaceOps.get resolves, recording a 0-height report.
      fireResize(surfaceRoot, 320, 0);
    });
    expect(sizeCalls.map((c) => c.height)).toEqual([0]);

    // Populated data arrives while still hidden: must still send first positive height so host presents it.
    await act(async () => {
      rootHeight = 165;
      resolveGet!(data);
      for (let i = 0; i < 8; i++) await Promise.resolve();
    });
    expect(sizeCalls.map((c) => c.height)).toEqual([0, 165]);

    // Subsequent hidden resizes are now deferred until visible.
    await act(async () => {
      rootHeight = 210;
      fireResize(surfaceRoot, 320, 210);
    });
    expect(sizeCalls.map((c) => c.height)).toEqual([0, 165]);

    await act(async () => {
      setVisibility(false);
      for (let i = 0; i < 4; i++) await Promise.resolve();
    });
    expect(sizeCalls.map((c) => c.height)).toEqual([0, 165, 210]);
    jest.clearAllTimers();
    surfaceRoot.remove();
  });
});
