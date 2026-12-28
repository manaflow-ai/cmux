// l10n-allow-file: test fixture tree items, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Tree, type TreeItem } from "./Tree";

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
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const box = { x: 0, y: 0, top: 0, left: 0, right: 400, bottom: 400, width: 400, height: 400 };
  Object.defineProperties(win.HTMLElement.prototype, {
    getBoundingClientRect: { configurable: true, value: () => ({ ...box, toJSON: () => box }) },
    offsetHeight: { configurable: true, get: () => box.height },
    offsetWidth: { configurable: true, get: () => box.width },
    clientHeight: { configurable: true, get: () => box.height },
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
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

describe("Tree keyboard guards", () => {
  test("ignores defaultPrevented, IME, and Shift+navigation/activation keys while preserving Shift+letter typeahead", async () => {
    const selected: string[] = [];
    const expanded: Array<[string, boolean]> = [];
    const activated: string[] = [];
    const lines: TreeItem[] = [
      { kind: "item", key: "alpha", depth: 0, text: "Alpha", expandable: true, expanded: false, content: "Alpha" },
      { kind: "item", key: "beta", depth: 0, text: "Beta", expandable: false, expanded: false, content: "Beta" },
    ];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <Tree
          lines={lines}
          selected="alpha"
          label="Files"
          onSelect={(key) => selected.push(key)}
          onExpand={(key, open) => expanded.push([key, open])}
          onActivate={(item) => activated.push(item.key)}
        />,
      );
    });

    const tree = container.querySelector<HTMLElement>("[role=tree]")!;
    expect(tree).toBeTruthy();

    for (const key of ["ArrowDown", "ArrowUp", "ArrowRight", "ArrowLeft", "Home", "End", "Enter", " "]) {
      const prevented = keyEvent(key);
      prevented.preventDefault();
      await act(async () => {
        tree.dispatchEvent(prevented);
      });

      for (const init of [{ isComposing: true }, { keyCode: 229 }, { shiftKey: true }]) {
        const event = keyEvent(key, init);
        await act(async () => {
          tree.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(selected).toEqual([]);
    expect(expanded).toEqual([]);
    expect(activated).toEqual([]);

    // Shift+B still performs case-insensitive typeahead to "Beta".
    const shiftB = keyEvent("B", { shiftKey: true });
    await act(async () => {
      tree.dispatchEvent(shiftB);
    });
    expect(shiftB.defaultPrevented).toBe(true);
    expect(selected).toEqual(["beta"]);

    // Plain Enter activates the selected item.
    const enter = keyEvent("Enter");
    await act(async () => {
      tree.dispatchEvent(enter);
    });
    expect(enter.defaultPrevented).toBe(true);
    expect(activated).toEqual(["alpha"]);
  });
});
