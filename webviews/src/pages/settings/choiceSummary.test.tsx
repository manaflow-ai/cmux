// Hide Sidebar Parts Until Hover (`sidebar.minimalMode`). The user, 2026-12-08: "this UI for hiding sections doesn't
// make any sense, not very descriptive: what is top and bottom, what is top sections?" Each choice is named after
// the parts of the sidebar it hides, and the row's line says what the set choice hides (the choice's `summary`).
import { afterAll, afterEach, expect, test } from "bun:test";
import { rowsByKey } from "./schema";
import { text } from "./strings";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, rowElement } = await import("./testing");
const { rowSummary } = await import("./components/SettingRow");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const KEY = "sidebar.minimalMode";

test("every choice names the parts it hides and says so in its summary", () => {
  const row = rowsByKey.get(KEY)!;
  const choices = Object.fromEntries((row.choices ?? []).map((choice) => [choice.value, choice]));
  // The stored values are the ones a saved cmux.json holds; the menu reads top to bottom.
  expect((row.choices ?? []).map((choice) => choice.value)).toEqual(["off", "top", "bottom", "both"]);
  expect(row.default).toBe("off");
  expect(choices.top!.title.text).toContain("Chief");
  expect(choices.top!.title.text).toContain("App Store");
  expect(choices.bottom!.title.text).toContain("Account");
  expect(choices.bottom!.title.text).toContain("Search");
  for (const choice of row.choices ?? []) expect(choice.summary?.key).toBe(`settings.${KEY}.${choice.value}.summary`);
  expect(choices.top!.summary!.text).toContain("Chief");
  expect(choices.bottom!.summary!.text).toContain("Search");
  expect(choices.both!.summary!.text).toContain("Search");
});

test("the row's line follows the chosen choice; a row whose choices have none keeps its own", () => {
  const row = rowsByKey.get(KEY)!;
  const lines = (row.choices ?? []).map((choice) => rowSummary(row, choice.value, true));
  expect(new Set(lines).size).toBe(4);
  expect(rowSummary(row, "top", true)).toBe(row.choices!.find((choice) => choice.value === "top")!.summary!.text);
  // A row whose choices carry no summary keeps its own line.
  const plain = rowsByKey.get("sidebar.groupGradient")!;
  expect(plain.choices?.some((choice) => choice.summary)).toBe(false);
  expect(rowSummary(plain, plain.default, false)).toBe(plain.summary ? text(plain.summary) : null);
});

test("the Sidebar page draws the set choice's summary under the title", async () => {
  for (const [value, part] of [
    ["off", "always shows"],
    ["top", "Chief"],
    ["bottom", "account button"],
    ["both", "Top items"],
  ] as const) {
    page = await renderPage({ path: "/settings/sidebar", mock: { values: { [KEY]: value } } });
    const line = rowElement(page.container, KEY).querySelector(".row-help")?.textContent ?? "";
    expect(line).toContain(part);
    page.unmount();
    page = null;
  }
});
