// A page parked drawn out of sight reads "hidden" but is still drawn (drawnAway.ts).
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../test/support/importWithDom";

const { drawnAwayScript } = await importWithDom(() => import("../../../test/support/drawnAwayScript"));
const { drawnAway, pageDrawn } = await importWithDom(() => import("./drawnAway"));

const page = () => {
  const dom = new JSDOM("<!doctype html><body></body>", { runScripts: "outside-only", pretendToBeVisual: true });
  const view = dom.window as unknown as Window & typeof globalThis;
  // The engine's own answer, as Chromium's would change when it stops drawing the page.
  let engine: DocumentVisibilityState = "visible";
  Object.defineProperty(view.Document.prototype, "visibilityState", { configurable: true, get: () => engine });
  const run = (script: string) => (view as unknown as { eval: (code: string) => unknown }).eval(script);
  return { doc: view.document, run, engineHides: (hidden: boolean) => void (engine = hidden ? "hidden" : "visible") };
};

test("a page the host parks drawn reads hidden and still counts as drawn", () => {
  const { doc, run } = page();
  expect(pageDrawn(doc)).toBe(true);
  run(drawnAwayScript(true));
  expect(doc.visibilityState).toBe("hidden");
  expect(drawnAway(doc)).toBe(true);
  expect(pageDrawn(doc)).toBe(true);
  run(drawnAwayScript(false));
  expect(doc.visibilityState).toBe("visible");
  expect(drawnAway(doc)).toBe(false);
});

test("a parked page the engine stopped drawing is not drawn", () => {
  const { doc, run, engineHides } = page();
  run(drawnAwayScript(true));
  engineHides(true);
  expect(drawnAway(doc)).toBe(false);
  expect(pageDrawn(doc)).toBe(false);
  // Shown by the engine before the host's own "shown" script lands: drawn again.
  engineHides(false);
  expect(pageDrawn(doc)).toBe(true);
});

test("a hidden page with no host mark is not drawn", () => {
  const { doc, engineHides } = page();
  engineHides(true);
  expect(pageDrawn(doc)).toBe(false);
});
