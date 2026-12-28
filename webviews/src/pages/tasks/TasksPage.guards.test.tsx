import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import table from "./generated/strings.json";
import { MockTasksProvider } from "./mockProvider";
import { TasksStore } from "./store";
import { TasksPage } from "./TasksPage";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: StubResizeObserver,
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

describe("TasksPage quick-create input keyboard guards", () => {
  test("ignores defaultPrevented and Shift+Enter/Shift+Escape; creates on plain Enter and clears on plain Escape", async () => {
    const provider = new MockTasksProvider();
    const store = new TasksStore(provider);
    const created: string[] = [];
    const origCreate = store.createTask.bind(store);
    store.createTask = ((title: string) => {
      created.push(title);
      return origCreate(title);
    }) as typeof store.createTask;
    const strings = createStrings(table, ["en"]);

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<TasksPage store={store} strings={strings} layout="list" />);
    });

    const input = container.querySelector<HTMLInputElement>(".tasks-new-input")!;
    expect(input).not.toBeNull();

    await act(async () => {
      setInputValue(input, "Ship wave 26");
    });
    expect(input.value).toBe("Ship wave 26");

    await act(async () => {
      const preventedEnter = keyEvent("Enter");
      preventedEnter.preventDefault();
      input.dispatchEvent(preventedEnter);
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(created).toEqual([]);
    expect(input.value).toBe("Ship wave 26");

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(input.value).toBe("");

    await act(async () => {
      setInputValue(input, "Follow-up task");
    });
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(created).toEqual(["Follow-up task"]);
  });
});
