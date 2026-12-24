// l10n-allow-file: test fixture diagram source, not shipped UI.
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import { DiagramLightboxHost } from "./DiagramLightbox";
import { DiagramLightboxStore } from "./diagramLightboxStore";
import table from "./generated/strings.json";

const frames = {
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
const scope = globalThis as Record<string, unknown>;
scope.requestAnimationFrame ??= (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0);
scope.cancelAnimationFrame ??= (id: number) => clearTimeout(id);

afterAll(async () => {
  await settleReact();
  for (const [key, value] of Object.entries(frames)) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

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

test("Markdown DiagramLightboxHost opens from store, zooms in/out/resets, and closes", async () => {
  const store = new DiagramLightboxStore();
  const strings = createStrings(table, ["en"]);
  await act(async () => root!.render(<DiagramLightboxHost store={store} strings={strings} />));
  const doc = dom!.window.document;
  expect(doc.querySelector(".md-diagram-lightbox")).toBeNull();

  const holder = doc.createElement("div");
  holder.innerHTML = '<svg id="md-1" viewBox="0 0 600 200"><rect width="600" height="200"/></svg>';
  const svg = holder.querySelector("svg") as unknown as SVGSVGElement;

  await act(async () => store.open("mermaid", svg));
  const dialog = doc.querySelector(".md-diagram-lightbox");
  expect(dialog).not.toBeNull();
  const cloned = dialog!.querySelector(".md-diagram-lightbox-card svg");
  expect(cloned).not.toBeNull();
  expect(cloned!.getAttribute("id")).not.toBe("md-1");

  const button = (label: string) =>
    Array.from(doc.querySelectorAll<HTMLButtonElement>("button")).find((b) => b.getAttribute("aria-label") === label)!;

  expect(button("Reset zoom").textContent).toBe("100%");
  await act(async () => button("Zoom in").click());
  expect(button("Reset zoom").textContent).toBe("150%");
  await act(async () => button("Reset zoom").click());
  expect(button("Reset zoom").textContent).toBe("100%");

  await act(async () => button("Close").click());
  expect(doc.querySelector(".md-diagram-lightbox")).toBeNull();
});
