// A search key's work stays inside the sidebar. The results draw there, and a change inside a box
// the page does not contain lays out and restyles the whole page with it: the category page
// beside the results is the largest part of the page. Two things keep a key's work in the sidebar:
// the mark that a search shows sits on the sidebar, not on the page's root (a root attribute
// restyles every element under it on the first key and on the key that empties the field), and
// the two-column sidebar is a contained box (`contain: strict`), so its results never lay out the
// page beside them. The stacked layout under 600 px takes its height from its content, so it is
// not contained.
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

test("a search marks the sidebar, never the page's root", async () => {
  page = await renderPage({ path: "/settings/general" });
  const root = page.container.querySelector<HTMLElement>(".settings")!;
  const sidebar = page.container.querySelector<HTMLElement>(".settings > .sidebar")!;
  const field = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  const rootAttributes = () => root.getAttributeNames().sort();
  const before = rootAttributes();
  await changeValue(field, "f");
  expect(sidebar.hasAttribute("data-searching")).toBe(true);
  expect(rootAttributes()).toEqual(before);
  await changeValue(field, "");
  expect(sidebar.hasAttribute("data-searching")).toBe(false);
  expect(rootAttributes()).toEqual(before);
});

test("the two-column sidebar is a contained box; the stacked one is not", () => {
  const read = (name: string) => readFileSync(join(import.meta.dir, name), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
  const layout = read("layout.css");
  const wide = /@media \(min-width: 601px\)\s*\{\s*\.settings > \.sidebar\s*\{([^}]*)\}\s*\}/.exec(layout);
  expect(wide?.[1] ?? "").toContain("contain: strict");
  // Only the two-column layout: no other rule in the page's stylesheets contains the sidebar.
  for (const name of ["styles.css", "layout.css", "refined.css", "look.css"]) {
    const css = name === "layout.css" ? layout.replace(wide?.[0] ?? "", "") : read(name);
    expect({ name, contained: /\.sidebar\s*\{[^}]*contain:/.test(css) }).toEqual({ name, contained: false });
  }
});
