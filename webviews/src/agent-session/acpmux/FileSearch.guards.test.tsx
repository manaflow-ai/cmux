// l10n-allow-file: test fixture paths and queries, not shipped UI.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { FileSearch } from "./FileSearch";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.querySelector("main")!;
  root = createRoot(container);
});

afterEach(async () => {
  jest.useRealTimers();
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

async function typeQuery(input: HTMLInputElement, value: string) {
  const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(input, value);
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    jest.runAllTimers();
    await Promise.resolve();
  });
}

test("FileSearch ignores modified navigation, submit, and close keys; Enter stops propagation", async () => {
  jest.useFakeTimers();
  const picked: string[] = [];
  let closed = 0;
  let bubbled = 0;
  await act(async () =>
    root!.render(
      <div
        role="presentation"
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <FileSearch
          search={async () => ({
            root: "/repo",
            results: [
              { path: "src/a.ts", matches: [] },
              { path: "src/b.ts", matches: [] },
            ],
          })}
          debounceMs={0}
          onPick={(path) => picked.push(path)}
          onClose={() => {
            closed += 1;
          }}
        />
      </div>,
    ),
  );
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  await typeQuery(input, "src");
  const firstId = input.getAttribute("aria-activedescendant");
  expect(firstId?.endsWith("-0")).toBe(true);

  const modifiers = [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const;
  for (const mod of modifiers) {
    for (const key of ["Escape", "ArrowDown", "ArrowUp", "Enter"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }] as const) {
    const event = new dom!.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true, ...mod });
    await act(async () => void input.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
  }
  expect(closed).toBe(0);
  expect(picked).toEqual([]);
  expect(input.getAttribute("aria-activedescendant")).toBe(firstId);

  // Plain Enter picks the highlighted match and stops propagation so parent handlers do not fire.
  bubbled = 0;
  const enter = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
  await act(async () => void input.dispatchEvent(enter));
  expect(enter.defaultPrevented).toBe(true);
  expect(picked).toEqual(["src/a.ts"]);
  expect(bubbled).toBe(0);

  // Shift+Tab still closes the transient palette as focus leaves.
  const shiftTab = new dom!.window.KeyboardEvent("keydown", {
    key: "Tab",
    shiftKey: true,
    bubbles: true,
    cancelable: true,
  });
  await act(async () => void input.dispatchEvent(shiftTab));
  expect(shiftTab.defaultPrevented).toBe(true);
  expect(closed).toBe(1);
});

test("FileSearch recovers to failed state when search throws synchronously", async () => {
  jest.useFakeTimers();
  await act(async () =>
    root!.render(
      <FileSearch
        search={() => {
          throw new Error("bridge offline");
        }}
        debounceMs={0}
        onPick={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  await typeQuery(input, "readme");
  expect(container.querySelector('[role="listbox"]')?.getAttribute("aria-busy")).toBe("false");
  expect(container.querySelector(".acpmux-file-note")).not.toBeNull();
});

test("FileSearch result rows only pick on primary mouse button", async () => {
  jest.useFakeTimers();
  const picked: string[] = [];
  await act(async () =>
    root!.render(
      <FileSearch
        search={async () => ({
          root: "/repo",
          results: [{ path: "src/index.ts", matches: [] }],
        })}
        debounceMs={0}
        onPick={(path) => picked.push(path)}
        onClose={() => {}}
      />,
    ),
  );
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  await typeQuery(input, "index");
  const option = container.querySelector('[role="option"]')!;
  for (const button of [1, 2]) {
    await act(async () => {
      option.dispatchEvent(new dom!.window.MouseEvent("mousedown", { bubbles: true, cancelable: true, button }));
    });
  }
  expect(picked).toEqual([]);
  await act(async () => {
    option.dispatchEvent(new dom!.window.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
  });
  expect(picked).toEqual(["src/index.ts"]);
});
