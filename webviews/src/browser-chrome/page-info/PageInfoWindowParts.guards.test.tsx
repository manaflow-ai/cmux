import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { WindowFrame } from "./PageInfoWindowParts";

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

describe("WindowFrame Escape and Enter guards", () => {
  test("ignores IME, defaultPrevented, modified keys, and Enter inside interactive controls", async () => {
    let closed = 0;
    let returned = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <WindowFrame
          look="parity"
          label="Site settings"
          onClose={() => {
            closed += 1;
          }}
          onReturn={() => {
            returned += 1;
          }}
        >
          <p className="body-copy">Details</p>
          <textarea aria-label="Notes" />
        </WindowFrame>,
      );
    });

    const bodyCopy = container.querySelector<HTMLElement>(".body-copy");
    const textarea = container.querySelector<HTMLTextAreaElement>("textarea");
    expect(bodyCopy).not.toBeNull();
    expect(textarea).not.toBeNull();

    await act(async () => {
      for (const key of ["Escape", "Enter"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        bodyCopy!.dispatchEvent(prevented);
        bodyCopy!.dispatchEvent(keyEvent(key, { isComposing: true }));
        bodyCopy!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        bodyCopy!.dispatchEvent(keyEvent(key, { metaKey: true }));
        bodyCopy!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        bodyCopy!.dispatchEvent(keyEvent(key, { altKey: true }));
        bodyCopy!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
      textarea!.dispatchEvent(keyEvent("Enter"));
    });
    expect(closed).toBe(0);
    expect(returned).toBe(0);

    const plainEnter = keyEvent("Enter");
    const plainEscape = keyEvent("Escape");
    await act(async () => {
      bodyCopy!.dispatchEvent(plainEnter);
      bodyCopy!.dispatchEvent(plainEscape);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(plainEscape.defaultPrevented).toBe(true);
    expect(returned).toBe(1);
    expect(closed).toBe(1);
  });
});
