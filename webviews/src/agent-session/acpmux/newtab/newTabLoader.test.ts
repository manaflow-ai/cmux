import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { shouldEagerLoadNewTab } from "./newTabLoader";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(() => {
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("shouldEagerLoadNewTab returns true only when __cmuxNewTabContext is injected at document start", () => {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  for (const key of ["window"]) saved.set(key, scope[key]);
  Object.assign(scope, { window: dom.window });

  const win = dom.window as { __cmuxNewTabContext?: unknown };
  expect(shouldEagerLoadNewTab(win)).toBe(false);
  win.__cmuxNewTabContext = { initialKind: "agent" };
  expect(shouldEagerLoadNewTab(win)).toBe(true);
  dom.window.close();
});
