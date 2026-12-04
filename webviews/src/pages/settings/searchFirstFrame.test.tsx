// A search draws no row with its key's first render: each category, group and row draws when it
// shows on screen, before the frame paints (nearViewport.ts), or when it comes near the viewport
// (the observer, after a paint). Regressions: the first 12 matching rows drew their editors with
// every key wherever they were (most of a one-letter key's 10 ms in the app, 2026-12-03); drawn
// from the observer alone, the rows on screen would show their sketches for a frame.
//
// This DOM lays nothing out: the results stand in lines of 40 px in the page's order (a category's
// title one line, a row one, a box as many as its rows), the scroller shows the first 8 lines, and
// the observer never reports (no paint here).
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
const { changeValue, fire, renderPage } = await import("./testing");

const LINE = 40;
const SHOWN_LINES = 8;
const PARTS = "[data-search-results] :is(.result-section, .group, .search-slot, [data-group-sketch])";
/** Each result part's first and end line. */
function layOut(doc: Document): Map<Element, [number, number]> {
  const places = new Map<Element, [number, number]>();
  let line = 0;
  const walk = (element: Element) => {
    const start = line;
    if (element.matches("[data-group-sketch]"))
      line += Number((element as HTMLElement).style.getPropertyValue("--sketch-rows")) || 1;
    else if (element.matches(".search-slot")) line += 1;
    else {
      if (element.matches(".result-section")) line += 1;
      for (const child of element.children) walk(child);
    }
    if (element.matches(PARTS)) places.set(element, [start, line]);
  };
  const results = doc.querySelector("[data-search-results]");
  if (results) walk(results);
  return places;
}
let savedObserver: typeof IntersectionObserver | undefined;
let savedRect: typeof Element.prototype.getBoundingClientRect;
beforeAll(() => {
  savedObserver = globalThis.IntersectionObserver;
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
  const proto = window.Element.prototype;
  savedRect = proto.getBoundingClientRect;
  proto.getBoundingClientRect = function (this: Element) {
    const box = (top: number, bottom: number) =>
      ({ top, bottom, height: bottom - top, left: 0, right: 800, width: 800, x: 0, y: top }) as DOMRect;
    if (this.matches("main.content")) return box(0, SHOWN_LINES * LINE);
    const place = layOut(this.ownerDocument).get(this);
    return place ? box(place[0] * LINE, place[1] * LINE) : box(0, 0);
  };
});
afterAll(() => {
  globalThis.IntersectionObserver = savedObserver!;
  window.Element.prototype.getBoundingClientRect = savedRect;
  void restore();
});

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const results = () => page!.container.querySelector<HTMLElement>("[data-search-results]")!;
const onScreen = (element: Element) => element.getBoundingClientRect().top < SHOWN_LINES * LINE;

const onScreenSketches = () =>
  [...results().querySelectorAll(".search-slot[data-sketch], [data-group-sketch]")]
    .filter(onScreen)
    .map((sketch) => sketch.outerHTML.slice(0, 80));

test("each key, narrower or wider, draws the boxes it brings on screen", async () => {
  // A narrower query takes out the categories above a box, which moves up into view: it checked
  // itself only as it mounted (review: it showed empty for a frame).
  page = await renderPage({ path: "/settings/general" });
  for (const query of ["e", "en", "ent", "en", "e", "s", "sh"]) {
    await changeValue(field(), query);
    expect({ query, sketches: onScreenSketches() }).toEqual({ query, sketches: [] });
  }
});

test("a key draws the rows on screen and no other row but the last", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "e");
  expect(Number(results().getAttribute("data-matches"))).toBeGreaterThan(100);
  const slots = [...results().querySelectorAll(".search-slot")];
  const drawn = slots.filter((slot) => slot.querySelector("[data-row-key]"));
  // On screen: every part is drawn, none is a sketch, and the first rows are there.
  expect(onScreenSketches()).toEqual([]);
  expect(drawn.filter(onScreen).length).toBeGreaterThan(0);
  // Off screen: only the search's last row (End reaches it) drew, and the two rows past the screen's
  // edge a part on it draws in case its rows are shorter than its box.
  const lastKey = drawn.at(-1)?.querySelector("[data-row-key]")?.getAttribute("data-row-key");
  const far = drawn
    .filter((slot) => slot.getBoundingClientRect().top >= (SHOWN_LINES + 2) * LINE)
    .map((slot) => slot.querySelector("[data-row-key]")!.getAttribute("data-row-key"));
  expect(far.filter((key) => key !== lastKey)).toEqual([]);
});

test("Down from the field selects the first result on the key that drew it", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "e");
  // The first stop in the results is a drawn row, not a sketch that draws when it takes the focus.
  const first = results().querySelector<HTMLElement>(
    "[data-row-key], [data-action-row], .search-slot[data-sketch], [data-group-sketch]",
  );
  expect(first?.matches("[data-row-key]")).toBe(true);
  field().focus();
  await fire(field(), "keydown", { key: "ArrowDown" });
  expect(page.container.ownerDocument.activeElement).toBe(first);
});
