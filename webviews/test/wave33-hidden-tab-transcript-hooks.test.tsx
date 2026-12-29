import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { useRowFit, useRowWrap } from "../src/agent-session/acpmux/composerRowFit";
import { McpCallRow } from "../src/agent-session/acpmux/conversation/McpCallRows";
import { ToolRow } from "../src/agent-session/acpmux/conversation/ToolRow";
import { resetHeaderStateForTests, setHeaderState } from "../src/agent-session/acpmux/header/headerState";
import type { AcpmuxActivity, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { setSessionInfoOpen } from "../src/agent-session/acpmux/session-info/sessionInfoState";
import { useSessionInfo } from "../src/agent-session/acpmux/session-info/useSessionInfo";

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
  "MutationObserver",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | null = null;
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let saved: Array<[string, boolean, unknown]> = [];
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

beforeEach(() => {
  hiddenFlag = false;
  observedRecords.clear();
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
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
    MutationObserver: win.MutationObserver,
    ResizeObserver: makeMockResizeObserver(),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    getComputedStyle: win.getComputedStyle.bind(win),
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
  resetHeaderStateForTests();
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

describe("Wave 33 hidden-tab transcript and composer resize guards", () => {
  test("useSessionInfo useNarrowPane defers hidden-tab shell resizes and reconciles when visible", async () => {
    setHeaderState({ inspector: true });
    setSessionInfoOpen(true);
    let shellWidth = 1400;
    const shell = dom!.window.document.createElement("div");
    Object.defineProperty(shell, "clientWidth", { configurable: true, get: () => shellWidth });
    Object.defineProperty(shell, "clientHeight", { configurable: true, get: () => 800 });
    container!.appendChild(shell);

    const snapshot = {
      sessionId: "sess-w33",
      connection: "connected",
      rows: [],
      summary: { sessionId: "sess-w33", status: "idle" },
    } as unknown as AcpmuxSnapshot;

    let latestAsked: boolean | undefined;
    function Harness() {
      const info = useSessionInfo({
        snapshot,
        shell,
        grants: [],
      });
      latestAsked = info.on ? (info.panel as { props?: { asked?: boolean } })?.props?.asked : undefined;
      return <div data-asked={String(latestAsked)} />;
    }

    await act(async () => {
      root!.render(<Harness />);
    });
    expect(latestAsked).toBe(false);

    // Hide tab and shrink shell below side-by-side threshold: no hidden-tab flushSync (asked stays false).
    setDocumentHidden(dom!.window.document, true);
    shellWidth = 420;
    await act(async () => {
      fireResize(shell, shellWidth, 800);
    });
    expect(latestAsked).toBe(false);

    // Returning to visible reconciles narrow mode synchronously (narrowing while shown sets asked=true).
    await act(async () => {
      setDocumentHidden(dom!.window.document, false);
    });
    expect(latestAsked).toBe(true);
  });

  test("McpCallRow defers hidden-tab clipped-label resize flushSync and reconciles when visible", async () => {
    let labelClientW = 240;
    let labelScrollW = 160;
    const protoClientW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientWidth");
    const protoScrollW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "scrollWidth");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? labelClientW : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? labelScrollW : 0;
      },
    });

    const item: AcpmuxActivity = {
      kind: "tool",
      text: "mcp__demo__ping",
      tool: {
        id: "mcp-w33",
        title: "mcp__demo__ping",
        kind: "other",
        status: "completed",
      },
    };

    try {
      await act(async () => {
        root!.render(<McpCallRow item={item} />);
      });
      const label = container!.querySelector(".cv-tool__text") as HTMLElement;
      expect(label).toBeTruthy();
      expect(container!.querySelector("button")).toBeNull();

      // Hide tab and narrow label so it clips: row must NOT flip to button while hidden.
      setDocumentHidden(dom!.window.document, true);
      labelClientW = 80;
      labelScrollW = 240;
      await act(async () => {
        fireResize(label, labelClientW, 20);
      });
      expect(container!.querySelector("button")).toBeNull();

      // Returning to visible reconciles clipped state synchronously.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(container!.querySelector("button")).toBeTruthy();
    } finally {
      if (protoClientW) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", protoClientW);
      if (protoScrollW) Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", protoScrollW);
    }
  });

  test("ToolRow defers hidden-tab clipped-label resize flushSync and reconciles when visible", async () => {
    let labelClientW = 240;
    let labelScrollW = 160;
    const protoClientW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientWidth");
    const protoScrollW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "scrollWidth");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? labelClientW : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? labelScrollW : 0;
      },
    });

    const item: AcpmuxActivity = {
      kind: "tool",
      text: "Check workspace status",
      tool: {
        id: "tool-w33",
        title: "Check workspace status",
        kind: "other",
        status: "completed",
      },
    };

    try {
      await act(async () => {
        root!.render(<ToolRow item={item} />);
      });
      const label = container!.querySelector(".cv-tool__text") as HTMLElement;
      expect(label).toBeTruthy();
      expect(container!.querySelector("button")).toBeNull();

      // Hide tab and narrow label so it clips: row must NOT flip to button while hidden.
      setDocumentHidden(dom!.window.document, true);
      labelClientW = 80;
      labelScrollW = 240;
      await act(async () => {
        fireResize(label, labelClientW, 20);
      });
      expect(container!.querySelector("button")).toBeNull();

      // Returning to visible reconciles clipped state synchronously.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(container!.querySelector("button")).toBeTruthy();
    } finally {
      if (protoClientW) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", protoClientW);
      if (protoScrollW) Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", protoScrollW);
    }
  });

  test("useRowFit and useRowWrap defer hidden-tab resizes and reconcile on visibility restore", async () => {
    let barWidth = 600;
    let hostWidth = 600;
    let roomWidth = 600;
    const protoClientW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "clientWidth");
    const protoScrollW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "scrollWidth");
    const protoOffsetW = Object.getOwnPropertyDescriptor(dom!.window.HTMLElement.prototype, "offsetWidth");
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-bar") || this.classList.contains("acpmux-composer")) return barWidth;
        if (this.classList.contains("test-host")) return hostWidth;
        return 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-bar")) return 520;
        if (this.classList.contains("test-chip")) return 260;
        return 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-chip")) return 260;
        if (this.classList.contains("test-bar")) return barWidth;
        return 0;
      },
    });
    const origGetBCR = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("test-chip")) {
        return {
          width: 260,
          height: 24,
          top: 0,
          left: 0,
          right: 260,
          bottom: 24,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      }
      if (this.classList.contains("test-bar")) {
        return {
          width: barWidth,
          height: 32,
          top: 0,
          left: 0,
          right: barWidth,
          bottom: 32,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origGetBCR.call(this);
    };

    function Harness() {
      const barRef = useRef<HTMLDivElement>(null);
      useRowFit(barRef);
      useRowWrap(
        barRef,
        (el) => el.closest<HTMLElement>(".test-host"),
        () => roomWidth,
      );
      return (
        <div className="nt-screen">
          <div className="acpmux-composer">
            <div className="test-host">
              <div ref={barRef} className="test-bar">
                <button type="button" className="test-chip">
                  Model
                </button>
                <button type="button" className="test-chip">
                  Mode
                </button>
              </div>
            </div>
          </div>
        </div>
      );
    }

    try {
      await act(async () => {
        root!.render(<Harness />);
      });
      const screen = container!.querySelector(".nt-screen") as HTMLElement;
      const host = container!.querySelector(".test-host") as HTMLElement;
      const bar = container!.querySelector(".test-bar") as HTMLElement;
      expect(host.hasAttribute("data-row-wrap")).toBe(false);
      const initialFitStep = bar.getAttribute("data-fit-model") ?? "";

      // Hide tab and shrink screen/host/bar so wrap and fit steps would both change.
      setDocumentHidden(dom!.window.document, true);
      barWidth = 180;
      hostWidth = 180;
      roomWidth = 180;
      await act(async () => {
        fireResize(screen, 180, 400);
        fireResize(bar, 180, 32);
      });
      expect(host.hasAttribute("data-row-wrap")).toBe(false);
      expect(bar.getAttribute("data-fit-model") ?? "").toBe(initialFitStep);

      // Returning to visible reconciles both data-row-wrap and composer fit attributes immediately.
      await act(async () => {
        setDocumentHidden(dom!.window.document, false);
      });
      expect(host.hasAttribute("data-row-wrap")).toBe(true);
      expect(bar.getAttribute("data-fit-model") ?? "").not.toBe(initialFitStep);
    } finally {
      if (protoClientW) Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", protoClientW);
      if (protoScrollW) Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", protoScrollW);
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origGetBCR;
      if (protoOffsetW) Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", protoOffsetW);
    }
  });
});
