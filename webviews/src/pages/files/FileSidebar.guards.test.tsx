import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { FileSidebar } from "./FileSidebar";
import type { Row } from "./store";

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

const ROWS: Row[] = [
  { path: "alpha.ts", name: "alpha.ts", kind: "file", depth: 0, expanded: false },
  { path: "beta.ts", name: "beta.ts", kind: "file", depth: 0, expanded: false },
  { path: "dir", name: "dir", kind: "directory", depth: 0, expanded: false },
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
      private cb: ResizeObserverCallback;
      constructor(cb: ResizeObserverCallback) {
        this.cb = cb;
      }
      observe(target: Element) {
        this.cb(
          [
            {
              target,
              contentRect: {
                width: 240,
                height: 400,
                top: 0,
                left: 0,
                bottom: 400,
                right: 240,
                x: 0,
                y: 0,
                toJSON: () => {},
              } as DOMRectReadOnly,
              borderBoxSize: [{ inlineSize: 240, blockSize: 400 }],
              contentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
              devicePixelContentBoxSize: [{ inlineSize: 240, blockSize: 400 }],
            },
          ],
          this as unknown as ResizeObserver,
        );
      }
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

describe("FileSidebar keyboard IME, defaultPrevented, and Shift guards", () => {
  test("tree ignores IME, defaultPrevented, and Shift+navigation keys while keeping Shift+letter type-ahead and plain navigation", async () => {
    const selected: string[] = [];
    const opened: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <FileSidebar
          root={{ folder: "/repo", name: "repo" }}
          homeDir="/Users/you"
          recentFolders={[]}
          draggingPath={undefined}
          rows={ROWS}
          rootState={undefined}
          selectedPath="alpha.ts"
          activePath={undefined}
          width={240}
          creatingIn={null}
          onResizeWidth={() => {}}
          onRefresh={() => {}}
          onSelectPath={(path) => selected.push(path)}
          onExpandDir={() => {}}
          onCollapseDir={() => {}}
          onToggleDir={() => {}}
          onOpenFile={(path) => opened.push(path)}
          onStartCreate={() => {}}
          onCommitCreate={() => {}}
          onCancelCreate={() => {}}
          onChooseFolder={() => {}}
          onOpenFolder={() => {}}
          onStartDrag={() => {}}
        />,
      );
    });

    const tree = container.querySelector<HTMLElement>('[role="tree"]');
    expect(tree).toBeTruthy();

    await act(async () => {
      tree!.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      tree!.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      tree!.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
      tree!.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      tree!.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      tree!.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      tree!.dispatchEvent(prevented);
    });
    expect(selected).toEqual([]);
    expect(opened).toEqual([]);

    // Shift+letter type-ahead still jumps to matching row.
    await act(async () => {
      tree!.dispatchEvent(keyEvent("B", { shiftKey: true }));
    });
    expect(selected).toEqual(["beta.ts"]);

    // Plain ArrowDown and Enter work normally.
    await act(async () => {
      tree!.dispatchEvent(keyEvent("ArrowDown"));
      tree!.dispatchEvent(keyEvent("Enter"));
    });
    expect(selected).toEqual(["beta.ts", "beta.ts"]);
    expect(opened).toEqual(["alpha.ts"]);
  });

  test("inline create input ignores defaultPrevented Enter and Escape", async () => {
    const commits: string[] = [];
    let cancels = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    // Give the virtualizer a non-zero height so the create row renders.
    Object.defineProperty(window.HTMLElement.prototype, "getBoundingClientRect", {
      configurable: true,
      value: () => ({
        width: 240,
        height: 400,
        top: 0,
        left: 0,
        bottom: 400,
        right: 240,
        x: 0,
        y: 0,
        toJSON: () => {},
      }),
    });
    Object.defineProperty(window.HTMLElement.prototype, "offsetHeight", { configurable: true, value: 400 });
    Object.defineProperty(window.HTMLElement.prototype, "clientHeight", { configurable: true, value: 400 });

    await act(async () => {
      root?.render(
        <FileSidebar
          root={{ folder: "/repo", name: "repo" }}
          homeDir="/Users/you"
          recentFolders={[]}
          draggingPath={undefined}
          rows={ROWS}
          rootState={undefined}
          selectedPath={undefined}
          activePath={undefined}
          width={240}
          creatingIn={{ folder: "", kind: "file" }}
          onResizeWidth={() => {}}
          onRefresh={() => {}}
          onSelectPath={() => {}}
          onExpandDir={() => {}}
          onCollapseDir={() => {}}
          onToggleDir={() => {}}
          onOpenFile={() => {}}
          onStartCreate={() => {}}
          onCommitCreate={(_target, name) => commits.push(name)}
          onCancelCreate={() => {
            cancels += 1;
          }}
          onChooseFolder={() => {}}
          onOpenFolder={() => {}}
          onStartDrag={() => {}}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input.fv-tree-input");
    expect(input).toBeTruthy();

    await act(async () => {
      const preventedEnter = keyEvent("Enter");
      preventedEnter.preventDefault();
      input!.dispatchEvent(preventedEnter);
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      input!.dispatchEvent(preventedEsc);
    });
    expect(commits).toEqual([]);
    expect(cancels).toBe(0);

    await act(async () => {
      input!.dispatchEvent(keyEvent("Escape"));
    });
    expect(cancels).toBe(1);
  });
});
