import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { DialogButton } from "./DialogButton";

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

describe("DialogButton capture command shortcut guards", () => {
  test("ignores defaultPrevented, repeat, IME, and Shift+Cmd; clicks on plain Cmd+D", async () => {
    let clicks = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <DialogButton dialogKey={{ command: "d" }} onClick={() => (clicks += 1)}>
          Delete
        </DialogButton>,
      );
    });

    await act(async () => {
      const prevented = keyEvent("d", { metaKey: true });
      prevented.preventDefault();
      document.dispatchEvent(prevented);
      document.dispatchEvent(keyEvent("d", { metaKey: true, repeat: true }));
      document.dispatchEvent(keyEvent("d", { metaKey: true, shiftKey: true }));
      document.dispatchEvent(keyEvent("d", { metaKey: true, isComposing: true }));
      document.dispatchEvent(keyEvent("d", { metaKey: true, keyCode: 229 }));
    });
    expect(clicks).toBe(0);

    await act(async () => {
      document.dispatchEvent(keyEvent("d", { metaKey: true }));
    });
    expect(clicks).toBe(1);
  });
});
