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

test("ArrowDown and ArrowUp scroll the active FileSearch option into view", async () => {
  jest.useFakeTimers();
  const scrolled: Array<{ id: string; block: unknown }> = [];
  dom!.window.HTMLElement.prototype.scrollIntoView = function (arg?: boolean | ScrollIntoViewOptions) {
    scrolled.push({ id: this.id, block: typeof arg === "object" ? arg?.block : arg });
  };
  const files = Array.from({ length: 12 }, (_, index) => ({
    path: `src/file-${index}.ts`,
    matches: [],
  }));
  await act(async () =>
    root!.render(
      <FileSearch
        search={async () => ({ root: "/repo", results: files })}
        debounceMs={0}
        onPick={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(input, "file");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    jest.runAllTimers();
    await Promise.resolve();
  });
  expect(container.querySelectorAll('[role="option"]').length).toBe(12);
  scrolled.length = 0;

  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
  });
  const activeId = input.getAttribute("aria-activedescendant")!;
  expect(activeId.endsWith("-1")).toBe(true);
  expect(scrolled).toContainEqual({ id: activeId, block: "nearest" });

  scrolled.length = 0;
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true }));
  });
  const topId = input.getAttribute("aria-activedescendant")!;
  expect(topId.endsWith("-0")).toBe(true);
  expect(scrolled).toContainEqual({ id: topId, block: "nearest" });
});

test("Tab closes FileSearch and stops propagation", async () => {
  let closed = 0;
  let bubbled = 0;
  await act(async () =>
    root!.render(
      // oxlint-disable-next-line jsx-a11y/no-static-element-interactions
      <div
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <FileSearch
          search={async () => ({ root: "/repo", results: [] })}
          debounceMs={0}
          onPick={() => {}}
          onClose={() => {
            closed += 1;
          }}
        />
      </div>,
    ),
  );
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  const event = new dom!.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
  await act(async () => {
    input.dispatchEvent(event);
  });
  expect(event.defaultPrevented).toBe(true);
  expect(closed).toBe(1);
  expect(bubbled).toBe(0);
});
