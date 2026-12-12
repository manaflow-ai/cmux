// The page's frame (SettingsApp), its sidebar (SectionList) and its route (SectionRoute) subscribe to
// the parts of the store they draw, not to the whole store. A store change none of them draws (a host
// list) renders the card that shows it, not the frame and every sidebar link: with whole-store
// subscriptions each such change drew the frame, scanned every category's rows for its badge and
// drew the sidebar again.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

/** React's props of a host element's last commit (`__reactProps$`): a new object when the
 * component that draws it rendered, the same one when React skipped it. */
const propsOf = (element: Element) => {
  const key = Object.keys(element).find((name) => name.startsWith("__reactProps$"));
  return key ? (element as unknown as Record<string, unknown>)[key] : undefined;
};

test("a host list change draws neither the page's frame nor the sidebar's links again", async () => {
  page = await renderPage({ path: "/settings/general" });
  const frame = () => page!.container.querySelector(".settings")!;
  const links = () => Array.from(page!.container.querySelectorAll(".sidebar .section-link"));
  expect(links().length).toBeGreaterThan(5);
  const frameBefore = propsOf(frame());
  const linksBefore = new Set(links().map(propsOf));

  const host = page.provider.host;
  await act(async () => page!.provider.setHost({ ...host, machines: host.machines.slice(0, 0) }));
  await settle();

  expect(propsOf(frame())).toBe(frameBefore);
  expect(links().filter((link) => !linksBefore.has(propsOf(link)))).toHaveLength(0);
});

test("a search shown follows the store: its results draw a changed state", async () => {
  page = await renderPage({ path: "/settings/general" });
  const field = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  const frame = () => page!.container.querySelector(".settings")!;
  await changeValue(field, "font");
  await settle();
  expect(page.container.querySelector("[data-sidebar-search-results]")).not.toBeNull();
  const frameBefore = propsOf(frame());

  const host = page.provider.host;
  await act(async () => page!.provider.setHost({ ...host, machines: host.machines.slice(0, 0) }));
  await settle();

  // While a search shows, the frame reads the whole state for its results, so it draws again.
  expect(propsOf(frame())).not.toBe(frameBefore);
});
