import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { createStrings } from "../src/pages/shared/i18n";
import table from "../src/pages/markdown/generated/strings.json";
import type { HatQuestionActions } from "../src/agent-session/acpmux/question/HatQuestions";
import type { HatQuestion } from "../src/agent-session/acpmux/question/hatModel";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Event",
  "KeyboardEvent",
  "MouseEvent",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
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
    SVGElement: win.SVGElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    ResizeObserver: StubResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

const { DiagramViewer } = await import("../src/agent-session/acpmux/conversation/DiagramViewer");
const { ImageViewer } = await import("../src/agent-session/acpmux/conversation/ImageViewer");
const { DiagramLightboxHost } = await import("../src/pages/markdown/DiagramLightbox");
const { DiagramLightboxStore } = await import("../src/pages/markdown/diagramLightboxStore");
const { HatQuestions } = await import("../src/agent-session/acpmux/question/HatQuestions");

describe("Wave 84: zero-shift viewer view resets and HatQuestions hidden-tab rAF guards", () => {
  test("DiagramViewer resets zoom/pan synchronously on svg swap before post-paint effects", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    const svgA = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const svgB = document.createElementNS("http://www.w3.org/2000/svg", "svg");

    await act(async () => {
      root!.render(<DiagramViewer svg={svgA} title="First" onClose={() => {}} />);
    });

    const stage = document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
    expect(stage).not.toBeNull();
    // Zoom in via + key on stage
    await act(async () => {
      stage.dispatchEvent(new window.KeyboardEvent("keydown", { key: "+", bubbles: true, cancelable: true }));
    });
    const card = document.querySelector<HTMLElement>(".acpmux-diagram-viewer-card")!;
    expect(card).not.toBeNull();
    expect(card.style.transform).not.toBe("translate(0px, 0px) scale(1)");

    // Swap svg synchronously via flushSync (before passive useEffect runs) -> already fitted on first paint
    flushSync(() => {
      root!.render(<DiagramViewer svg={svgB} title="Second" onClose={() => {}} />);
    });
    expect(card.style.transform).toBe("translate(0px, 0px) scale(1)");
  });

  test("ImageViewer resets zoom/pan synchronously on index swap before post-paint effects", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    const images = [
      { src: "data:image/png;base64,a", alt: "First" },
      { src: "data:image/png;base64,b", alt: "Second" },
    ];

    await act(async () => {
      root!.render(<ImageViewer images={images} index={0} onIndex={() => {}} onClose={() => {}} />);
    });

    const stage = document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
    expect(stage).not.toBeNull();
    // Zoom in via + key on stage
    await act(async () => {
      stage.dispatchEvent(new window.KeyboardEvent("keydown", { key: "+", bubbles: true, cancelable: true }));
    });
    const img = stage.querySelector<HTMLImageElement>("img")!;
    expect(img).not.toBeNull();
    expect(img.style.transform).not.toBe("translate(0px, 0px) scale(1)");

    // Step to index 1 synchronously via flushSync -> already fitted on first paint
    flushSync(() => {
      root!.render(<ImageViewer images={images} index={1} onIndex={() => {}} onClose={() => {}} />);
    });
    expect(img.style.transform).toBe("translate(0px, 0px) scale(1)");
  });

  test("DiagramLightboxHost resets zoom/pan synchronously on diagram swap before post-paint effects", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    const store = new DiagramLightboxStore();
    const strings = createStrings(table as Record<string, Record<string, string>>, ["en"]);
    const svgA = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const svgB = document.createElementNS("http://www.w3.org/2000/svg", "svg");

    await act(async () => {
      root!.render(<DiagramLightboxHost store={store} strings={strings} />);
    });
    await act(async () => {
      store.open("mermaid", svgA);
    });

    const zoomIn = Array.from(document.querySelectorAll<HTMLButtonElement>("button")).find(
      (btn) => btn.getAttribute("aria-label") === "Zoom in",
    )!;
    expect(zoomIn).not.toBeNull();
    await act(async () => {
      zoomIn.click();
    });
    const card = document.querySelector<HTMLElement>(".md-diagram-lightbox-card")!;
    expect(card).not.toBeNull();
    expect(card.style.transform).not.toBe("translate(0px, 0px) scale(1)");

    // Swap diagram synchronously -> already fitted before passive effects run
    flushSync(() => {
      store.open("mermaid", svgB);
    });
    expect(card.style.transform).toBe("translate(0px, 0px) scale(1)");
  });

  test("HatQuestions skips settle and arrival rAFs while hidden and runs them on visible return", async () => {
    const questions: HatQuestion[] = [
      {
        id: "q-hidden-1",
        source: "own",
        prompt: "Continue?",
        answers: [{ id: "yes", label: "Yes" }],
        typed: false,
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

    const rafQueue = new Map<number, FrameRequestCallback>();
    let nextId = 1;
    let cancelled = 0;
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      rafQueue.set(id, cb);
      return id;
    };
    scope.cancelAnimationFrame = (id: number) => {
      if (rafQueue.delete(id)) cancelled += 1;
    };

    try {
      host = document.createElement("div");
      document.body.append(host);
      root = createRoot(host);

      // Mount while hidden -> zero rAFs scheduled
      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(<HatQuestions questions={questions} actions={actions} look="band" />);
      });
      const band = host.querySelector<HTMLElement>(".acpmux-hat-questions")!;
      expect(band).not.toBeNull();
      expect(rafQueue.size).toBe(0);
      expect(band.hasAttribute("data-settled")).toBe(false);

      // Return visible -> schedules settle & arrive rAFs; hiding before they fire cancels them
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(rafQueue.size).toBeGreaterThan(0);

      await act(async () => {
        dispatchVisibility(document, true);
      });
      expect(cancelled).toBeGreaterThan(0);
      expect(rafQueue.size).toBe(0);

      // Return visible again and run queued frames -> band settles cleanly
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(rafQueue.size).toBeGreaterThan(0);
      const pending = Array.from(rafQueue.values());
      rafQueue.clear();
      await act(async () => {
        for (const cb of pending) cb(0);
      });
      expect(band.hasAttribute("data-settled")).toBe(true);
    } finally {
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
    }
  });
});
