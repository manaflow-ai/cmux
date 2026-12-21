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

describe("VisualChoiceEditor", () => {
  test("renders visual diagram tiles for Appearance mode and writes selection on click", async () => {
    page = await renderPage({ path: "/settings/appearance" });
    const row = rowElement(page.container, "appearance.mode");
    const radios = [...row.querySelectorAll<HTMLInputElement>('input[type="radio"]')];
    expect(radios.map((r) => r.value)).toEqual(["system", "light", "dark"]);
    expect(radios.find((r) => r.value === "system")?.checked).toBe(true);

    await click(radios.find((r) => r.value === "dark")!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "appearance.mode", value: "dark" }]);
  });

  test("renders visual diagram tiles for Sidebar workspace color style and Tabs chrome style", async () => {
    page = await renderPage({ path: "/settings/sidebar" });
    const wsRow = rowElement(page.container, "workspaceColors.indicatorStyle");
    const wsRadios = [...wsRow.querySelectorAll<HTMLInputElement>('input[type="radio"]')];
    expect(wsRadios.map((r) => r.value)).toEqual(["glass", "dot", "leftRail", "fill"]);
    await click(wsRadios.find((r) => r.value === "leftRail")!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "workspaceColors.indicatorStyle", value: "leftRail" },
    ]);
    page.unmount();

    page = await renderPage({ path: "/settings/tabs" });
    const chromeRow = rowElement(page.container, "appearance.chromeStyle");
    const chromeRadios = [...chromeRow.querySelectorAll<HTMLInputElement>('input[type="radio"]')];
    expect(chromeRadios.map((r) => r.value)).toEqual(["flat", "shell", "connected-tab-sheet"]);
    await click(chromeRadios.find((r) => r.value === "connected-tab-sheet")!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "appearance.chromeStyle", value: "connected-tab-sheet" },
    ]);
  });

  test("defaults unset appearance.backgroundBlur to none tile", async () => {
    page = await renderPage({ path: "/settings/appearance" });
    const row = rowElement(page.container, "appearance.backgroundBlur");
    const noneRadio = row.querySelector<HTMLInputElement>('input[type="radio"][value="none"]')!;
    expect(noneRadio.checked).toBe(true);
  });
});
