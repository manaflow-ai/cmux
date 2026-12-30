import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "HTMLTextAreaElement",
  "HTMLIFrameElement",
  "Event",
  "MessageEvent",
  "KeyboardEvent",
  "MouseEvent",
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "addEventListener",
  "removeEventListener",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let host: HTMLDivElement | null = null;

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function dispatchVisibility(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(doc, "visibilityState", { value: hidden ? "hidden" : "visible", configurable: true });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    HTMLIFrameElement: win.HTMLIFrameElement,
    Event: win.Event,
    MessageEvent: win.MessageEvent,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    ResizeObserver: StubResizeObserver,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    addEventListener: win.addEventListener.bind(win),
    removeEventListener: win.removeEventListener.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = keys.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  dispatchVisibility(document, false);
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  host?.remove();
  host = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

const { RunElsewhereBelow } = await import("../src/agent-session/acpmux/conversation/RunElsewhere");
const { RunElsewhereContext, RunElsewhereStore } =
  await import("../src/agent-session/acpmux/conversation/runElsewhereModel");
const { PromptEditor } = await import("../src/agent-session/acpmux/conversation/UserBubble");
const { createGlassHost } = await import("../src/glass-host/index");
const { GridViewport } = await import("../src/icon-picker/VirtualGrid");
const { layoutGrid } = await import("../src/icon-picker/gridModel");
const { useRenderFrame } = await import("../src/agent-session/acpmux/conversation/renderFrame");

import type { GlassHostWindow, GlassSurfaceState } from "../src/glass-host/index";
import type { RunElsewhere as Runs } from "../src/agent-session/acpmux/conversation/runElsewhereModel";

describe("Wave 82: pre-paint terminal follow and hidden-tab layout guards", () => {
  test("RunElsewhereBelow defers output scrollHeight/clientHeight reads while hidden and follows on visible return", async () => {
    const store = new RunElsewhereStore();
    store.set("tc-1", {
      phase: "ended",
      machine: "remote-box",
      taskId: "task-1",
      output: "line 1\n",
      read: 7,
      decoder: new TextDecoder(),
      exitCode: 0,
    });
    const runs: Runs = {
      store,
      client: {
        plan: async () => {
          throw new Error("unused");
        },
        start: async () => {
          throw new Error("unused");
        },
        output: async () => ({ data: "", nextByte: 0, state: "exited", exitCode: 0 }),
        stop: async () => {},
      },
    };

    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    await act(async () => {
      root!.render(
        <RunElsewhereContext.Provider value={runs}>
          <RunElsewhereBelow toolCallId="tc-1" command="npm test" />
        </RunElsewhereContext.Provider>,
      );
    });

    const pre = host.querySelector<HTMLPreElement>(".cv-run-elsewhere__output")!;
    expect(pre).not.toBeNull();

    let scrollHeightReads = 0;
    let currentHeight = 600;
    Object.defineProperty(pre, "clientHeight", { get: () => 200, configurable: true });
    Object.defineProperty(pre, "scrollHeight", {
      get: () => {
        scrollHeightReads += 1;
        return currentHeight;
      },
      configurable: true,
    });
    pre.scrollTop = 400;

    // Stream new output while hidden -> zero scrollHeight reads, scrollTop unchanged
    dispatchVisibility(document, true);
    currentHeight = 900;
    await act(async () => {
      store.set("tc-1", {
        phase: "ended",
        machine: "remote-box",
        taskId: "task-1",
        output: "line 1\nline 2\n",
        read: 14,
        decoder: new TextDecoder(),
        exitCode: 0,
      });
    });
    expect(scrollHeightReads).toBe(0);
    expect(pre.scrollTop).toBe(400);

    // Return visible -> flushes deferred follow to new bottom
    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(scrollHeightReads).toBeGreaterThan(0);
    expect(pre.scrollTop).toBe(900);

    // User scrolls away while visible -> hidden output does not snap back on visible return
    pre.scrollTop = 50;
    pre.dispatchEvent(new window.Event("scroll"));
    scrollHeightReads = 0;
    dispatchVisibility(document, true);
    currentHeight = 1200;
    await act(async () => {
      store.set("tc-1", {
        phase: "ended",
        machine: "remote-box",
        taskId: "task-1",
        output: "line 1\nline 2\nline 3\n",
        read: 21,
        decoder: new TextDecoder(),
        exitCode: 0,
      });
    });
    expect(scrollHeightReads).toBe(0);
    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(pre.scrollTop).toBe(50);
  });

  test("UserBubble PromptEditor skips textarea scrollHeight sizing while hidden and resizes on visible return", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    let scrollHeightReads = 0;
    const origScrollDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLTextAreaElement.prototype, "scrollHeight");
    Object.defineProperty(dom.window.HTMLTextAreaElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        scrollHeightReads += 1;
        return 112;
      },
    });

    try {
      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(
          <PromptEditor initial="Edit me" canSend autoFocus={false} onCancel={() => {}} onSend={async () => {}} />,
        );
      });
      const textarea = host.querySelector<HTMLTextAreaElement>("textarea")!;
      expect(textarea).not.toBeNull();
      expect(scrollHeightReads).toBe(0);
      expect(textarea.style.height).toBe("");

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrollHeightReads).toBe(1);
      expect(textarea.style.height).toBe("112px");
    } finally {
      if (origScrollDesc)
        Object.defineProperty(dom.window.HTMLTextAreaElement.prototype, "scrollHeight", origScrollDesc);
      else delete (dom.window.HTMLTextAreaElement.prototype as { scrollHeight?: number }).scrollHeight;
    }
  });

  test("glass-host attach skips initial getBoundingClientRect/getComputedStyle while hidden and measures on visible return", async () => {
    const view = dom.window as unknown as GlassHostWindow;
    const reports: GlassSurfaceState[][] = [];
    const glassHost = createGlassHost({
      view,
      transport: (surfaces) => {
        reports.push(surfaces);
        return Promise.resolve();
      },
    });

    const el = document.createElement("div");
    document.body.append(el);

    let rectReads = 0;
    el.getBoundingClientRect = () => {
      rectReads += 1;
      return { left: 10, top: 20, right: 110, bottom: 80, width: 100, height: 60, x: 10, y: 20, toJSON: () => ({}) };
    };

    try {
      dispatchVisibility(document, true);
      const surface = glassHost.attach(el, { level: "popover" });
      // Yield queued flushSoon() microtasks while still hidden -> zero layout reads
      await Promise.resolve();
      await Promise.resolve();
      expect(rectReads).toBe(0);

      dispatchVisibility(document, false);
      await new Promise<void>((resolve) =>
        view.requestAnimationFrame(() => view.requestAnimationFrame(() => resolve())),
      );
      expect(rectReads).toBeGreaterThan(0);
      expect(reports.at(-1)?.[0]).toMatchObject({ id: surface.id, left: 10, top: 20, right: 110, bottom: 80 });
    } finally {
      glassHost.destroy();
      el.remove();
    }
  });

  test("icon-picker GridViewport defers reveal while hidden, replays on visible return, and clears on scrollTo", () => {
    const layout = layoutGrid([{ id: "all", title: "All", items: Array.from({ length: 40 }, (_, i) => i) }], 4, {
      cell: 32,
      header: 24,
    });

    const scroller = document.createElement("div");
    document.body.append(scroller);
    host = scroller;

    let clientHeightReads = 0;
    Object.defineProperty(scroller, "clientWidth", { get: () => 200, configurable: true });
    Object.defineProperty(scroller, "clientHeight", {
      get: () => {
        clientHeightReads += 1;
        return 100;
      },
      configurable: true,
    });
    scroller.scrollTop = 0;

    const viewport = new GridViewport(32);
    viewport.attach(scroller);
    clientHeightReads = 0;

    // Reveal while hidden -> skips clientHeight read and leaves scrollTop untouched
    dispatchVisibility(document, true);
    viewport.reveal(layout, 35);
    expect(clientHeightReads).toBe(0);
    expect(scroller.scrollTop).toBe(0);

    // Return visible -> replays reveal and scrolls down to item 35
    dispatchVisibility(document, false);
    expect(clientHeightReads).toBeGreaterThan(0);
    expect(scroller.scrollTop).toBeGreaterThan(0);

    // Width change while hidden rebuilds layout via onWidth; deferred reveal uses rebuilt row positions
    let width = 200;
    Object.defineProperty(scroller, "clientWidth", { get: () => width, configurable: true });
    let currentLayout = layout;
    viewport.onWidth = (nextWidth) => {
      const cols = nextWidth <= 120 ? 2 : 4;
      currentLayout = layoutGrid([{ id: "all", title: "All", items: Array.from({ length: 40 }, (_, i) => i) }], cols, {
        cell: 32,
        header: 24,
      });
    };
    viewport.getLayout = () => currentLayout;
    const fourColTop = scroller.scrollTop;

    // Trigger resize -> pendingMeasure while hidden, then reveal item 35 with old layout ref
    scroller.scrollTop = 0;
    dispatchVisibility(document, true);
    width = 100;
    // Simulate ResizeObserver/measure deferral by detaching/re-attaching while hidden
    viewport.attach(null);
    viewport.attach(scroller);
    viewport.reveal(layout, 35);
    expect(scroller.scrollTop).toBe(0);
    dispatchVisibility(document, false);
    // 2-column layout puts item 35 much deeper than 4-column layout
    expect(scroller.scrollTop).toBeGreaterThan(fourColTop);

    // Explicit scrollTo while hidden supersedes deferred reveal
    dispatchVisibility(document, true);
    viewport.reveal(currentLayout, 35);
    viewport.scrollTo(0);
    dispatchVisibility(document, false);
    expect(scroller.scrollTop).toBe(0);

    viewport.attach(null);
  });

  test("useRenderFrame skips iframe getBoundingClientRect and ignores cmux-render-action while hidden", async () => {
    const actions: Array<unknown> = [];
    let sentToken: string | undefined;
    let iframeEl: HTMLIFrameElement | null = null;
    let rectReads = 0;

    function FrameHost() {
      const { frame } = useRenderFrame("<p>hi</p>", {
        onAction: async (payload) => {
          actions.push(payload);
        },
      });
      return (
        <iframe
          ref={(node) => {
            (frame as { current: HTMLIFrameElement | null }).current = node;
            iframeEl = node;
          }}
          title="render"
        />
      );
    }

    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    await act(async () => {
      root!.render(<FrameHost />);
    });

    expect(iframeEl).not.toBeNull();
    const fakeContentWindow = {
      postMessage: (payload: { actionToken?: string }) => {
        sentToken = payload.actionToken;
      },
    } as unknown as Window;
    Object.defineProperty(iframeEl!, "contentWindow", { value: fakeContentWindow, configurable: true });
    iframeEl!.getBoundingClientRect = () => {
      rectReads += 1;
      return { left: 0, top: 0, right: 300, bottom: 200, width: 300, height: 200, x: 0, y: 0, toJSON: () => ({}) };
    };

    // Handshake ready -> capture capability token
    window.dispatchEvent(
      new window.MessageEvent("message", {
        origin: "null",
        source: fakeContentWindow,
        data: { type: "cmux-render-ready" },
      }),
    );
    expect(sentToken).toBeDefined();

    // While hidden: action message skips getBoundingClientRect and does not fire onAction
    dispatchVisibility(document, true);
    window.dispatchEvent(
      new window.MessageEvent("message", {
        origin: "null",
        source: fakeContentWindow,
        data: { type: "cmux-render-action", token: sentToken, action: "open-url", url: "https://example.com" },
      }),
    );
    expect(rectReads).toBe(0);
    expect(actions).toEqual([]);

    // While visible: action message checks viewport and invokes onAction
    dispatchVisibility(document, false);
    await act(async () => {
      window.dispatchEvent(
        new window.MessageEvent("message", {
          origin: "null",
          source: fakeContentWindow,
          data: { type: "cmux-render-action", token: sentToken, action: "open-url", url: "https://example.com" },
        }),
      );
      await settleReact();
    });
    expect(rectReads).toBe(1);
    expect(actions).toEqual([{ action: "open-url", url: "https://example.com" }]);
  });
});
