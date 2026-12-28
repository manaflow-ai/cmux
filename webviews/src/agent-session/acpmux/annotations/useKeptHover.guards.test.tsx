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
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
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

describe("useKeptHover Escape guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape; closes on plain Escape", async () => {
    const { useKeptHover } = await import("./useKeptHover");
    let openState = false;
    let showFn: (() => void) | undefined;
    let keepFn: (() => void) | undefined;
    function Harness({ anchor }: { anchor: HTMLElement }) {
      const hover = useKeptHover(anchor);
      openState = hover.open;
      showFn = hover.show;
      keepFn = hover.keep;
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness anchor={container!} />);
    });

    await act(async () => {
      showFn?.();
      keepFn?.();
    });
    expect(openState).toBe(true);

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Escape", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      document.dispatchEvent(prevented);
    });
    expect(openState).toBe(true);

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(openState).toBe(false);
  });
});
