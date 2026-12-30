import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { useStripReorder } from "./stripReorder";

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

describe("useStripReorder keyboard guards", () => {
  test("ignores extra modifiers, IME, and defaultPrevented on Alt+Arrow; reorders on plain Alt+ArrowRight", async () => {
    const moves: Array<[string, number]> = [];
    function Harness() {
      const { ref } = useStripReorder(["chip-a", "chip-b"], (id, index) => moves.push([id, index]));
      return (
        <div ref={ref}>
          <span data-attachment-index="0">
            <button type="button" className="acpmux-attachment">
              A
            </button>
          </span>
          <span data-attachment-index="1">
            <button type="button" className="acpmux-attachment">
              B
            </button>
          </span>
        </div>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    const chipA = container.querySelector<HTMLButtonElement>(".acpmux-attachment");
    expect(chipA).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("ArrowRight", { altKey: true });
      prevented.preventDefault();
      chipA?.dispatchEvent(prevented);
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true, metaKey: true }));
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true, ctrlKey: true }));
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true, shiftKey: true }));
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true, isComposing: true }));
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true, keyCode: 229 }));
    });
    expect(moves).toEqual([]);

    await act(async () => {
      chipA?.dispatchEvent(keyEvent("ArrowRight", { altKey: true }));
    });
    expect(moves).toEqual([["chip-a", 1]]);
  });
});
