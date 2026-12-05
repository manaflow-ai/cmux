// A query typed again finds its results without searching again. Deleting walks back through the
// queries just typed ("font", "fon", "fo", "f"), so each delete asked buildSidebarSearch to score
// every setting again for a query it had answered a moment before: about a third of a key's work.
// The sidebar keeps the recent queries' results for the page state they were made from; a new
// state (a value, the host, a reload) searches again.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");
const { buildSidebarSearch } = await import("./components/SidebarSearchResults");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

test("a query typed again with the same page state reuses its results", async () => {
  page = await renderPage({ path: "/settings/general" });
  const state = page.store.getSnapshot();
  const font = buildSidebarSearch("font", state);
  buildSidebarSearch("fon", state);
  buildSidebarSearch("f", state);
  expect(buildSidebarSearch("font", state)).toBe(font);
  // Spaces around the query search the same.
  expect(buildSidebarSearch(" font ", state)).toBe(font);
});

test("a new page state searches again", async () => {
  page = await renderPage({ path: "/settings/general" });
  const before = page.store.getSnapshot();
  const font = buildSidebarSearch("font", before);
  await act(async () => page!.provider.setHost({ ...page!.provider.host, machines: [] }));
  await settle();
  const after = page.store.getSnapshot();
  expect(after).not.toBe(before);
  const again = buildSidebarSearch("font", after);
  expect(again).not.toBe(font);
  expect(again).toEqual(font);
});
