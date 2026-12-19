// l10n-allow-file: test fixture chart source, not shipped UI.
// Rendered diagrams offer zoom/pan in a Quick Look vector lightbox (Expand button or clicking the chart).
import { afterAll, afterEach, beforeEach, expect, mock, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import * as diagrams from "../../../pages/markdown/diagrams";
import { setNativeHost } from "../native";

const frames = {
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
const scope = globalThis as Record<string, unknown>;
scope.requestAnimationFrame ??= (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0);
scope.cancelAnimationFrame ??= (id: number) => clearTimeout(id);

const realDiagrams = { ...diagrams };
afterAll(async () => {
  await mock.module("../../../pages/markdown/diagrams", () => realDiagrams);
  await settleReact();
  for (const [key, value] of Object.entries(frames)) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});

await mock.module("../../../pages/markdown/diagrams", () => ({
  DiagramLibraries: class {},
  renderMermaid: async (_libs: unknown, _source: string, target: HTMLElement) => {
    target.innerHTML =
      '<svg id="m1" viewBox="0 0 800 300" width="800" height="300"><defs><marker id="arr"></marker></defs><path marker-end="url(#arr)"/><a href="https://example.com"><text>Link</text></a></svg>';
  },
  renderVega: async () => undefined,
  cancelDiagram: () => undefined,
}));

const { DiagramBlock } = await import("./DiagramBlock");

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "XMLSerializer",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];
const hostCalls: { method: string; params: Record<string, unknown> }[] = [];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "cmux-page://cmux.agent/",
  });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    XMLSerializer: dom.window.XMLSerializer,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  hostCalls.length = 0;
  setNativeHost(async (method, params) => {
    hostCalls.push({ method, params });
    return true;
  });
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  setNativeHost(undefined);
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));
const byLabel = (label: string) =>
  Array.from(dom!.window.document.querySelectorAll<HTMLButtonElement>("button")).find(
    (b) => b.getAttribute("aria-label") === label,
  );

test("Expand button opens DiagramViewer with zoom controls, keyboard shortcuts, and Save", async () => {
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph LR; A-->B" />));
  await settle();

  const expand = byLabel("Expand");
  expect(expand).toBeDefined();
  expect(container.querySelector(".cv-diagram__chart")?.hasAttribute("data-zoomable")).toBe(true);

  await act(async () => expand!.click());
  const doc = dom!.window.document;
  const dialog = doc.querySelector(".acpmux-diagram-viewer");
  expect(dialog).not.toBeNull();
  // Quick Look lightbox contract: popup itself is not .ui-glass; only its floating bar is.
  expect(dialog!.classList.contains("ui-glass")).toBe(false);
  expect(dialog!.querySelector(".acpmux-image-viewer-bar")!.classList.contains("ui-glass")).toBe(true);

  // Cloned SVG is rendered inside the lightbox with prefixed ids so it does not collide with chat SVG.
  const lightboxSvg = dialog!.querySelector(".acpmux-diagram-viewer-card svg");
  expect(lightboxSvg).not.toBeNull();
  expect(lightboxSvg!.getAttribute("id")).not.toBe("m1");
  expect(lightboxSvg!.getAttribute("id")).toContain("m1");

  const zoomOut = byLabel("Zoom out")!;
  const reset = byLabel("Reset zoom")!;
  const zoomIn = byLabel("Zoom in")!;
  expect(reset.textContent).toBe("100%");
  expect(zoomOut.disabled).toBe(true);
  expect(reset.disabled).toBe(true);

  // Zoom in via button -> 150%.
  await act(async () => zoomIn.click());
  expect(reset.textContent).toBe("150%");
  expect(zoomOut.disabled).toBe(false);
  expect(reset.disabled).toBe(false);

  // Zoom in via + key -> 225%.
  await act(async () => {
    dialog!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "+", bubbles: true }));
  });
  expect(reset.textContent).toBe("225%");

  // Reset via 0 key -> 100%.
  await act(async () => {
    dialog!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "0", bubbles: true }));
  });
  expect(reset.textContent).toBe("100%");

  // Save inside lightbox works.
  const saveButtons = Array.from(dialog!.querySelectorAll<HTMLButtonElement>('button[aria-label="Save"]'));
  expect(saveButtons).toHaveLength(1);
  await act(async () => saveButtons[0]!.click());
  expect(hostCalls).toHaveLength(1);
  expect(hostCalls[0]!.method).toBe("pane.saveFile");

  // Space on stage closes viewer.
  await act(async () => {
    dialog!
      .querySelector(".acpmux-image-viewer-stage")!
      .dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: " ", bubbles: true }));
  });
  expect(doc.querySelector(".acpmux-diagram-viewer")).toBeNull();
});

test("clicking the rendered chart opens the lightbox, while clicking a link inside it does not", async () => {
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph LR; A-->B" />));
  await settle();
  const doc = dom!.window.document;

  const link = container.querySelector<Element>(".cv-diagram__chart a")!;
  await act(async () => {
    link.dispatchEvent(new dom!.window.MouseEvent("click", { bubbles: true }));
  });
  expect(doc.querySelector(".acpmux-diagram-viewer")).toBeNull();

  const chartEl = container.querySelector<HTMLElement>(".cv-diagram__chart")!;
  await act(async () => chartEl.click());
  expect(doc.querySelector(".acpmux-diagram-viewer")).not.toBeNull();

  // Close button dismisses.
  await act(async () => byLabel("Close")!.click());
  expect(doc.querySelector(".acpmux-diagram-viewer")).toBeNull();
});
