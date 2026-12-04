// Settings search draws only the matching categories, groups and rows (SearchResults, GroupList);
// a group draws its rows once it is near the viewport, and a slot its row's editor likewise
// (nearViewport.ts; this DOM has no IntersectionObserver, so every matching group and row draws). A
// keystroke draws again only the slots whose edge changed (the marked texts read the query from the
// results' SearchMarks, Highlight.tsx), and a change elsewhere in the page's state (the host's lists,
// a write to a row that is not shown) does not run the filter or draw a slot again (visible-only
// rules 2 and 3).
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { importWithDom } from "../../../test/support/importWithDom";
const { rowRenders } = await importWithDom(() => import("../../../test/support/commitRenders"));

const restore = installDom();
afterAll(() => restore());
const { changeValue, markedTexts, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
/** Every row's slot in the results, matched or not. */
const slots = () => page!.container.querySelectorAll<HTMLElement>("[data-search-results] .rows > .search-slot");
const open = (slot: Element) => slot.hasAttribute("data-open");
const keyOf = (slot: Element) => slot.querySelector("[data-row-key]")?.getAttribute("data-row-key") ?? null;

// The slot's own element: React's committed props object, as rowPropsRenders reads it.
const propsOf = (element: Element) =>
  (element as unknown as Record<string, unknown>)[
    Object.keys(element).find((name) => name.startsWith("__reactProps$"))!
  ];
let marked = new Map<Element, unknown>();
const mark = () => {
  marked = new Map([...slots()].map((slot) => [slot, propsOf(slot)]));
  return new Map([...slots()].map((slot) => [slot, open(slot)]));
};
const drewAgain = (slot: Element) => marked.has(slot) && marked.get(slot) !== propsOf(slot);

test("the results hold a slot per matching row and none for the rows that do not match", async () => {
  page = await renderPage({ path: "/settings/general" });
  const results = () => page!.container.querySelector<HTMLElement>("[data-search-results]")!;
  await changeValue(field(), "f");
  // A one-letter search matches some hundreds of rows; each has one slot (the Chief Pet card draws
  // its own rows), and no row outside the matches has one, hidden or not.
  const matches = Number(results().getAttribute("data-matches"));
  expect(matches).toBeGreaterThan(100);
  expect(slots().length).toBeLessThanOrEqual(matches);
  expect(slots().length).toBeGreaterThan(matches - 10);
  expect([...slots()].every(open)).toBe(true);
  expect(results().querySelectorAll("section[hidden]").length).toBe(0);
  await changeValue(field(), "fon");
  const before = mark();
  await changeValue(field(), "font");
  const narrower = Number(results().getAttribute("data-matches"));
  expect(narrower).toBeGreaterThan(0);
  expect(slots().length).toBeLessThanOrEqual(narrower);
  // The rows that stopped matching left; those that kept matching kept their slot.
  const kept = [...slots()].filter((slot) => before.has(slot));
  expect(kept.length).toBe(slots().length);
  // Only the slots whose edge changed draw again.
  expect([...slots()].filter(drewAgain).length).toBeLessThanOrEqual(kept.length);
});

test("a change to the host's lists neither filters again nor draws a slot", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "font");
  const results = () => page!.container.querySelector("[data-search-results]")!;
  const resultsProps = propsOf(results());
  mark();
  await act(async () => page!.provider.setHost({ ...page!.provider.host, machines: [] }));
  await settle();
  // The results did not draw again (the filter runs in their render), and no slot did.
  expect(propsOf(results())).toBe(resultsProps);
  expect([...slots()].filter(drewAgain).length).toBe(0);
  expect([...slots()].filter(open).map(keyOf)).toContain("terminal.fontFamily");
});

test("a keystroke draws no row that stays, only its marked texts", async () => {
  // The query was a prop of every group, slot and row: each key drew about 60 groups, 50 slots and
  // 24 rows with their menus again for their <mark>s (WebKit profile, 2026-12-03). The marked texts
  // read it from the results' SearchMarks (Highlight.tsx).
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "fon");
  // A row's own element: a row drawn again commits a new props object to it.
  const rowsBefore = new Map(
    [...page.container.querySelectorAll("[data-search-results] [data-row-key] .row-main")].map((row) => [
      row,
      propsOf(row),
    ]),
  );
  expect(rowsBefore.size).toBeGreaterThan(5);
  await changeValue(field(), "font");
  const kept = [...rowsBefore.keys()].filter((row) => row.isConnected);
  expect(kept.length).toBeGreaterThan(5);
  expect(
    kept
      .filter((row) => propsOf(row) !== rowsBefore.get(row))
      .map((row) => row.closest("[data-row-key]")?.getAttribute("data-row-key")),
  ).toEqual([]);
  // A row matched on its help or keywords alone still shows its key, unmarked; the rows that show the term mark it.
  const density = [...slots()].find((slot) => keyOf(slot) === "appearance.density")!;
  expect(open(density)).toBe(true);
  expect(density.querySelector(".row-key")?.textContent).toBe("appearance.density");
  expect(markedTexts(density)).toEqual([]);
  const family = [...slots()].find((slot) => keyOf(slot) === "terminal.fontFamily")!;
  expect(markedTexts(family).map((one) => one.toLowerCase())).toContain("font");
});

test("a keystroke draws no category link", async () => {
  // The category list's ~30 router links each built their location again on every key (Chromium
  // profile, 2026-12-03): the list takes a select that lives as long as the page.
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "fo");
  const renders = rowRenders();
  renders.begin(page.container, "[data-section-link]");
  await changeValue(field(), "fon");
  await changeValue(field(), "font");
  expect(renders.end().rerendered).toBe(0);
});

test("a search's first key and the key that ends it draw only the category link whose mark changes", async () => {
  // The shown category's link loses its mark as a search starts and takes it back as it ends: the
  // other ~22 links drew again for nothing (2026-12-03).
  page = await renderPage({ path: "/settings/general" });
  const renders = rowRenders();
  renders.begin(page.container, "[data-section-link]");
  await changeValue(field(), "f");
  expect(renders.end()).toMatchObject({ rerendered: 1, wasted: 0 });
  renders.begin(page.container, "[data-section-link]");
  await changeValue(field(), "");
  expect(renders.end()).toMatchObject({ rerendered: 1, wasted: 0 });
});

test("the key that ends a search takes the results out, and the next search draws them anew", async () => {
  // Kept hidden after a search, the results cost the next first letter more than drawing them anew:
  // its new matches went through the old ones, and WebKit styled every kept element again as they
  // showed (real app, 2026-12-03: the first letter's p50 19 ms kept, 12 ms drawn anew).
  page = await renderPage({ path: "/settings/general" });
  const results = () => page!.container.querySelector("[data-search-results]");
  await changeValue(field(), "fon");
  const first = results();
  expect(first).not.toBeNull();
  await changeValue(field(), "");
  expect(results()).toBeNull();
  expect(first!.isConnected).toBe(false);
  expect(page.container.querySelector("[data-category-page][data-shown]")).not.toBeNull();
  await changeValue(field(), "t");
  expect(results()).not.toBeNull();
  expect(results()).not.toBe(first);
  expect(page.container.querySelector("[data-category-page][data-shown]")).toBeNull();
});

test("a first letter draws the Chief Pet card only once the Chief category comes near, as any category", async () => {
  // Its rows' keys (`home.chiefPetMascot`, ...) hold most letters, so nearly every first letter
  // matched them, and the card drew at once wherever the category sat: its 18 mascot images, preview
  // and rail on each such key (real app, 2026-12-03: their images' sources alone 0.7 ms a first
  // letter). An observer that never reports: only the categories holding the search's first rows
  // (or its last) draw.
  const saved = globalThis.IntersectionObserver;
  globalThis.IntersectionObserver = class {
    readonly root = null;
    readonly rootMargin = "";
    readonly thresholds = [];
    observe() {}
    unobserve() {}
    disconnect() {}
    takeRecords() {
      return [];
    }
  } as unknown as typeof IntersectionObserver;
  try {
    page = await renderPage({ path: "/settings/general" });
    await changeValue(field(), "e");
    // The lazy parts (the Pet card's code among them) have loaded: none of them drew.
    await settle();
    const chief = page.container.querySelector("[data-search-results] [data-section='chief']");
    expect(chief).not.toBeNull();
    expect(chief!.querySelector("[data-category-sketch]")).not.toBeNull();
    expect(page.container.querySelectorAll("[data-search-results] img").length).toBe(0);
    // Its box counts the Pet card's matching rows too, not only its other groups' rows.
    const { searchRows } = await import("./search");
    const { CHIEF_PET_ROWS } = await import("./cardRows");
    const { rowsByKey } = await import("./schema");
    const chiefRows =
      searchRows("e", (key) => rowsByKey.get(key)?.default).find((match) => match.category.id === "chief")?.rows ?? [];
    const petRows = chiefRows.filter((row) => CHIEF_PET_ROWS.has(row.key)).length;
    expect(petRows).toBeGreaterThan(0);
    const box = chief!.querySelector<HTMLElement>("[data-category-sketch]")!;
    expect(Number(box.style.getPropertyValue("--sketch-rows"))).toBeGreaterThan(chiefRows.length - petRows);
    // Pet rows among the search's first matches draw the category at once, with its card (review:
    // they hold the first or the last match, which End reaches).
    await changeValue(field(), "mascot");
    await settle();
    const near = page.container.querySelector("[data-search-results] [data-section='chief']");
    expect(near?.querySelector("[data-category-sketch]")).toBeNull();
    expect(near?.querySelector(".chief-pet-grid")).not.toBeNull();
  } finally {
    globalThis.IntersectionObserver = saved;
  }
});

test("a key that narrows the search draws no category whose matches stay", async () => {
  // Every matching category drew again on each key (its title and children were new props): a
  // Chromium profile of typed words counted 11.6 category draws a key. An observer that never
  // reports: the categories past the first rows stay boxes, whose draws change no DOM.
  const saved = globalThis.IntersectionObserver;
  globalThis.IntersectionObserver = class {
    readonly root = null;
    readonly rootMargin = "";
    readonly thresholds = [];
    observe() {}
    unobserve() {}
    disconnect() {}
    takeRecords() {
      return [];
    }
  } as unknown as typeof IntersectionObserver;
  try {
    page = await renderPage({ path: "/settings/general" });
    await changeValue(field(), "fon");
    await settle();
    const boxes = page.container.querySelectorAll("[data-search-results] [data-category-sketch]").length;
    expect(boxes).toBeGreaterThan(0);
    // Each box is charged when its category draws (its style is a new object); a drawn category's
    // marked texts draw for the new query, by design (Highlight).
    const renders = rowRenders();
    renders.begin(page.container, "[data-search-results] [data-category-sketch]");
    await changeValue(field(), "font");
    expect(renders.end()).toMatchObject({ rerendered: 0 });
  } finally {
    globalThis.IntersectionObserver = saved;
  }
});
