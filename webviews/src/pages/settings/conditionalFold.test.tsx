import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("conditional sub-row folding", () => {
  test("folds dependent browser rows and shows quiet summary when Enable built-in browser is off", async () => {
    page = await renderPage({ path: "/settings/browser" });
    const master = rowElement(page.container, "browser.enabled");
    expect(master.querySelector("[data-folded-summary]")).toBeNull();
    expect(rowElement(page.container, "browser.vimKeys").hasAttribute("data-folded")).toBe(false);

    await click(master.querySelector('[role="switch"]')!);
    const summary = rowElement(page.container, "browser.enabled").querySelector("[data-folded-summary]");
    expect(summary?.textContent).toBe("19 dependent settings hidden while off");

    const vimRow = rowElement(page.container, "browser.vimKeys");
    expect(vimRow.hasAttribute("data-folded")).toBe(true);
    expect(vimRow.getAttribute("aria-hidden")).toBe("true");
  });

  test("folds Motion sub-rows when Play Animations is off and unfolds when turned back on", async () => {
    page = await renderPage({
      path: "/settings/appearance",
      mock: { values: { "ui.animations.enabled": false } },
    });
    const master = rowElement(page.container, "ui.animations.enabled");
    expect(master.querySelector("[data-folded-summary]")?.textContent).toBe("5 dependent settings hidden while off");
    expect(rowElement(page.container, "ui.animations.tabs").hasAttribute("data-folded")).toBe(true);

    await click(master.querySelector('[role="switch"]')!);
    expect(rowElement(page.container, "ui.animations.enabled").querySelector("[data-folded-summary]")).toBeNull();
    expect(rowElement(page.container, "ui.animations.tabs").hasAttribute("data-folded")).toBe(false);
  });

  test("deep-link focus reveals a folded conditional row even while its parent is off", async () => {
    page = await renderPage({
      path: "/settings/browser?focus=browser.vimKeys",
      mock: { values: { "browser.enabled": false } },
    });
    const vimRow = rowElement(page.container, "browser.vimKeys");
    expect(vimRow.hasAttribute("data-folded")).toBe(false);
    expect(vimRow.getAttribute("aria-hidden")).toBeNull();
    // Sibling non-focused conditional rows stay folded.
    expect(rowElement(page.container, "browser.showBookmarksBar").hasAttribute("data-folded")).toBe(true);
  });

  test("search still finds and displays folded conditional rows without folding them", async () => {
    page = await renderPage({
      path: "/settings/browser",
      mock: { values: { "browser.enabled": false } },
    });
    const search = page.container.querySelector<HTMLInputElement>('input[type="search"]')!;
    const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      set.call(search, "Vim navigation");
      search.dispatchEvent(new window.Event("input", { bubbles: true }));
      await new Promise((resolve) => setTimeout(resolve, 60));
    });
    const hit = page.container.querySelector('[data-search-results] [data-row-key="browser.vimKeys"]');
    expect(hit).not.toBeNull();
    expect(hit?.hasAttribute("data-folded")).toBe(false);
  });
});
