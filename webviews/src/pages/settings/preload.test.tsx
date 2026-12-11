// Settings on TanStack Router (Lawrence 2026-10-21, msg 8948): a section link preloads its section
// on hover (the router's intent preload runs the section route's loader), the click then reads
// nothing again, and the sidebar search lives in the route (`?q=`).
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, run, click, changeValue, ops, settle } = await import("./testing");
const { act } = await import("react");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const link = (page: Rendered, section: string) =>
  page.container.querySelector<HTMLElement>(`[data-section-link="${section}"]`)!;
const shown = (page: Rendered) => page.container.querySelector("[data-section]")?.getAttribute("data-section");
const actionReads = (page: Rendered, section: string) =>
  ops(page.provider, "cmux.settings.section.actions").filter(
    (params) => (params as { section?: string }).section === section,
  ).length;

/** The pointer entering `element`, as WebKit sends it (React's onMouseEnter reads `mouseover`). */
async function hover(element: Element): Promise<void> {
  await act(async () => {
    element.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true, relatedTarget: null }));
  });
}

/** Yields macrotasks until `done` holds (the router's intent preload waits its short delay). */
async function until(done: () => boolean): Promise<void> {
  for (let turn = 0; turn < 400 && !done(); turn += 1) await settle();
  expect(done()).toBe(true);
}

test("hovering a section link reads that section's host data before any click", async () => {
  page = await renderPage({ path: "/settings/general" });
  expect(actionReads(page, "keyboard")).toBe(0);
  await hover(link(page, "keyboard"));
  await until(() => actionReads(page!, "keyboard") === 1);
  // A preload changes nothing on screen.
  expect(shown(page)).toBe("general");
});

test("a click on a hovered section draws its data with no second read", async () => {
  page = await renderPage({ path: "/settings/general" });
  expect(ops(page.provider, "cmux.settings.keys.list").length).toBe(0);
  await hover(link(page, "developer"));
  await until(() => ops(page!.provider, "cmux.settings.keys.list").length === 1);
  await click(link(page, "developer"));
  expect(shown(page)).toBe("developer");
  expect(page.container.querySelector('[data-card="keys"]')).not.toBeNull();
  expect(ops(page.provider, "cmux.settings.keys.list").length).toBe(1);
});

test("a section opened by its route draws its buttons from the route's loader", async () => {
  page = await renderPage({ path: "/settings/general" });
  await run(() => page!.history.push("/settings/advanced"));
  expect(shown(page)).toBe("advanced");
  expect(page.container.querySelector('[data-action="reloadConfiguration"]')).not.toBeNull();
  // The loader's read is the one the card shows; mounting the card reads nothing more.
  expect(actionReads(page, "advanced")).toBe(1);
});

test("the search text is the route's search", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
  const routes: string[] = [];
  const stop = page.history.subscribe(() => routes.push(page!.history.location.href));
  await changeValue(field, "fon");
  await changeValue(field, "font");
  // A keystroke changes no route (a route change draws the page again, with every key); the route
  // takes the text once the field rests.
  expect(routes).toEqual([]);
  // React reads onBlur from focusout.
  await act(async () => field.dispatchEvent(new window.FocusEvent("focusout", { bubbles: true })));
  stop();
  expect(new URLSearchParams(page.history.location.search).get("q")).toBe("font");
  // Typing adds no history entries: Back leaves the search for the page before it.
  await click(link(page, "appearance"));
  expect(shown(page)).toBe("appearance");
  expect(field.value).toBe("");
  await run(() => page!.history.back());
  expect(new URLSearchParams(page.history.location.search).get("q")).toBe("font");
  expect(field.value).toBe("font");
});

test("a section link keeps the search the field did not leave, for Back", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
  await changeValue(field, "cursor");
  await click(link(page, "appearance"));
  expect(field.value).toBe("");
  await run(() => page!.history.back());
  expect(field.value).toBe("cursor");
});

test("a route change from elsewhere ends a search the field still holds", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
  await changeValue(field, "font");
  // The host (or a swipe back) opens a section while the field keeps its focus and its text.
  await run(() => page!.history.push("/settings/appearance"));
  expect(field.value).toBe("");
  expect(page.container.querySelector('[data-category-page][data-shown] [data-section="appearance"]')).not.toBeNull();
});

test("a route to a row of the same section ends a search the field still holds", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
  await changeValue(field, "font");
  // The host opens a row of the section the search was typed on (`?focus=`), the text not written.
  await run(() => page!.history.push("/settings/general?focus=window.titlebar"));
  expect(field.value).toBe("");
  expect(
    page.container.querySelector('[data-category-page][data-shown] [data-row-key="window.titlebar"]'),
  ).not.toBeNull();
});
