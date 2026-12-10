// Settings search stays strictly on visible settings: unmatched queries show the empty state
// without an "Ask cmux" CTA or Enter fallback.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, fire, renderPage } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const search = (page: Rendered) => page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const ask = (page: Rendered) => page.container.querySelector<HTMLElement>("[data-ask-cmux], .sidebar-search-ask");

test("unmatched search shows empty state without an Ask cmux button", async () => {
  page = await renderPage();
  await changeValue(search(page), "font");
  expect(ask(page)).toBeNull();
  await changeValue(search(page), "show my   PRs in the sidebar");
  expect(ask(page)).toBeNull();
  expect(page.container.querySelector(".empty[data-open]")).not.toBeNull();
});

test("Return with no match does not trigger customize.open", async () => {
  page = await renderPage();
  await changeValue(search(page), "font");
  await fire(search(page), "keydown", { key: "Enter" });
  expect(page.provider.actionsRun).toEqual([]);
  await changeValue(search(page), "add a weather widget");
  await fire(search(page), "keydown", { key: "Enter" });
  expect(page.provider.actionsRun).toEqual([]);
});
