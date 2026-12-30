// l10n-allow-file: test fixture search label, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { MenuSearchField } from "./Menu";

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

describe("MenuSearchField IME propagation guard", () => {
  test("stops IME ArrowDown/ArrowUp/Tab/Escape from propagating to parent menu; passes plain navigation keys", async () => {
    const bubbled: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <div
          role="presentation"
          onKeyDown={(event) => {
            bubbled.push(event.key);
          }}
        >
          <MenuSearchField value="" onChange={() => {}} label="Filter" />
        </div>,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input[type=search]")!;
    expect(input).toBeTruthy();

    for (const key of ["ArrowDown", "ArrowUp", "Tab", "Escape"]) {
      for (const init of [{ isComposing: true }, { keyCode: 229 }]) {
        await act(async () => {
          input.dispatchEvent(keyEvent(key, init));
        });
      }
    }
    expect(bubbled).toEqual([]);

    for (const key of ["ArrowDown", "ArrowUp", "Tab", "Escape"]) {
      await act(async () => {
        input.dispatchEvent(keyEvent(key));
      });
    }
    expect(bubbled).toEqual(["ArrowDown", "ArrowUp", "Tab", "Escape"]);
  });
});
