// The key that ends a search draws no category list. The sidebar's list stays mounted while a
// search shows, hidden (display: none, so no link is reachable or read out), and shows again as
// the field empties. Unmounting it with the first letter and mounting every category link and
// icon again with the delete that empties the field made that delete the slowest key in the real
// app: 47% of them took 8 ms or more (cmux-lawrence-2, 2026-12-05).
import { afterAll, afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, renderPage } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

test("a search hides the category list and shows the same list again when the field empties", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  const list = () => page!.container.querySelector<HTMLElement>(".sidebar .section-list");
  const results = () => page!.container.querySelector("[data-sidebar-search-results]");
  const before = list();
  expect(before).not.toBeNull();
  expect(before!.hidden).toBe(false);

  await changeValue(field, "f");
  expect(results()).not.toBeNull();
  expect(list()).toBe(before);
  expect(before!.hidden).toBe(true);

  await changeValue(field, "");
  expect(results()).toBeNull();
  expect(list()).toBe(before);
  expect(before!.hidden).toBe(false);
});

test("the folder tab's surface rule looks only at a shown category list", () => {
  const css = readFileSync(join(import.meta.dir, "look.css"), "utf8");
  expect(css).toContain(".sidebar-scroll-viewport:not(:has(.section-list:not([hidden]) .section-link[data-section-link][aria-current]))");
});
