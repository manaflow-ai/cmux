// Settings sidebar search keeps DOM work bounded on every keystroke: only matching visible
// sections and capped rows render directly beneath the search bar, hidden/cut settings stay
// excluded, and unrelated host state updates do not disturb the rendered search list.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const options = () => page!.container.querySelectorAll<HTMLElement>("[data-sidebar-search-results] [role='option']");
const rowKeys = () =>
  [...page!.container.querySelectorAll<HTMLElement>("[data-sidebar-search-results] [data-row-key]")].map((row) =>
    row.getAttribute("data-row-key"),
  );

test("broad one-letter search stays bounded in the sidebar and narrows cleanly", async () => {
  page = await renderPage({ path: "/settings/general" });
  const results = () => page!.container.querySelector<HTMLElement>("[data-sidebar-search-results]")!;
  await changeValue(field(), "f");
  const totalMatches = Number(results().getAttribute("data-matches"));
  expect(totalMatches).toBeGreaterThan(10);
  // Capped to at most 6 sections + 5 child rows per section (36 options) so 1-letter typing stays cheap.
  expect(options().length).toBeLessThanOrEqual(36);
  expect(options().length).toBeGreaterThan(0);

  await changeValue(field(), "fon");
  const fonKeys = rowKeys();
  await changeValue(field(), "font");
  const fontKeys = rowKeys();
  expect(fontKeys.length).toBeGreaterThan(0);
  expect(fontKeys.length).toBeLessThanOrEqual(fonKeys.length);
  expect(fontKeys).toContain("terminal.fontFamily");
});

test("searching keeps the real category page visible on the right without mounting SearchResults cards", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "font");
  expect(page.container.querySelector('[data-category-page] [data-section="general"]')).not.toBeNull();
  expect(page.container.querySelector("[data-sidebar-search-results]")).not.toBeNull();
  // The category list stays mounted, hidden, while the results show (searchKeepsList.test).
  expect(page.container.querySelector(".sidebar .section-list:not([hidden])")).toBeNull();
});

test("a change to unrelated host lists preserves the sidebar search results", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "font");
  const before = rowKeys();
  await act(async () => page!.provider.setHost({ ...page!.provider.host, machines: [] }));
  await settle();
  expect(rowKeys()).toEqual(before);
  expect(rowKeys()).toContain("terminal.fontFamily");
});

test("search returns only visible settings and never hidden or cut rows", async () => {
  const { searchRows } = await import("./search");
  const { rowsByKey } = await import("./schema");
  const chiefRows =
    searchRows("s", (key) => rowsByKey.get(key)?.default).find((match) => match.category.id === "chief")?.rows ?? [];
  const chiefKeys = chiefRows.map((row) => row.key);
  expect(chiefKeys).not.toContain("chief.subagentSidebarMinWords");
  expect(chiefKeys).not.toContain("chief.reactionClassifier.model");
  expect(chiefKeys).not.toContain("home.bubbleColors.sent");
});
