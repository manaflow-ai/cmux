import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { StashPage } from "./StashPage";
import type { StashStore } from "./store";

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

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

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

describe("StashPage search Escape guards", () => {
  test("ignores defaultPrevented and Shift+Escape on search input; clears on plain Escape", async () => {
    const queries: string[] = [];
    const snap = {
      phase: "ready",
      query: "demo",
      groups: [
        {
          id: "g1",
          name: "Saved Tabs",
          created_at_ms: 1700000000000,
          members: [{ id: "m1", kind: "browser", title: "Demo", url: "https://example.com" }],
        },
      ],
      busy: undefined,
      error: undefined,
      importOpen: false,
      importText: "",
    };
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snap,
      setQuery: (q: string) => queries.push(q),
      restore: async () => {},
      delete: async () => {},
    } as unknown as StashStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<StashPage store={store} strings={strings} />);
    });

    const input = container.querySelector<HTMLInputElement>("input.stash-search")!;
    expect(input).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      input.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
    });
    expect(queries).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(queries).toEqual([""]);
  });
});
