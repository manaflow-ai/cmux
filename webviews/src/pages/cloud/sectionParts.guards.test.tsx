import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { plainKeys } from "./sectionParts";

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

describe("plainKeys Shift, IME, and defaultPrevented guards", () => {
  test("ignores Shift+Enter/Escape, IME, and defaultPrevented; fires on plain Enter and Escape", async () => {
    let returns = 0;
    let escapes = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <input
          aria-label="Port"
          onKeyDown={plainKeys(
            () => {
              returns += 1;
            },
            () => {
              escapes += 1;
            },
          )}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input")!;
    await act(async () => {
      for (const key of ["Enter", "Escape"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        input.dispatchEvent(prevented);
        input.dispatchEvent(keyEvent(key, { shiftKey: true }));
        input.dispatchEvent(keyEvent(key, { isComposing: true }));
        input.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        input.dispatchEvent(keyEvent(key, { metaKey: true }));
        input.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        input.dispatchEvent(keyEvent(key, { altKey: true }));
      }
    });
    expect(returns).toBe(0);
    expect(escapes).toBe(0);

    const plainEnter = keyEvent("Enter");
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      input.dispatchEvent(plainEnter);
      input.dispatchEvent(plainEsc);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(returns).toBe(1);
    expect(escapes).toBe(1);
  });
});
