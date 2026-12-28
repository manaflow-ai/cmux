import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { WindowedRows } from "./WindowedRows";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 200 });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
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

describe("WindowedRows Tab keyboard guards", () => {
  test("ignores IME Tab on the last mounted row; intercepts plain Tab to mount next row", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    const items = Array.from({ length: 80 }, (_, index) => `item-${index}`);
    await act(async () => {
      root?.render(
        <ul>
          <WindowedRows
            items={items}
            render={(item) => (
              <li key={item}>
                <button type="button">{item}</button>
              </li>
            )}
          />
        </ul>,
      );
    });

    const buttons = [...container.querySelectorAll<HTMLButtonElement>("li > button")];
    expect(buttons.length).toBeGreaterThan(0);
    expect(buttons.length).toBeLessThan(items.length);
    const lastButton = buttons[buttons.length - 1]!;
    lastButton.focus();

    const imeComposing = keyEvent("Tab", { isComposing: true });
    const ime229 = keyEvent("Tab", { keyCode: 229 });
    await act(async () => {
      lastButton.dispatchEvent(imeComposing);
      lastButton.dispatchEvent(ime229);
    });
    expect(imeComposing.defaultPrevented).toBe(false);
    expect(ime229.defaultPrevented).toBe(false);

    const plainTab = keyEvent("Tab");
    await act(async () => {
      lastButton.dispatchEvent(plainTab);
    });
    expect(plainTab.defaultPrevented).toBe(true);
  });
});
