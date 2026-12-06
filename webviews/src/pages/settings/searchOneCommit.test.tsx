// A search key draws its results with it. The results rendered at deferred priority (useDeferredValue,
// from when they were whole category pages of editors): each key drew the page twice, first the
// field's query (the sidebar marked as searching, which restyles it) with no results or the old
// ones, then the results. Since the results are sidebar rows whose search costs a fraction of a
// millisecond, the query and its results draw in one pass, once the page has prepared the search
// text (searchPrepared.test: before that, a key's results still come a pass after its letter).
import { Profiler, type ReactNode } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, changeValue, settle } = await import("./testing");
const { searchTextBuilds } = await import("./search");
const { preparedSearchOptions } = await import("./preparedSearch");
const restMs = preparedSearchOptions.restMs;
preparedSearchOptions.restMs = 0;
afterAll(() => {
  preparedSearchOptions.restMs = restMs;
});

/** Lets the page's idle work run to its end: until three turns in a row build no more text. */
async function idle(): Promise<void> {
  let quiet = 0;
  for (let turn = 0; turn < 2000 && quiet < 3; turn += 1) {
    const last = searchTextBuilds();
    await settle();
    quiet = searchTextBuilds() === last ? quiet + 1 : 0;
  }
}

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

/** What each commit drew: the sidebar's search mark and the query its results are for. */
let drawn: Array<{ searching: boolean; resultsFor: string | null }> = [];
const counted = (settings: ReactNode) => (
  <Profiler
    id="settings"
    onRender={() => {
      // onRender runs in the commit, after its DOM changes.
      const sidebar = document.querySelector(".settings > .sidebar");
      const results = document.querySelector<HTMLElement>("[data-sidebar-search-results]");
      drawn.push({
        searching: sidebar?.hasAttribute("data-searching") ?? false,
        resultsFor: results?.dataset.resultsFor ?? null,
      });
    }}
  >
    {settings}
  </Profiler>
);
const field = () => page!.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;

test("every commit of a search key draws the query with its own results", async () => {
  page = await renderPage({ path: "/settings/general", wrap: counted });
  await idle();
  for (const value of ["f", "fo", "fon", "fo", "f", ""]) {
    drawn = [];
    await changeValue(field(), value);
    expect(drawn.length).toBeGreaterThan(0);
    for (const commit of drawn) {
      expect(commit.searching).toBe(value !== "");
      expect(commit.resultsFor).toBe(value === "" ? null : value);
    }
  }
});
