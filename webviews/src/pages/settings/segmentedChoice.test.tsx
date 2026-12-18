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

describe("SegmentedChoiceEditor", () => {
  test("renders Notifications delivery rows as inline segmented pills and writes on click", async () => {
    page = await renderPage({ path: "/settings/notifications" });
    const row = rowElement(page.container, "notifications.delivery.permissionRequest");
    const radios = [...row.querySelectorAll<HTMLInputElement>('input[type="radio"]')];
    expect(radios.map((r) => r.value)).toEqual(["off", "badge", "banner"]);
    expect(radios.find((r) => r.value === "banner")?.checked).toBe(true);

    await click(radios.find((r) => r.value === "badge")!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "notifications.delivery.permissionRequest", value: "badge" },
    ]);
  });

  test("renders General Window choices as segmented pills while preserving dropdowns for generic choices", async () => {
    page = await renderPage({ path: "/settings/general" });
    const titlebar = rowElement(page.container, "window.titlebar");
    expect(titlebar.querySelector("[data-segmented-choice]")).not.toBeNull();
    await click(titlebar.querySelector<HTMLInputElement>('input[type="radio"][value="standard"]')!);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "window.titlebar", value: "standard" }]);

    const quit = rowElement(page.container, "app.quitBehavior");
    expect(quit.querySelector("select")).not.toBeNull();
  });

  test("keeps all Chat page choice controls as dropdown menus", async () => {
    page = await renderPage({ path: "/settings/chat" });
    expect(page.container.querySelector("[data-segmented-choice]")).toBeNull();
    for (const key of [
      "agentPane.display.streaming",
      "agentPane.display.layout.header",
      "agentPane.display.minimap",
      "agentPane.composerLook",
      "agentPane.attachmentView",
      "agentPane.display.unreadBanner",
      "agentPane.editedFiles.show",
    ]) {
      expect(rowElement(page.container, key).querySelector("select")).not.toBeNull();
    }
  });
});
