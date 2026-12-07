// The key that ends a search draws no category list. The sidebar's list stays mounted while a
// search shows, hidden (inert, its rendering skipped and its layout kept), and shows again as
// the field empties. Unmounting it with the first letter and mounting every category link and
// icon again with the delete that empties the field made that delete the slowest key in the real
// app: 47% of them took 8 ms or more (2026-12-05).
import { act } from "react";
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

/** The page's stylesheets: styles.css first, then every sheet page.css imports. */
const sheets = [
  ...new Set([
    "styles.css",
    ...[...readFileSync(join(import.meta.dir, "page.css"), "utf8").matchAll(/@import\s+"([^"]+)"/g)].map(
      (found) => found[1]!,
    ),
  ]),
].map((name) => readFileSync(join(import.meta.dir, name), "utf8"));
/** The fallback for a WebKit without content-visibility, cut out of `css`. */
const FALLBACK = /@supports\s+not\s*\(\s*content-visibility\s*:\s*hidden\s*\)\s*\{\s*\.section-list\[hidden\]\s*\{\s*display\s*:\s*none\s*;?\s*\}\s*\}/;

test("the hidden list keeps its layout: content-visibility hides it, not display: none, and it is inert", async () => {
  // display: none drops the list's boxes: the first letter of a search tore down every category
  // link's box and the delete that empties the field built and laid them out again, in the frame of
  // that key. content-visibility: hidden skips the list's rendering and keeps its boxes and layout
  // for when it shows again; inert keeps every link out of reach meanwhile.
  const styles = sheets[0]!;
  const rule = styles.match(/\.section-list\[hidden\]\s*\{([^}]*)\}/)?.[1] ?? "";
  expect(rule).toMatch(/content-visibility\s*:\s*hidden/);
  // The narrow pane's strip is a sideways scroller: hidden, it is none.
  expect(rule).toMatch(/overflow\s*:\s*hidden/);
  // A WebKit without content-visibility (macOS 14's Safari 17) still hides it, with no box.
  expect(styles).toMatch(FALLBACK);
  // No other rule, in any of the page's sheets, drops its boxes.
  for (const css of sheets)
    expect(css.replace(FALLBACK, "")).not.toMatch(/\.section-list\[hidden\][^{]*\{[^}]*display\s*:\s*none/);
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  const list = page.container.querySelector<HTMLElement>(".sidebar .section-list")!;
  await changeValue(field, "f");
  // No link of the hidden list is reachable, by keyboard or assistive technology.
  expect(list.hasAttribute("inert")).toBe(true);
  await changeValue(field, "");
  expect(list.hasAttribute("inert")).toBe(false);
});

test("the list shows again with no transition: what changed while it was hidden takes its look at once", async () => {
  // Its boxes kept their styles while hidden, so the shown page's mark and More opening or closing
  // as the list shows would move in the frame of the key that ends the search; a list drawn fresh
  // (display: none) never moved.
  const marked = sheets[0]!.match(/\.section-list\[data-shown-again\]\s*:is\(([^)]*)\)\s*\{([^}]*)\}/);
  expect(marked?.[2]).toMatch(/transition\s*:\s*none\s*!important/);
  for (const moving of [".section-link", ".sidebar-more", ".sidebar-more-chevron", ".sidebar-more-links"])
    expect(marked?.[1]?.split(",").map((selector) => selector.trim())).toContain(moving);
  // The frames come when the test says, so no timer of the test page ends the mark first.
  // The page calls the global ones (testDom copies the window's onto globalThis).
  const realFrame = globalThis.requestAnimationFrame;
  const realCancel = globalThis.cancelAnimationFrame;
  const queued = new Map<number, FrameRequestCallback>();
  let ids = 0;
  globalThis.requestAnimationFrame = (callback) => {
    ids += 1;
    queued.set(ids, callback);
    return ids;
  };
  globalThis.cancelAnimationFrame = (id) => queued.delete(id);
  /** One frame: the callbacks asked for before it, not those they ask for. */
  const frame = async () => {
    const due = [...queued];
    queued.clear();
    await act(async () => {
      for (const [, callback] of due) callback(performance.now());
    });
  };
  try {
    page = await renderPage({ path: "/settings/general" });
    const field = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
    const list = page.container.querySelector<HTMLElement>(".sidebar .section-list")!;
    expect(list.hasAttribute("data-shown-again")).toBe(false);
    await changeValue(field, "f");
    expect(list.hasAttribute("data-shown-again")).toBe(false);
    await changeValue(field, "");
    expect(list.hasAttribute("data-shown-again")).toBe(true);
    await frame();
    expect(list.hasAttribute("data-shown-again")).toBe(true);
    // Gone after the two frames it shows again in: later changes move as before.
    await frame();
    expect(list.hasAttribute("data-shown-again")).toBe(false);
  } finally {
    globalThis.requestAnimationFrame = realFrame;
    globalThis.cancelAnimationFrame = realCancel;
  }
});

test("the folder tab's surface rule looks only at a shown category list", () => {
  const css = readFileSync(join(import.meta.dir, "look.css"), "utf8");
  expect(css).toContain(".sidebar-scroll-viewport:not(:has(.section-list:not([hidden]) .section-link[data-section-link][aria-current]))");
});
