import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import table from "./generated/strings.json";
import { MockTasksProvider } from "./mockProvider";
import { TasksStore } from "./store";
import { TasksPage } from "./TasksPage";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "MouseEvent",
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
    MouseEvent: dom.window.MouseEvent,
    ResizeObserver: StubResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function mountPage(layout: "list" | "board", onParentKeyDown?: (key: string) => void) {
  const container = installDom();
  const provider = new MockTasksProvider();
  let key = 0;
  const store = new TasksStore(provider, {
    newKey: () => `k${++key}`,
    schedule: () => () => {},
    visible: () => true,
  });
  const unsub = store.subscribe(() => {});
  await store.start();
  await act(async () => {});
  const strings = createStrings(table, ["en"]);
  await act(async () => {
    root = createRoot(container);
    root.render(
      <div role="presentation" onKeyDown={(event) => onParentKeyDown?.(event.key)}>
        <TasksPage store={store} strings={strings} layout={layout} />
      </div>,
    );
  });
  return { container, store, unsub };
}

test("NewTaskField ignores IME keyCode 229 and modified Enter/Escape, while plain Escape clears and stops propagation", async () => {
  const parentEscapes: string[] = [];
  const { container, store, unsub } = await mountPage("list", (key) => {
    if (key === "Escape") parentEscapes.push(key);
  });
  try {
    const input = container.querySelector<HTMLInputElement>(".tasks-new-input")!;
    const beforeCount = store.getSnapshot().tasks.length;
    await act(async () => {
      Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "Ship wave 9");
      input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    expect(input.value).toBe("Ship wave 9");

    // IME keyCode 229 Enter and Escape must be ignored.
    for (const key of ["Enter", "Escape"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
      Object.defineProperty(event, "keyCode", { value: 229 });
      await act(async () => void input.dispatchEvent(event));
      expect(input.value).toBe("Ship wave 9");
      expect(store.getSnapshot().tasks.length).toBe(beforeCount);
    }

    // Modified Enter and Escape chords must pass through untouched.
    for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
      const enter = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(enter));
      expect(enter.defaultPrevented).toBe(false);
      expect(store.getSnapshot().tasks.length).toBe(beforeCount);

      const esc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(esc));
      expect(esc.defaultPrevented).toBe(false);
      expect(input.value).toBe("Ship wave 9");
    }

    // Plain Escape clears the input and stops propagation to the parent.
    parentEscapes.length = 0;
    const plainEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
    await act(async () => void input.dispatchEvent(plainEsc));
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(input.value).toBe("");
    expect(parentEscapes.length).toBe(0);
  } finally {
    unsub();
  }
});

test("BoardLayout clears column drag-target highlight on dragend and window blur", async () => {
  const { container, unsub } = await mountPage("board");
  try {
    const column = container.querySelector<HTMLElement>(".tasks-column")!;
    const board = container.querySelector<HTMLElement>(".tasks-board")!;

    const dragOver = () => {
      const event = new dom!.window.Event("dragover", { bubbles: true, cancelable: true });
      Object.defineProperty(event, "dataTransfer", { value: { dropEffect: "none" } });
      column.dispatchEvent(event);
    };

    await act(async () => dragOver());
    expect(column.classList.contains("targeted")).toBe(true);

    // Cancelling a drag (e.g. Escape) fires dragend without dragleave: highlight must clear.
    await act(async () => void board.dispatchEvent(new dom!.window.Event("dragend", { bubbles: true })));
    expect(column.classList.contains("targeted")).toBe(false);

    // Losing window focus while dragging also clears the highlight.
    await act(async () => dragOver());
    expect(column.classList.contains("targeted")).toBe(true);
    await act(async () => void dom!.window.dispatchEvent(new dom!.window.Event("blur")));
    expect(column.classList.contains("targeted")).toBe(false);
  } finally {
    unsub();
  }
});
