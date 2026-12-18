import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, ops, renderPage, resetRow, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("Code Editor Tab size and Diff layout pickers", () => {
  test("Tab size renders 2/4/8/Custom segmented control and live 2-line indentation preview", async () => {
    page = await renderPage({ path: "/settings/editor" });
    const row = rowElement(page.container, "editor.tabSize");
    const radios = [...row.querySelectorAll<HTMLInputElement>('[data-tab-size-picker] input[type="radio"]')];
    expect(radios.map((r) => r.value)).toEqual(["2", "4", "8", "__custom__"]);
    expect(row.querySelector("[data-tab-size-guide]")?.textContent).toBe("····");
    expect(row.querySelector("[data-tab-size-meta]")?.textContent).toBe("4 spaces");

    // Pick 2 spaces
    await click(radios[0]!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "editor.tabSize", value: 2 }]);
    expect(row.querySelector("[data-tab-size-guide]")?.textContent).toBe("··");
    expect(row.querySelector("[data-tab-size-meta]")?.textContent).toBe("2 spaces");

    // Toggle Insert spaces OFF and verify indentation preview switches to tab arrow
    const insertSpacesSwitch = rowElement(page.container, "editor.insertSpaces").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(insertSpacesSwitch);
    expect(row.querySelector("[data-tab-size-guide]")?.textContent).toBe("→ ");
    expect(row.querySelector("[data-tab-size-meta]")?.textContent).toBe("Tab (2 cols)");
  });

  test("Diff layout renders Auto, Side by Side, and Unified visual thumbnails and updates setting", async () => {
    page = await renderPage({ path: "/settings/editor" });
    const row = rowElement(page.container, "diff.layout");
    const radios = [...row.querySelectorAll<HTMLInputElement>('[data-diff-layout-picker] input[type="radio"]')];
    expect(radios.map((r) => r.value)).toEqual(["auto", "split", "unified"]);
    expect(radios[0]!.checked).toBe(true);

    await click(radios[1]!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "diff.layout", value: "split" }]);
    expect(radios[1]!.checked).toBe(true);

    await resetRow(page.container, "diff.layout");
    expect(ops(page.provider, "cmux.settings.reset")).toEqual([{ key: "diff.layout" }]);
  });
});
