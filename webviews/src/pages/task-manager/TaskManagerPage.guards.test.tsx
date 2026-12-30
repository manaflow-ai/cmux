import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import type { Strings } from "../shared/i18n";
import type { TaskManagerState, TaskManagerStore } from "./store";
import { TaskManagerPage } from "./TaskManagerPage";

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
    navigator: win.navigator,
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

describe("TaskManagerPage table keyboard guards", () => {
  test("ignores IME, defaultPrevented, and modified ArrowDown/ArrowUp; steps selection on plain ArrowDown", async () => {
    const selected: Array<string | null> = [];
    const store = {
      select: (id: string | null) => selected.push(id),
      sort: () => {},
      kill: () => {},
    } as unknown as TaskManagerStore;
    const rows = [
      { id: "p1", name: "cmux", kind: "app", pid: 101, cpu: 1, memory: 100, killable: false },
      { id: "p2", name: "worker", kind: "agent", pid: 102, cpu: 2, memory: 200, killable: true },
    ];
    const state = {
      snapshot: { rows, sampledAt: 0 },
      rows,
      selected: "p1",
      sort: { key: "cpu", direction: "desc" },
      killing: undefined,
      error: undefined,
    } as unknown as TaskManagerState;
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <TaskManagerPage store={store} state={state} strings={strings} />
        </UiProvider>,
      );
    });

    const table = container.querySelector<HTMLTableElement>("table")!;
    expect(table).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      table.dispatchEvent(prevented);
      table.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      table.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      table.dispatchEvent(keyEvent("ArrowDown", { metaKey: true }));
      table.dispatchEvent(keyEvent("ArrowDown", { ctrlKey: true }));
      table.dispatchEvent(keyEvent("ArrowDown", { altKey: true }));
      table.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
    });
    expect(selected).toEqual([]);

    await act(async () => {
      table.dispatchEvent(keyEvent("ArrowDown"));
    });
    expect(selected).toEqual(["p2"]);
  });
});
