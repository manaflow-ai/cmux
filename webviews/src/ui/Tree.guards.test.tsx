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
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

const ITEMS: TreeItem[] = [
  { kind: "item", key: "alpha", depth: 0, text: "Alpha", expandable: true, expanded: false, content: "Alpha" },
  { kind: "item", key: "beta", depth: 0, text: "Beta", expandable: false, expanded: false, content: "Beta" },
];

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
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
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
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

describe("Tree keyboard guards", () => {
  test("ignores defaultPrevented, IME, Shift+nav/activate, and child inputs; preserves Shift+letter typeahead and plain keys", async () => {
    const selected: string[] = [];
    const expanded: Array<[string, boolean]> = [];
    const activated: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <Tree
          lines={ITEMS}
          selected="alpha"
          label="Files"
          onSelect={(key) => selected.push(key)}
          onExpand={(key, open) => expanded.push([key, open])}
          onActivate={(item) => activated.push(item.key)}
        />,
      );
    });

    const tree = container.querySelector<HTMLElement>('[role="tree"]')!;
    expect(tree).toBeTruthy();

    const childInput = document.createElement("input");
    tree.append(childInput);

    await act(async () => {
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      tree.dispatchEvent(prevented);
      tree.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      tree.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      tree.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("ArrowUp", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("Home", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("End", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("ArrowRight", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("ArrowLeft", { shiftKey: true }));
      tree.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      tree.dispatchEvent(keyEvent(" ", { shiftKey: true }));
      childInput.dispatchEvent(keyEvent("ArrowDown"));
      childInput.dispatchEvent(keyEvent("b"));
    });
    expect(selected).toEqual([]);
    expect(expanded).toEqual([]);
    expect(activated).toEqual([]);

    // Shift+letter typeahead still works.
    await act(async () => {
      tree.dispatchEvent(keyEvent("B", { shiftKey: true }));
    });
    expect(selected).toEqual(["beta"]);

    // Plain keys work normally.
    await act(async () => {
      tree.dispatchEvent(keyEvent("ArrowRight"));
      tree.dispatchEvent(keyEvent("Enter"));
    });
    expect(expanded).toEqual([["alpha", true]]);
    expect(activated).toEqual(["alpha"]);
  });
});
