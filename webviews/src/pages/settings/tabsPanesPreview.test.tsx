import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, renderPage, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("TabsPanesPreview", () => {
  test("live-reflects tab bar position, vertical tabs, split sizing, and focus ring on Tabs and Panes", async () => {
    page = await renderPage({ path: "/settings/tabs" });
    const win = page.container.querySelector("[data-tp-window]");
    expect(win).not.toBeNull();
    expect(win?.getAttribute("data-tab-pos")).toBe("top");
    expect(win?.hasAttribute("data-vertical")).toBe(false);
    expect(page.container.querySelector("[data-tp-focused-pane]")?.getAttribute("data-ring")).toBe("none");

    // Toggle Vertical tabs ON
    const vertSwitch = rowElement(page.container, "tabs.verticalTabs").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(vertSwitch);
    expect(page.container.querySelector("[data-tp-window]")?.hasAttribute("data-vertical")).toBe(true);
    expect(page.container.querySelector("[data-tp-caption]")?.textContent).toContain("Vertical tabs");

    // Switch split sizing to Halve
    const splitSelect = rowElement(page.container, "layout.splitSizing").querySelector<HTMLSelectElement>("select")!;
    await changeValue(splitSelect, "halve");
    expect(page.container.querySelector("[data-tp-panes]")?.getAttribute("data-splits")).toBe("halve");

    // Enable Focus ring and verify active pane receives ring style
    const ringSwitch = rowElement(page.container, "focusRing.enabled").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(ringSwitch);
    expect(page.container.querySelector("[data-tp-focused-pane]")?.getAttribute("data-ring")).toBe("ring");
    expect(page.container.querySelector("[data-tp-caption]")?.textContent).toContain("Focus ring");
  });
});
