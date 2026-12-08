// Full Window Settings (`window.settingsPresentation: "page"`, #77120): the page renders a visible
// Back button in the sidebar and a Close button at the top-right corner, and handles Escape (after
// clearing search or letting inner controls dismiss themselves first) by calling `cmux.settings.close`.
// Tab mode (`full_window` absent or false) keeps its existing DOM and Escape behavior unchanged.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, fire, ops, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const search = (rendered: Rendered) => rendered.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const backButton = (rendered: Rendered) =>
  rendered.container.querySelector<HTMLButtonElement>('[data-settings-close="back"]');
const closeButton = (rendered: Rendered) =>
  rendered.container.querySelector<HTMLButtonElement>('[data-settings-close="button"]');

test("tab mode shows no full-window close buttons and Escape does not close", async () => {
  page = await renderPage({ path: "/settings/general" });
  expect(backButton(page)).toBeNull();
  expect(closeButton(page)).toBeNull();

  await fire(search(page), "keydown", { key: "Escape" });
  expect(ops(page.provider, "cmux.settings.close")).toEqual([]);
  expect(document.activeElement?.matches(".section-list .section-link[aria-current]")).toBe(true);
});

test("full-window mode renders visible Back and Close buttons that call cmux.settings.close", async () => {
  page = await renderPage({ path: "/settings/general", mock: { fullWindow: true } });
  const back = backButton(page);
  const close = closeButton(page);
  expect(back).not.toBeNull();
  expect(close).not.toBeNull();

  await click(back!);
  expect(ops(page.provider, "cmux.settings.close")).toHaveLength(1);

  await click(close!);
  expect(ops(page.provider, "cmux.settings.close")).toHaveLength(2);
});

test("full-window Escape clears a non-empty search first, then closes on empty search or from a row", async () => {
  page = await renderPage({ path: "/settings/general", mock: { fullWindow: true } });
  const field = search(page);

  // Non-empty search: first Escape clears the query without closing Settings.
  await changeValue(field, "titlebar");
  await fire(field, "keydown", { key: "Escape" });
  expect(field.value).toBe("");
  expect(ops(page.provider, "cmux.settings.close")).toEqual([]);

  // Empty search: Escape closes Full Window Settings immediately.
  await fire(field, "keydown", { key: "Escape" });
  expect(ops(page.provider, "cmux.settings.close")).toHaveLength(1);

  // From a category link or content element: Escape closes Full Window Settings.
  const link = page.container.querySelector<HTMLElement>(".section-list .section-link[aria-current]")!;
  link.focus();
  await fire(link, "keydown", { key: "Escape" });
  expect(ops(page.provider, "cmux.settings.close")).toHaveLength(2);
});

test("full-window Escape respects an inner control that already handled Escape", async () => {
  page = await renderPage({ path: "/settings/general", mock: { fullWindow: true } });
  const link = page.container.querySelector<HTMLElement>(".section-list .section-link[aria-current]")!;
  const intercept = (event: KeyboardEvent) => {
    if (event.key === "Escape") event.preventDefault();
  };
  link.addEventListener("keydown", intercept);
  try {
    link.focus();
    await fire(link, "keydown", { key: "Escape" });
    expect(ops(page.provider, "cmux.settings.close")).toEqual([]);
  } finally {
    link.removeEventListener("keydown", intercept);
  }
});

test("live host update toggles full-window close controls without remounting", async () => {
  page = await renderPage({ path: "/settings/general", mock: { fullWindow: false } });
  expect(backButton(page)).toBeNull();
  expect(closeButton(page)).toBeNull();

  await act(async () => page!.provider.setHost({ ...page!.provider.host, full_window: true }));
  await settle();
  expect(backButton(page)).not.toBeNull();
  expect(closeButton(page)).not.toBeNull();

  await act(async () => page!.provider.setHost({ ...page!.provider.host, full_window: false }));
  await settle();
  expect(backButton(page)).toBeNull();
  expect(closeButton(page)).toBeNull();
});
