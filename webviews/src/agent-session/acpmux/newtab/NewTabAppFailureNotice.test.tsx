// The reason an extension left its New Tab slot empty shows in the slot's room, in place (Leo, 2026-11-15:
// "i cant see a clock i cant see anything in the new tab"): never an empty room with the reason only in a log.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const globals = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, replacements);
const { NewTabAppFailureNotice } = await import("./NewTabAppFailureNotice");
const { pickedNewTabApp } = await import("../newTabModel");
afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope: globals });
});

async function show(reason: string) {
  const container = document.createElement("div");
  document.body.append(container);
  const root = createRoot(container);
  await act(async () => root.render(<NewTabAppFailureNotice app="local/clock" reason={reason} />));
  return { container, unmount: () => act(async () => root.unmount()) };
}

test("the notice names the extension and the host's reason, in place", async () => {
  const view = await show("TypeError: not a function (main.js:12:3)");
  const text = view.container.textContent ?? "";
  expect(text).toContain("local/clock");
  expect(text).toContain("TypeError: not a function (main.js:12:3)");
  expect(view.container.querySelector(".nt-app-failure")).not.toBeNull();
  await view.unmount();
});

test("a reason that is empty still says something", async () => {
  const view = await show("");
  expect((view.container.querySelector(".nt-app-failure-why")?.textContent ?? "").length).toBeGreaterThan(0);
  await view.unmount();
});

test("a visit whose app gave up has no slot, and the next Cmd-T adopt draws a fresh one", () => {
  const host = { app: "local/clock" } as Parameters<typeof pickedNewTabApp>[0];
  expect(pickedNewTabApp(host, 3, 3)).toBeUndefined();
  expect(pickedNewTabApp(host, 3, 4)).toBe("local/clock");
});
