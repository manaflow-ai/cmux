// The sidebar search's buttons (the field's clear button, each result's section and row) are ui/Button
// with `bare`: Base UI's button behind them, and the same element, classes and attributes a plain
// <button> drew, so nothing looks or acts differently. Base UI sets tabindex="0" on a button by
// default, which would put each result in WebKit's Tab order; a result is reached with the arrows
// from the field, so it carries no tabindex, and the clear button keeps its -1.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, renderPage } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const search = (page: Rendered) => page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const results = (page: Rendered) => [
  ...page.container.querySelectorAll<HTMLElement>("[data-sidebar-search-results] .sidebar-search-item"),
];

test("each result is a plain button: its classes, role and marks, and no tabindex", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "font");
  const items = results(page);
  expect(items.length).toBeGreaterThan(1);
  for (const item of items) {
    expect(item.tagName).toBe("BUTTON");
    expect(item.getAttribute("type")).toBe("button");
    expect(item.hasAttribute("tabindex")).toBe(false);
    expect(item.getAttribute("role")).toBe("option");
    expect(item.hasAttribute("disabled")).toBe(false);
    expect(item.hasAttribute("data-disabled")).toBe(false);
    expect(["sidebar-search-item sidebar-search-section", "sidebar-search-item sidebar-search-row"]).toContain(
      item.className,
    );
  }
  const sections = items.filter((item) => item.classList.contains("sidebar-search-section"));
  expect(sections.length).toBeGreaterThan(0);
  for (const section of sections) {
    expect(section.hasAttribute("data-page-hit")).toBe(true);
    expect(section.querySelector(":scope > .sidebar-search-icon > svg.icon")).not.toBeNull();
  }
  // One result is the active one, as before: aria-selected and data-active on the same button.
  const active = items.filter((item) => item.hasAttribute("data-active"));
  expect(active.length).toBe(1);
  expect(active[0]!.getAttribute("aria-selected")).toBe("true");
});

test("the pointer moving onto a result makes it the active one, and a click opens it", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "font");
  const row = page.container.querySelector<HTMLElement>(
    '[data-sidebar-search-results] .sidebar-search-row[data-row-key="terminal.fontSize"]',
  )!;
  expect(row).not.toBeNull();
  expect(row.hasAttribute("data-active")).toBe(false);
  await act(async () => {
    // React reads onMouseEnter from `mouseover`.
    row.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true, relatedTarget: null }));
  });
  expect(row.hasAttribute("data-active")).toBe(true);
  await click(row);
  expect(page.history.location.pathname).toBe("/settings/terminal");
  expect(page.history.location.search).toContain("focus=terminal.fontSize");
});

test("the clear button stays out of the Tab order, keeps the field's focus on press and empties it", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "font");
  const clear = page.container.querySelector<HTMLElement>(".search-clear")!;
  expect(clear.tagName).toBe("BUTTON");
  expect(clear.getAttribute("type")).toBe("button");
  expect(clear.getAttribute("tabindex")).toBe("-1");
  expect(clear.className).toBe("search-clear");
  expect(clear.getAttribute("aria-label")).not.toBe("");
  const press = new window.MouseEvent("mousedown", { bubbles: true, cancelable: true });
  await act(async () => {
    clear.dispatchEvent(press);
  });
  expect(press.defaultPrevented).toBe(true);
  await click(clear);
  expect(search(page).value).toBe("");
  expect(document.activeElement).toBe(search(page));
});
