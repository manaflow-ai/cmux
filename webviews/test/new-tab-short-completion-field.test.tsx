// The New Tab field with short-text completion (Lawrence 2026-12-05, "gm" to gmail.com): what shows is what
// Return does. The ghost draws the completion's rest; Tab takes it; Backspace drops it until the text changes;
// a dismissed list (Escape) drops it too, so Return asks. A sent prompt teaches the agent model once.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { EMPTY_OMNIBAR } = await importWithDom(() => import("../src/agent-session/acpmux/omnibar"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MutationObserver",
  "getSelection",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;
let window: JSDOM["window"];
const items = new Map<string, string>();

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true }).window;
  Object.assign(window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    // The page's own store (typed sites, the agent model): a fresh one per test.
    localStorage: {
      getItem: (key: string) => items.get(key) ?? null,
      setItem: (key: string, value: string) => void items.set(key, value),
      removeItem: (key: string) => void items.delete(key),
    },
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const noop = () => {};
const NOW = Date.now();

async function render(calls: unknown[][]) {
  items.clear();
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { omnibarContext } = await import("../src/agent-session/acpmux/omnibar");
  act(() => root?.unmount());
  root = createRoot(host);
  const omnibar = omnibarContext({
    ...EMPTY_OMNIBAR,
    sites: [
      { host: "gmail.com", typed: 12, visits: 20, last: NOW - 3_600_000 },
      { host: "localhost:5173", typed: 4, visits: 9, last: NOW - 3_600_000, http: true },
    ],
  });
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={noChat()}
        omnibar={omnibar}
        lastAgent="claude"
        now={NOW}
        onAsk={(...args) => calls.push(["ask", ...args])}
        onOpen={(url) => calls.push(["open", url])}
        onSearch={(text) => calls.push(["search", text])}
        onShell={noop}
        onJump={(target, id) => calls.push(["jump", target, id])}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
}

const handle = () => host.querySelector<MarkdownFieldElement>(".nt-field")!.acpmuxMarkdownField!;

/// Types `text` as the whole prompt, caret at its end; the editable element takes the keys.
async function type(text: string) {
  await act(async () => {
    handle().focus();
    handle().type(text);
  });
  return host.querySelector<HTMLElement>(".nt-field [contenteditable]")!;
}

const ghost = () => host.querySelector(".nt-field .acpmux-ghost-text")?.textContent ?? "";
const press = (field: HTMLElement, key: string) =>
  act(async () => field.dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true })));

test('"gm" draws "ail.com" after the caret and Return opens gmail.com', async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type("gm");
  expect(ghost()).toBe("ail.com");
  await press(field, "Enter");
  expect(calls).toEqual([["open", "https://gmail.com"]]);
});

test("Tab takes the completion into the field", async () => {
  await render([]);
  const field = await type("gm");
  await press(field, "Tab");
  expect(handle().value()).toBe("gmail.com");
});

test("an http-only site opens over http", async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type("lo");
  expect(ghost()).toBe("calhost:5173");
  await press(field, "Enter");
  expect(calls).toEqual([["open", "http://localhost:5173"]]);
});

test("Escape hides the list and the ghost: Return then asks with the text", async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type("gm");
  await press(field, "Escape");
  expect(ghost()).toBe("");
  await press(field, "Enter");
  expect(calls[0]?.[0]).toBe("ask");
  expect(calls[0]?.[2]).toBe("gm");
});

test("Backspace drops the ghost, not a letter; the completion comes back once the text changes", async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type("gm");
  await press(field, "Backspace");
  expect(handle().value()).toBe("gm");
  expect(ghost()).toBe("");
  await type("gma");
  await type("gm");
  expect(ghost()).toBe("ail.com");
});

test("a sent prompt teaches the agent model one pick", async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type("fix the swift build");
  await press(field, "Enter");
  expect(calls[0]?.[0]).toBe("ask");
  const model = JSON.parse(items.get("cmux.agentPane.harnessRouting") ?? "null") as { picks: number } | null;
  expect(model?.picks).toBe(1);
});
