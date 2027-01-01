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

describe("KeyboardPreview", () => {
  test("live-reflects key style, ⌘1–⌘9 target, ⌘9 behavior, and modifier hold hints", async () => {
    page = await renderPage({ path: "/settings/keyboard" });
    expect(page.container.querySelector("[data-keyboard-preview]")).not.toBeNull();
    expect(page.container.querySelector("[data-kb-style-label]")?.textContent).toBe("Standard");
    expect(page.container.querySelector("[data-kb-target-label]")?.textContent).toBe("Workspaces");

    // Switch key style to Vim
    const styleSelect = rowElement(page.container, "app.keyStyle").querySelector<HTMLSelectElement>("select")!;
    await changeValue(styleSelect, "vim");
    expect(page.container.querySelector("[data-kb-style-label]")?.textContent).toBe("Vim");
    expect(page.container.querySelector("[data-kb-caps]")?.textContent).toContain("gg");

    // Switch ⌘1–⌘9 to Tabs and ⌘9 to Ninth
    const digitsSelect = rowElement(page.container, "tabs.commandDigits").querySelector<HTMLSelectElement>("select")!;
    await changeValue(digitsSelect, "tabs");
    const cmd9Select = rowElement(page.container, "sidebar.cmd9").querySelector<HTMLSelectElement>("select")!;
    await changeValue(cmd9Select, "ninth");
    expect(page.container.querySelector("[data-kb-target-label]")?.textContent).toBe("Tabs");
    expect(page.container.querySelector("[data-kb-cmd9-slot]")?.textContent).toContain("Tab #9");

    // Toggle modifier hold hints OFF
    const hintsSwitch = rowElement(page.container, "shortcuts.showModifierHoldHints").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(hintsSwitch);
    expect(page.container.querySelector("[data-kb-hints-meta]")?.textContent).toContain("Hold ⌘ hints off");
  });
});
