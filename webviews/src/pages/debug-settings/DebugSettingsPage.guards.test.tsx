import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { DebugSettingsPage } from "./DebugSettingsPage";
import type { DebugSettingsSnapshot, DebugSettingsStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("DebugSettingsPage search Escape IME guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape in search box; clears query on plain Escape", async () => {
    const queries: string[] = [];
    const snap = {
      connection: "connected",
      query: "trace",
      error: undefined,
      state: {
        selection: "all",
        sections: [{ id: "all", title: "All", items: [] }],
        groups: [],
        changedCount: 0,
        items: [],
      },
    } as unknown as DebugSettingsSnapshot;
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snap,
      setQuery: async (next: string) => {
        queries.push(next);
      },
      select: () => {},
    } as unknown as DebugSettingsStore;
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<DebugSettingsPage store={store} strings={strings} />);
    });

    const input = container.querySelector<HTMLInputElement>("input.ds-search")!;
    expect(input).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      input.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      input.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(queries).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(queries).toEqual([""]);
  });
});
