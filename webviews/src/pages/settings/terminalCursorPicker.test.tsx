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

describe("TerminalCursorPicker", () => {
  test("renders live prompt preview, four visual cursor tiles, and native blink switch", async () => {
    page = await renderPage({ path: "/settings/terminal" });
    const picker = page.container.querySelector("[data-terminal-cursor-picker]");
    expect(picker).not.toBeNull();
    expect(picker?.querySelector("[data-tc-status]")?.textContent).toBe("Ghostty config");

    const radios = [
      ...page.container.querySelectorAll<HTMLInputElement>('[data-terminal-cursor-tiles] input[type="radio"]'),
    ];
    expect(radios.map((r) => r.value)).toEqual(["block", "bar", "underline", "block_hollow"]);

    // Pick Bar cursor and verify live preview updates immediately
    await click(radios[1]!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "terminal.cursorStyle", value: "bar" }]);
    expect(page.container.querySelector("[data-tc-live-cursor]")?.getAttribute("data-shape")).toBe("bar");
    expect(page.container.querySelector("[data-tc-status]")?.textContent).toBe("Bar · Ghostty blink");

    // Toggle Blink cursor ON and verify live preview blink attribute updates
    const blinkSwitch = rowElement(page.container, "terminal.cursorBlink").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(blinkSwitch);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "terminal.cursorStyle", value: "bar" },
      { key: "terminal.cursorBlink", value: "on" },
    ]);
    expect(page.container.querySelector("[data-tc-live-cursor]")?.hasAttribute("data-blink")).toBe(true);
    expect(page.container.querySelector("[data-tc-status]")?.textContent).toBe("Bar · Blinking");
  });

  test("supports right-click Reset to Default on cursor style and blink", async () => {
    page = await renderPage({
      path: "/settings/terminal",
      mock: { values: { "terminal.cursorStyle": "underline", "terminal.cursorBlink": "on" } },
    });
    await resetRow(page.container, "terminal.cursorStyle");
    await resetRow(page.container, "terminal.cursorBlink");
    expect(ops(page.provider, "cmux.settings.reset")).toEqual([
      { key: "terminal.cursorStyle" },
      { key: "terminal.cursorBlink" },
    ]);
  });
});
