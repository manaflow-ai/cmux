import { act } from "react";
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { MOTION_SURFACE_ITEMS } from "./components/motionSurfaceKeys";

const restore = installDom();
afterAll(() => restore());
const { click, ops, renderPage, resetRow, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("MotionSurfaceGrid", () => {
  test("renders the four per-surface motion toggles as a compact 2-column native switch grid", async () => {
    page = await renderPage({ path: "/settings/appearance" });
    const grid = page.container.querySelector("[data-motion-surface-grid]");
    expect(grid).not.toBeNull();
    for (const item of MOTION_SURFACE_ITEMS) {
      const cell = rowElement(page.container, item.key);
      const sw = cell.querySelector<HTMLButtonElement>('[role="switch"]');
      expect(sw).not.toBeNull();
      expect(sw?.getAttribute("aria-checked")).toBe("true");
    }
    const tabsSwitch = rowElement(page.container, "ui.animations.tabs").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(tabsSwitch);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "ui.animations.tabs", value: false }]);
    expect(tabsSwitch.getAttribute("aria-checked")).toBe("false");
  });

  test("disables all four surface switches when Play Animations is turned off", async () => {
    page = await renderPage({
      path: "/settings/appearance",
      mock: { values: { "ui.animations.enabled": false } },
    });
    const grid = page.container.querySelector("[data-motion-surface-grid]");
    expect(grid?.hasAttribute("data-inactive")).toBe(true);
    for (const item of MOTION_SURFACE_ITEMS) {
      const sw = rowElement(page.container, item.key).querySelector<HTMLButtonElement>('[role="switch"]')!;
      expect(sw.disabled).toBe(true);
    }
  });

  test("supports right-click Reset to Default on individual surface switches", async () => {
    page = await renderPage({
      path: "/settings/appearance",
      mock: { values: { "ui.animations.overlays": false } },
    });
    await resetRow(page.container, "ui.animations.overlays");
    expect(ops(page.provider, "cmux.settings.reset")).toEqual([{ key: "ui.animations.overlays" }]);
  });

  test("keeps all four keys individually searchable in SearchResults", async () => {
    page = await renderPage({ path: "/settings/appearance" });
    const search = page.container.querySelector<HTMLInputElement>('input[type="search"]')!;
    const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      set.call(search, "Animate Tabs");
      search.dispatchEvent(new window.Event("input", { bubbles: true }));
      await new Promise((resolve) => setTimeout(resolve, 60));
    });
    const hit = page.container.querySelector('[data-search-results] [data-row-key="ui.animations.tabs"]');
    expect(hit).not.toBeNull();
  });
});
