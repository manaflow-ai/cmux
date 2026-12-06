// The list's box hook on a page: a DOM without layout (a test's JSDOM, which gives an element no
// client rects) still measures a scroller that reports a size.
import { afterEach, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";
import type { ListBox } from "./useListView";

const { useListBox } = await importWithDom(() => import("./useListView"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, [had: boolean, value: unknown]>();

/// A page whose elements report `size` and no client rects.
function installDom(size: { height: number; width: number }): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const page = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(page)) saved.set(key, [key in scope, scope[key]]);
  Object.assign(scope, page);
  const element = dom.window.HTMLElement.prototype;
  Object.defineProperty(element, "clientHeight", { configurable: true, get: () => size.height });
  Object.defineProperty(element, "clientWidth", { configurable: true, get: () => size.width });
  Object.defineProperty(element, "offsetWidth", { configurable: true, get: () => size.width });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await teardownDom(
    [...saved].map(([key, [had, value]]) => [key, had, value] as const),
    { window: dom?.window },
  );
  saved.clear();
  dom = undefined;
});

async function measured(size: { height: number; width: number }): Promise<ListBox> {
  const host = installDom(size);
  let box: ListBox | undefined;
  function View() {
    const ref = useRef<HTMLDivElement>(null);
    box = useListBox(ref);
    return <div ref={ref} />;
  }
  root = createRoot(host);
  await act(async () => root!.render(<View />));
  return box!;
}

test("a scroller with a size and no client rects is measured", async () => {
  const size = { height: 417, width: 913 };
  expect(dom).toBeUndefined();
  const box = await measured(size);
  expect(dom!.window.document.querySelector("div")!.getClientRects().length).toBe(0);
  expect(box).toEqual({ height: 417, width: 913, lane: 0, paneWidth: 913 });
});

test("a scroller with no height keeps the last box", async () => {
  const before = await measured({ height: 333, width: 777 });
  await act(async () => root!.unmount());
  root = undefined;
  await teardownDom(
    [...saved].map(([key, [had, value]]) => [key, had, value] as const),
    { window: dom?.window },
  );
  saved.clear();
  const box = await measured({ height: 0, width: 500 });
  expect(box).toEqual(before);
});
