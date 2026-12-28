// l10n-allow-file: test fixture toolbar button label, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Toolbar, ToolbarButton } from "./Toolbar";
import { UiProvider } from "./UiProvider";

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
  const origMatches = win.HTMLElement.prototype.matches;
  win.HTMLElement.prototype.matches = function (this: HTMLElement, selector: string) {
    if (selector === ":focus-visible") return true;
    return origMatches.call(this, selector);
  } as typeof win.HTMLElement.prototype.matches;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    PointerEvent: win.MouseEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("ToolbarButton Escape tooltip dismiss guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; dismisses tooltip on plain Escape", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <Toolbar label="Actions">
            <ToolbarButton label="Bold">B</ToolbarButton>
          </Toolbar>
        </UiProvider>,
      );
    });

    const button = container.querySelector<HTMLButtonElement>("button.ui-toolbar-button")!;
    expect(button).toBeTruthy();

    // Focus with focus-visible opens the hint immediately.
    await act(async () => {
      button.focus();
      button.dispatchEvent(new window.FocusEvent("focus", { bubbles: true }));
    });

    // Guarded Escape keys must NOT dismiss the open hint.
    for (const init of [
      { isComposing: true },
      { keyCode: 229 },
      { metaKey: true },
      { ctrlKey: true },
      { altKey: true },
      { shiftKey: true },
    ]) {
      const event = keyEvent("Escape", init);
      await act(async () => {
        button.dispatchEvent(event);
      });
    }

    // Because the hint is still open after all guarded Escapes, a plain Escape dismisses it and calls preventDefault().
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      button.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);

    // A second plain Escape after dismissal finds no open hint and does not call preventDefault().
    const secondEsc = keyEvent("Escape");
    await act(async () => {
      button.dispatchEvent(secondEsc);
    });
    expect(secondEsc.defaultPrevented).toBe(false);
  });
});
