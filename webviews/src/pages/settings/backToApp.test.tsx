// Settings in the app sidebar (`window.settingsPresentation` "sidebar", #74454 prototype): Back to App is
// the sections' first row, and a click asks the host to leave Settings (`cmux.settings.leave`). The
// host's `data-settings-sidebar` on <html> shows the row (appSidebar.css); this file checks the row and
// its op, and that the setting offers the Sidebar choice.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage } = await import("./testing");
const { rowsByKey } = await import("./schema");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const back = (page: Rendered) => page.container.querySelector<HTMLButtonElement>("[data-sidebar-back]");

test("Back to App sits first in the sidebar, before the search field", async () => {
  page = await renderPage();
  const sidebar = page.container.querySelector(".settings > .sidebar")!;
  const button = back(page);
  expect(button).not.toBeNull();
  expect(sidebar.firstElementChild).toBe(button);
  expect(button!.textContent).toBe("Back to App");
  expect(button!.type).toBe("button");
});

test("a click on Back to App asks the host to leave Settings once", async () => {
  page = await renderPage();
  expect(page.provider.left).toBe(0);
  await click(back(page)!);
  expect(page.provider.left).toBe(1);
  // Leaving is the host's: the page runs no catalog action for it.
  expect(page.provider.actionsRun).toEqual([]);
});

test("Open Settings In offers Sidebar after Tab and Full Window", () => {
  const row = rowsByKey.get("window.settingsPresentation");
  expect(row?.choices?.map((choice) => choice.value)).toEqual(["tab", "page", "sidebar"]);
});
