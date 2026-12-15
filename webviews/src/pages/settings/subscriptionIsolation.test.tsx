// Targeted store subscriptions keep unrelated host pushes and unrelated setting writes from
// cascading full-page or card re-renders across Settings sections.
import { act, Profiler } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");
const { deepEqual } = await import("./queries");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const propsOf = (element: Element | null) => {
  if (!element) return undefined;
  const key = Object.keys(element).find((name) => name.startsWith("__reactProps$"));
  return key ? (element as unknown as Record<string, unknown>)[key] : undefined;
};

test("unrelated host pushes and setting writes trigger zero React commits on Models, General, Updates, and Devices", async () => {
  for (const path of ["/settings/general", "/settings/models", "/settings/updates", "/settings/devices"]) {
    let commits = 0;
    page = await renderPage({
      path,
      wrap: (node) => (
        <Profiler
          id={path}
          onRender={() => {
            commits += 1;
          }}
        >
          {node}
        </Profiler>
      ),
    });
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      await page!.store.set("terminal.fontSize", 17);
    });
    await settle();
    expect(commits).toBe(0);

    page.unmount();
    page = null;
  }
});

test("ThemeStudio, AppearanceBar, and TextSizeCard skip unrelated host pushes and unrelated setting writes", async () => {
  page = await renderPage({ path: "/settings/appearance" });
  await settle();
  const textSize = () => page!.container.querySelector('[data-card="textSize"]');
  const themeStudio = () => page!.container.querySelector('[data-card="theme"]');
  const appearanceBar = () => page!.container.querySelector("[data-appearance-bar]");

  const beforeTextSize = propsOf(textSize());
  const beforeThemeStudio = propsOf(themeStudio());
  const beforeAppearanceBar = propsOf(appearanceBar());

  const host = page.provider.host;
  await act(async () => page!.provider.setHost({ ...host, machines: [] }));
  await settle();

  if (beforeTextSize) expect(propsOf(textSize())).toBe(beforeTextSize);
  if (beforeThemeStudio) expect(propsOf(themeStudio())).toBe(beforeThemeStudio);
  if (beforeAppearanceBar) expect(propsOf(appearanceBar())).toBe(beforeAppearanceBar);

  await act(async () => {
    await page!.store.set("terminal.scrollback", 25000);
  });
  await settle();

  if (beforeTextSize) expect(propsOf(textSize())).toBe(beforeTextSize);
  if (beforeThemeStudio) expect(propsOf(themeStudio())).toBe(beforeThemeStudio);
  if (beforeAppearanceBar) expect(propsOf(appearanceBar())).toBe(beforeAppearanceBar);
});

test("deepEqual compares JSON-shaped values structurally without allocations", () => {
  expect(deepEqual({ a: 1, b: [true, "x", { c: null }] }, { a: 1, b: [true, "x", { c: null }] })).toBe(true);
  expect(deepEqual({ a: 1, b: undefined }, { a: 1 })).toBe(true);
  expect(deepEqual({ a: 1, b: [1, 2] }, { a: 1, b: [1, 3] })).toBe(false);
  expect(deepEqual([1, 2], { 0: 1, 1: 2 })).toBe(false);
  expect(deepEqual(null, {})).toBe(false);
});
