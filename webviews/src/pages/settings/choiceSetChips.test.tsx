import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, ops, renderPage, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("ChoiceSetEditor toggle chips", () => {
  test("renders browser.toolbarButtons as switch chips and toggles selection in schema order", async () => {
    page = await renderPage({
      path: "/settings/browser",
      mock: {
        values: {
          "browser.toolbarButtons": ["media", "downloads"],
        },
      },
    });
    const row = rowElement(page.container, "browser.toolbarButtons");
    const chips = [...row.querySelectorAll<HTMLButtonElement>('[data-choice-set] [role="switch"]')];
    expect(chips.length).toBeGreaterThanOrEqual(4);
    expect(row.querySelector('[data-choice="media"]')?.getAttribute("aria-checked")).toBe("true");
    expect(row.querySelector('[data-choice="favorites"]')?.getAttribute("aria-checked")).toBe("false");

    await click(row.querySelector<HTMLButtonElement>('[data-choice="favorites"]')!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "browser.toolbarButtons", value: ["media", "favorites", "downloads"] },
    ]);
  });
});
