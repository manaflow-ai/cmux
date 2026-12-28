import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";

const { DiagramViewer } = await importWithDom(() => import("./DiagramViewer"));

const frames = {
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
const globals = globalThis as Record<string, unknown>;
globals.requestAnimationFrame ??= (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0);
globals.cancelAnimationFrame ??= (id: number) => clearTimeout(id);

afterAll(async () => {
  await settleReact();
  for (const [key, value] of Object.entries(frames)) {
    if (value === undefined) delete globals[key];
    else globals[key] = value;
  }
});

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
  "SVGElement",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];

afterEach(async () => {
  act(() => root?.unmount());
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

function installDom(): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    SVGElement: dom.window.SVGElement,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
  return dom.window.document;
}

function makeSvg(doc: Document, label: string): SVGSVGElement {
  const svg = doc.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 100 50");
  svg.textContent = label;
  return svg;
}

test("switching to a new diagram svg resets zoom and pan and ends an active pan drag", () => {
  const doc = installDom();
  const win = doc.defaultView!;
  win.HTMLElement.prototype.setPointerCapture = () => {};
  const firstSvg = makeSvg(doc, "First");
  const secondSvg = makeSvg(doc, "Second");
  act(() => root!.render(<DiagramViewer svg={firstSvg} title="First" onClose={() => {}} />));
  const stage = doc.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
  const card = () => doc.querySelector<HTMLElement>(".acpmux-diagram-viewer-card")!;

  act(() => void stage.dispatchEvent(new win.KeyboardEvent("keydown", { key: "+", bubbles: true })));
  expect(doc.querySelector(".acpmux-diagram-viewer-zoom")?.textContent).not.toBe("100%");
  act(
    () =>
      void stage.dispatchEvent(
        new win.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 0, clientY: 0, buttons: 1 }),
      ),
  );
  act(
    () =>
      void stage.dispatchEvent(
        new win.MouseEvent("pointermove", { bubbles: true, button: 0, clientX: 25, clientY: 15, buttons: 1 }),
      ),
  );
  expect(card().style.transform).toContain("translate(25px, 15px)");

  // Switching svg resets view back to fitted 100% and cancels the in-progress drag.
  act(() => root!.render(<DiagramViewer svg={secondSvg} title="Second" onClose={() => {}} />));
  expect(doc.querySelector(".acpmux-diagram-viewer-zoom")?.textContent).toBe("100%");
  expect(card().style.transform).toBe("translate(0px, 0px) scale(1)");
  act(
    () =>
      void stage.dispatchEvent(
        new win.MouseEvent("pointermove", { bubbles: true, button: 0, clientX: 90, clientY: 90, buttons: 1 }),
      ),
  );
  expect(card().style.transform).toBe("translate(0px, 0px) scale(1)");
});

test("DiagramViewer ignores IME composition keys", () => {
  const doc = installDom();
  const win = doc.defaultView!;
  let closed = 0;
  act(() => root!.render(<DiagramViewer svg={makeSvg(doc, "A")} title="A" onClose={() => closed++} />));
  const stage = doc.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;

  const composingSpace = new win.KeyboardEvent("keydown", { key: " ", bubbles: true, isComposing: true });
  Object.defineProperty(composingSpace, "keyCode", { value: 229 });
  act(() => void stage.dispatchEvent(composingSpace));

  const composingPlus = new win.KeyboardEvent("keydown", { key: "+", bubbles: true, isComposing: true });
  Object.defineProperty(composingPlus, "keyCode", { value: 229 });
  act(() => void stage.dispatchEvent(composingPlus));

  expect(closed).toBe(0);
  expect(doc.querySelector(".acpmux-diagram-viewer-zoom")?.textContent).toBe("100%");
});

test("DiagramViewer ignores defaultPrevented Space and zoom keys", () => {
  const doc = installDom();
  const win = doc.defaultView!;
  let closed = 0;
  act(() => {
    root!.render(
      <DiagramViewer
        svg={makeSvg(doc, "Flow")}
        title="Flow"
        onClose={() => {
          closed += 1;
        }}
      />,
    );
  });
  const stage = doc.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
  expect(stage).toBeTruthy();

  const preventedSpace = new win.KeyboardEvent("keydown", { key: " ", bubbles: true, cancelable: true });
  preventedSpace.preventDefault();
  act(() => void stage.dispatchEvent(preventedSpace));
  expect(closed).toBe(0);

  act(() => {
    stage.dispatchEvent(new win.KeyboardEvent("keydown", { key: " ", bubbles: true, cancelable: true }));
  });
  expect(closed).toBe(1);
});
