// l10n-allow-file: test fixture font names, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { ChatDisplayRows } from "./ChatDisplaySettings";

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

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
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

describe("ChatDisplayRows code font input Enter guards", () => {
  test("ignores IME, modified, and defaultPrevented Enter; commits and trims on plain Enter", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<ChatDisplayRows />);
    });

    const input = container.querySelector<HTMLInputElement>("input[type=text]")!;
    await act(async () => {
      setInputValue(input, "  JetBrains Mono  ");
    });
    expect(input.value).toBe("  JetBrains Mono  ");

    const guarded = [
      keyEvent("Enter", { isComposing: true }),
      keyEvent("Enter", { keyCode: 229 }),
      keyEvent("Enter", { metaKey: true }),
      keyEvent("Enter", { ctrlKey: true }),
      keyEvent("Enter", { altKey: true }),
      keyEvent("Enter", { shiftKey: true }),
    ];
    for (const event of guarded) {
      await act(async () => {
        input.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
      expect(input.value).toBe("  JetBrains Mono  ");
    }

    const prevented = keyEvent("Enter");
    prevented.preventDefault();
    await act(async () => {
      input.dispatchEvent(prevented);
    });
    expect(input.value).toBe("  JetBrains Mono  ");

    const plainEnter = keyEvent("Enter");
    await act(async () => {
      input.dispatchEvent(plainEnter);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(input.value).toBe("JetBrains Mono");
  });
});
