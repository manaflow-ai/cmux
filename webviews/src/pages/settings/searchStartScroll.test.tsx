// The key that starts a search scrolls nothing. The results list scrolled its active row into view
// as it mounted: on the first letter that read the whole sidebar's layout inside the key, before its
// frame, though the row was in view (a first row of a sidebar at its top). In the real app the first
// letter's commit took 2 ms more than a later key's. The list now scrolls its active row only when it
// may be out of view: the sidebar scrolled away from its top, or a row past the first ones.
import { act } from "react";
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, changeValue, fire } = await import("./testing");

let page: Rendered | null = null;
/** The rows scrolled into view, by their result index. */
let scrolled: Array<string | null> = [];
const proto = (window as unknown as typeof globalThis).HTMLElement.prototype as unknown as Record<string, unknown>;
const had = proto.scrollIntoView;
beforeEach(() => {
  scrolled = [];
  proto.scrollIntoView = function (this: Element) {
    scrolled.push(this.getAttribute("data-search-index"));
  };
});
afterEach(() => {
  page?.unmount();
  page = null;
  proto.scrollIntoView = had;
});

const field = () => page!.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
const viewport = () => page!.container.querySelector<HTMLElement>(".sidebar-scroll-viewport")!;

test("in a sidebar at its top, search keys scroll nothing; a step past the first rows scrolls", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "s");
  expect(scrolled).toEqual([]);
  await changeValue(field(), "sc");
  await changeValue(field(), "s");
  expect(scrolled).toEqual([]);
  // Down through the rows a sidebar at its top shows, then one past them.
  for (let step = 0; step < 8; step += 1) await fire(field(), "keydown", { key: "ArrowDown" });
  expect(scrolled.length).toBeGreaterThan(0);
  expect(scrolled.at(-1)).toBe(page.container.querySelector("[data-active]")!.getAttribute("data-search-index"));
});

test("a search started in a sidebar scrolled away from its top scrolls its active row into view", async () => {
  page = await renderPage({ path: "/settings/general" });
  await act(async () => {
    // The test page has no layout: the viewport says where it is, as a scrolled one would.
    Object.defineProperty(viewport(), "scrollTop", { value: 120, configurable: true });
    viewport().dispatchEvent(new window.Event("scroll"));
  });
  await changeValue(field(), "f");
  expect(scrolled.length).toBe(1);
});
