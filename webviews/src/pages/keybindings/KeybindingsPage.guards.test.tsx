import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import { createStrings } from "../shared/i18n";
import stringsTable from "./generated/strings.json";
import { KeybindingsPage } from "./KeybindingsPage";
import { MockKeybindingsProvider } from "./mockProvider";
import { KeybindingsStore } from "./store";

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
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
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

describe("KeybindingsPage defaultPrevented and Shift key guards", () => {
  test("ignores defaultPrevented and Shift+Escape/Shift+ArrowDown in search input; clears on plain Escape", async () => {
    const provider = new MockKeybindingsProvider();
    const store = new KeybindingsStore(provider);
    const strings = createStrings(stringsTable, ["en"]);

    let resets = 0;
    const origReset = store.resetQuery.bind(store);
    store.resetQuery = () => {
      resets += 1;
      return origReset();
    };
    const selects: Array<string | undefined> = [];
    const origSelect = store.select.bind(store);
    store.select = (id) => {
      selects.push(id);
      return origSelect(id);
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      await store.start();
      store.setText("split");
      root?.render(
        <UiProvider container={container!} dir="ltr">
          <KeybindingsPage store={store} strings={strings} />
        </UiProvider>,
      );
    });
    await settleReact();
    resets = 0;
    selects.length = 0;

    const search = container.querySelector<HTMLInputElement>("input.keys-search")!;
    expect(search).toBeTruthy();

    await act(async () => {
      search.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      search.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      search.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      search.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      search.dispatchEvent(preventedEsc);
      const preventedDown = keyEvent("ArrowDown");
      preventedDown.preventDefault();
      search.dispatchEvent(preventedDown);
    });
    expect(resets).toBe(0);
    expect(selects).toEqual([]);

    await act(async () => {
      search.dispatchEvent(keyEvent("Escape"));
    });
    expect(resets).toBe(1);
  });
});
