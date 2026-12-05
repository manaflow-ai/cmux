// A search key builds no search text. The first search of a session built every searchable row's
// text (titles, keywords, summaries and help, tokenized) on the key that started it, and the first
// key after a value changed formatted every row's value again: in the real app that first letter
// took 11 to 21 ms, every other first letter at most 9. The page now prepares that text in small
// idle slices after it draws and after each change, so the keys only score it.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, run } = await import("./testing");
const { searchTextBuilds } = await import("./search");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

/** Lets the page's idle work run (the test DOM has no idle callback, so each slice is a macrotask). */
async function idle(): Promise<void> {
  for (let turn = 0; turn < 60; turn += 1) await settle();
}

const field = () => page!.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
const results = () => page!.container.querySelectorAll("[data-sidebar-search-results] [role='option']").length;

test("the first search key builds no search text: the page prepared it while idle", async () => {
  page = await renderPage({ path: "/settings/general" });
  await idle();
  const before = searchTextBuilds();
  await changeValue(field(), "f");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});

test("the first search key after a value changes builds no search text", async () => {
  page = await renderPage({ path: "/settings/general" });
  await idle();
  await run(() => page!.store.set("appearance.backgroundOpacity", 0.5));
  await idle();
  const before = searchTextBuilds();
  await changeValue(field(), "o");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});
