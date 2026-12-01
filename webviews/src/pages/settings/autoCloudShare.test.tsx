// Settings > Cloud (Cloud Workspaces): AutoCloud's Share of This Mac (autocloud.localShare), a 1-99% slider under
// Auto Places Chats in Cloud (Leo, 2026-11-29: "how much of your existing computer you want
// autocloud to be allowed to use? say like minimum 1%, maximum 99%?"). It is hidden while
// AutoCloud (`cloud.autoCloud`, default off) is off, and a drag writes the whole percent the CLI
// reads back (`cmux config get autocloud.localShare`).
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { displayNumber, parseNumber, unitLabel, valueText } from "./format";
import { rowsByKey, type NumberRange } from "./schema";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, rowElement, ops, settle } = await import("./testing");
const { act } = await import("react");

const KEY = "autocloud.localShare";
const percent: NumberRange = { min: 1, max: 99, step: 1, unit: "percent", placeholder: 50 };

test("a percent reads and parses as the whole number it stores", () => {
  expect(unitLabel(percent)).toBe("%");
  expect(displayNumber(50, percent)).toBe("50");
  expect(displayNumber(1, percent)).toBe("1");
  expect(parseNumber("73", percent)).toBe(73);
  expect(parseNumber("", percent)).toBeNull();
});

test("the row is 1-99% in whole steps, 50 by default, next to Auto Places Chats in Cloud", () => {
  const row = rowsByKey.get(KEY);
  expect(row).toBeDefined();
  expect(row!.kind).toBe("number");
  expect(row!.range).toEqual(percent);
  expect(row!.default).toBe(50);
  expect(row!.section).toBe(rowsByKey.get("cloud.autoCloud")!.section);
  expect(valueText(row!, 30)).toBe("30 %");
});

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const slider = (rendered: Rendered) =>
  rowElement(rendered.container, KEY).querySelector<HTMLInputElement>('input[type="range"]')!;

test("the row is hidden while AutoCloud is off", async () => {
  page = await renderPage({ path: "/settings/cloud", mock: { values: { "cloud.autoCloud": false } } });
  expect(page.container.querySelector(`[data-row-key="${KEY}"]`)).toBeNull();
  expect(page.container.querySelector(`[data-row-key="cloud.autoCloud"]`)).not.toBeNull();
});

test("with AutoCloud on, a drag writes the whole percent once on release", async () => {
  page = await renderPage({ path: "/settings/cloud", mock: { values: { "cloud.autoCloud": true } } });
  const input = slider(page);
  expect(input.disabled).toBe(false);
  expect(input.min).toBe("1");
  expect(input.max).toBe("99");
  expect(input.value).toBe("50");
  // The shared LocalShareSlider (session info draws the same one), with its whole percent beside it.
  expect(rowElement(page.container, KEY).querySelector(".local-share-value")?.textContent).toBe("50%");
  await act(async () => {
    Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!.call(input, "30");
    input.dispatchEvent(new window.Event("input", { bubbles: true }));
    input.dispatchEvent(new window.Event("change", { bubbles: true }));
  });
  await settle();
  const writes = ops(page.provider, "cmux.settings.set").filter((params) => (params as { key?: string }).key === KEY);
  expect(writes).toEqual([{ key: KEY, value: 30 }]);
});
