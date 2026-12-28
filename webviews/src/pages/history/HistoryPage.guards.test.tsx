import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { historySizes, installVirtualSizes } from "../../../test/support/virtualSizes";
import { UiProvider } from "../../ui/UiProvider";
import { createStrings } from "../shared/i18n";
import stringsTable from "./generated/strings.json";
import { HistoryPage } from "./HistoryPage";
import { MockHistoryProvider } from "./mockProvider";
import { HistoryStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let host: HTMLElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

async function waitFor<T>(read: () => T | null | undefined, label: string): Promise<T> {
  for (let i = 0; i < 40; i++) {
    const value = read();
    if (value !== null && value !== undefined) return value;
    await act(async () => {
      await Promise.resolve();
    });
    await settleReact();
  }
  throw new Error(`Timed out waiting for ${label}`);
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/history/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) =>
      setTimeout(() => callback(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  installVirtualSizes(win, historySizes);
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
  host = win.document.getElementById("root");
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("HistoryPage IME, defaultPrevented, and Shift key guards", () => {
  test("ignores IME, defaultPrevented, and Shift keys on search input and rows; handles plain keys", async () => {
    const provider = new MockHistoryProvider();
    const store = new HistoryStore(provider, { newKey: () => "k" });
    const strings = createStrings(stringsTable, ["en"]);

    const opened: string[] = [];
    const selected: Array<string | undefined> = [];
    const texts: string[] = [];
    const origOpen = store.open.bind(store);
    store.open = async (entry, newTab, click) => {
      opened.push(entry.id);
      return origOpen(entry, newTab, click);
    };
    const origSelect = store.select.bind(store);
    store.select = (id) => {
      selected.push(id);
      return origSelect(id);
    };
    const origSetText = store.setText.bind(store);
    store.setText = (text) => {
      texts.push(text);
      return origSetText(text);
    };

    root = createRoot(host!);
    await act(async () => {
      await store.start();
      root?.render(
        <UiProvider container={host!} dir="ltr">
          <HistoryPage store={store} strings={strings} />
        </UiProvider>,
      );
    });

    const firstEntry = await waitFor(() => store.getSnapshot().entries[0], "first history entry");
    await act(async () => {
      store.select(firstEntry.id);
      store.setText(firstEntry.title.slice(0, 3));
    });
    await settleReact();
    opened.length = 0;
    selected.length = 0;
    texts.length = 0;

    const search = await waitFor(() => host!.querySelector<HTMLInputElement>("input.history-search"), "search input");

    await act(async () => {
      // IME Enter/Escape/ArrowDown must be ignored.
      search.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      search.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      search.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      search.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      search.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      search.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      // Shift+keys must be ignored (e.g. Shift+Arrow selection in input).
      search.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      search.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      search.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      // Pre-prevented events must be ignored.
      const preventedEnter = keyEvent("Enter");
      preventedEnter.preventDefault();
      search.dispatchEvent(preventedEnter);
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      search.dispatchEvent(preventedEsc);
    });
    expect(opened).toEqual([]);
    expect(selected).toEqual([]);
    expect(texts).toEqual([]);

    // Plain Escape clears the search text.
    await act(async () => {
      search.dispatchEvent(keyEvent("Escape"));
    });
    expect(texts).toEqual([""]);

    // HistoryRow Enter guards: IME, Shift+Enter, and defaultPrevented must be ignored; plain Enter opens.
    const row = await waitFor(() => host!.querySelector<HTMLElement>("[role='option']"), "history row");
    await act(async () => {
      row.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      row.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      row.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      row.dispatchEvent(prevented);
    });
    expect(opened).toEqual([]);

    await act(async () => {
      row.dispatchEvent(keyEvent("Enter"));
    });
    expect(opened.length).toBe(1);
  });
});
