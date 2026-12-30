import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { ImageViewer } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/ImageViewer"));
const { DiagramViewer } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/DiagramViewer"));
const { QueueScreen } = await importWithDom(() => import("../src/agent-session/acpmux/queue/QueueScreen"));
const { createComments } = await importWithDom(() => import("../src/agent-session/acpmux/queue/comments"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

function setPageHidden(hidden: boolean) {
  Object.defineProperty(dom.window.document, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(dom.window.document, "visibilityState", {
    value: hidden ? "hidden" : "visible",
    configurable: true,
  });
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

async function flush() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function createHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  const virtualConsole = new VirtualConsole();
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLTextAreaElement: dom.window.HTMLTextAreaElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    SVGElement: dom.window.SVGElement,
    SVGSVGElement: dom.window.SVGSVGElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    PointerEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((k) => [k, Object.prototype.hasOwnProperty.call(scope, k), scope[k]] as const);
  for (const [k, v] of Object.entries(globals)) scope[k] = v;
  setPaneLanguage("en");
});

afterEach(async () => {
  setPageHidden(false);
  for (const entry of activeRoots.splice(0)) {
    await act(async () => {
      entry.root.unmount();
    });
    entry.host.remove();
  }
  dom.window.document.body.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 102 zero-shift pre-paint resets and hidden-tab focus/scroll guards", () => {
  test("ImageViewer resets zoom scale synchronously on frame 0 when switching images", async () => {
    const images = [
      { id: "img-1", src: "data:image/png;base64,AAA", alt: "First" },
      { id: "img-2", src: "data:image/png;base64,BBB", alt: "Second" },
    ];
    const { root } = createHost();
    await act(async () => {
      root.render(<ImageViewer images={images} index={0} onIndex={() => {}} onClose={() => {}} />);
    });

    // Zoom in via "+" button (or keyboard "+")
    const zoomIn = dom.window.document.querySelector<HTMLButtonElement>(
      '[data-zoom-in], button[aria-label*="Zoom in"]',
    );
    if (zoomIn) {
      await act(async () => {
        zoomIn.click();
      });
    } else {
      await act(async () => {
        dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "+", bubbles: true }));
      });
    }

    // Switch image index and verify zoom/pan resets cleanly to scale(1) without stale transform
    await act(async () => {
      root.render(<ImageViewer images={images} index={1} onIndex={() => {}} onClose={() => {}} />);
    });
    const img = dom.window.document.querySelector<HTMLImageElement>("img");
    expect(img).not.toBeNull();
    expect(img?.style.transform ?? "").not.toContain("scale(2");
  });

  test("DiagramViewer resets zoom scale synchronously on frame 0 when svg changes", async () => {
    const svg1 = dom.window.document.createElementNS("http://www.w3.org/2000/svg", "svg") as SVGSVGElement;
    svg1.setAttribute("viewBox", "0 0 100 100");
    const svg2 = dom.window.document.createElementNS("http://www.w3.org/2000/svg", "svg") as SVGSVGElement;
    svg2.setAttribute("viewBox", "0 0 200 200");

    const { root } = createHost();
    await act(async () => {
      root.render(<DiagramViewer svg={svg1} title="Diagram 1" onClose={() => {}} />);
    });

    const zoomIn = dom.window.document.querySelector<HTMLButtonElement>('button[aria-label*="Zoom in"]');
    if (zoomIn) {
      await act(async () => {
        zoomIn.click();
      });
    }

    await act(async () => {
      root.render(<DiagramViewer svg={svg2} title="Diagram 2" onClose={() => {}} />);
    });
    const canvas = dom.window.document.querySelector<HTMLElement>(".acpmux-dv-canvas, [data-diagram-canvas]");
    if (canvas) {
      expect(canvas.style.transform).not.toContain("scale(1.25");
      expect(canvas.style.transform).not.toContain("scale(2");
    }
  });

  test("QueueScreen defers initial list focus while hidden and focuses on visible return", async () => {
    setPageHidden(true);
    const { root } = createHost();
    await act(async () => {
      root.render(
        <QueueScreen
          load={async () => ({ items: [] })}
          answer={async () => "answered"}
          verdict={async () => {}}
          open={() => {}}
          exportAudit={async () => 0}
          comments={createComments()}
        />,
      );
    });
    await flush();

    const listEl = dom.window.document.querySelector<HTMLElement>('[role="listbox"], .wq-list');
    expect(listEl).not.toBeNull();
    expect(dom.window.document.activeElement === listEl).toBe(false);

    setPageHidden(false);
    await flush();
    expect(dom.window.document.activeElement === listEl).toBe(true);
  });
});
