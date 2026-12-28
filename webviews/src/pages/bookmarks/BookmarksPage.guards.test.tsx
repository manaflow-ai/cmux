import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { BookmarksPage } from "./BookmarksPage";
import type { BookmarksSnapshot, BookmarksStore } from "./store";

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

describe("BookmarksPage search Escape IME guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape in search box; clears on plain Escape", async () => {
    const texts: string[] = [];
    const snap = {
      connection: "connected",
      titles: { bar: "Bookmarks Bar", other: "Other Bookmarks" },
      tree: { nodes: new Map(), children: new Map() },
      collapsed: new Set<string>(),
      roots: [],
      folders: [],
      rows: [],
      results: [],
      selection: [],
      focus: undefined,
      folder: "bar",
      text: "cmux",
      editing: null,
      error: null,
      loading: false,
    } as unknown as BookmarksSnapshot;
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snap,
      setText: (next: string) => texts.push(next),
    } as unknown as BookmarksStore;
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<BookmarksPage store={store} strings={strings} />);
    });

    const input = container.querySelector<HTMLInputElement>('input[type="search"], input.bm-search')!;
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
    expect(texts).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(texts).toEqual([""]);
  });
});

describe("BookmarksPage Shift modifier guards", () => {
  test("ignores Shift+Arrow/Shift+Enter in search input and Shift+Delete in list while keeping list Shift+Arrow range select", async () => {
    const selects: Array<[string | undefined, string]> = [];
    const activates: string[] = [];
    let deletes = 0;
    const nodeA = { id: "a", kind: "bookmark", title: "Alpha", url: "https://a.example", parentId: "bar", index: 0 };
    const nodeB = { id: "b", kind: "bookmark", title: "Beta", url: "https://b.example", parentId: "bar", index: 1 };
    const snap = {
      connection: "connected",
      titles: { bar: "Bookmarks Bar", other: "Other Bookmarks" },
      icons: {},
      tree: {
        nodes: new Map([
          ["a", nodeA],
          ["b", nodeB],
        ]),
        children: new Map([["bar", ["a", "b"]]]),
      },
      collapsed: new Set<string>(),
      roots: [],
      folders: [],
      rows: [nodeA, nodeB],
      results: [nodeA, nodeB],
      selection: ["a"],
      focus: "a",
      folder: "bar",
      text: "",
      editing: null,
      error: null,
      loading: false,
    } as unknown as BookmarksSnapshot;
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snap,
      setText: () => {},
      select: (id: string | undefined, mode = "single") => selects.push([id, mode]),
      activate: (node: { id: string }) => activates.push(node.id),
      deleteSelection: async () => {
        deletes += 1;
      },
      requestIcons: async () => {},
    } as unknown as BookmarksStore;
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<BookmarksPage store={store} strings={strings} />);
    });

    const input = container.querySelector<HTMLInputElement>('input[type="search"], input.bm-search')!;
    const list = container.querySelector<HTMLElement>(".bm-list-pane")!;
    expect(input).toBeTruthy();
    expect(list).toBeTruthy();

    // In search input: Shift+ArrowDown and Shift+Enter must be ignored (let text selection work).
    await act(async () => {
      input.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(selects).toEqual([]);
    expect(activates).toEqual([]);

    // In list: Shift+Delete/Backspace and Shift+Enter must be ignored, while Shift+ArrowDown range-selects.
    await act(async () => {
      list.dispatchEvent(keyEvent("Delete", { shiftKey: true }));
      list.dispatchEvent(keyEvent("Backspace", { shiftKey: true }));
      list.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(deletes).toBe(0);
    expect(activates).toEqual([]);

    await act(async () => {
      list.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
    });
    expect(selects).toEqual([["b", "range"]]);
  });
});
