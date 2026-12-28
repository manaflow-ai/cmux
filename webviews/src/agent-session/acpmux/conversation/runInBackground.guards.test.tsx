import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";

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
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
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

describe("useBackgroundKey IME guards", () => {
  test("ignores Ctrl+B with keyCode 229 or isComposing; fires on plain Ctrl+B", async () => {
    const { useBackgroundKey } = await import("./runInBackground");
    let calls = 0;
    function Harness() {
      useBackgroundKey(true, () => {
        calls += 1;
      });
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    await act(async () => {
      const ime = keyEvent("b", { ctrlKey: true, isComposing: true });
      window.dispatchEvent(ime);
      expect(ime.defaultPrevented).toBe(false);

      const webkitIme = keyEvent("b", { ctrlKey: true, keyCode: 229 });
      window.dispatchEvent(webkitIme);
      expect(webkitIme.defaultPrevented).toBe(false);
    });
    expect(calls).toBe(0);

    const plain = keyEvent("b", { ctrlKey: true });
    await act(async () => {
      window.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(calls).toBe(1);
  });
});
