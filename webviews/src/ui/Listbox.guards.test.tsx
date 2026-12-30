// l10n-allow-file: test fixture list items, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Listbox } from "./Listbox";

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
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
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

describe("Listbox keyboard guards", () => {
  test("ignores defaultPrevented, IME, and Shift+navigation/activation keys while preserving Shift+letter typeahead", async () => {
    const opened: string[] = [];
    const items = [
      { id: "alpha", label: "Alpha" },
      { id: "beta", label: "Beta" },
    ];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <Listbox
          items={items}
          getKey={(item) => item.id}
          textValue={(item) => item.label}
          renderItem={(item) => <span>{item.label}</span>}
          label="Items"
          onOpen={(item) => opened.push(item.id)}
        />,
      );
    });

    const list = container.querySelector<HTMLElement>("[role=listbox]")!;
    expect(list).toBeTruthy();

    for (const key of ["ArrowDown", "ArrowUp", "Home", "End", "Enter", " "]) {
      const prevented = keyEvent(key);
      prevented.preventDefault();
      await act(async () => {
        list.dispatchEvent(prevented);
      });
      for (const init of [{ isComposing: true }, { keyCode: 229 }, { shiftKey: true }]) {
        const event = keyEvent(key, init);
        await act(async () => {
          list.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(opened).toEqual([]);

    // Shift+B still typeahead-highlights Beta; plain Enter opens Beta.
    const shiftB = keyEvent("B", { shiftKey: true });
    await act(async () => {
      list.dispatchEvent(shiftB);
    });
    expect(shiftB.defaultPrevented).toBe(true);

    const plainEnter = keyEvent("Enter");
    await act(async () => {
      list.dispatchEvent(plainEnter);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(opened).toEqual(["beta"]);
  });
});
