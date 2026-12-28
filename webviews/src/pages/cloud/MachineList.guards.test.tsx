import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { MachineList } from "./MachineList";
import type { MachineRow } from "./model";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = {
  language: "en",
  t: (key) => key,
  format: (key) => key,
};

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
  win.HTMLElement.prototype.scrollIntoView = () => {};
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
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

describe("MachineList Shift and IME keyboard guards", () => {
  test("ignores Shift+Arrow/Enter, IME, and defaultPrevented on listbox and rows; handles plain keys", async () => {
    const selected: string[] = [];
    const opened: string[] = [];
    const rows: MachineRow[] = [
      {
        id: "m1",
        title: "Alpha",
        status: "running",
        machine: { id: "m1", name: "Alpha", status: "running" } as never,
      },
      {
        id: "m2",
        title: "Beta",
        status: "running",
        machine: { id: "m2", name: "Beta", status: "running" } as never,
      },
    ];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <MachineList
          rows={rows}
          layout="rows"
          selection="m1"
          strings={strings}
          onSelect={(id) => selected.push(id)}
          onOpen={(id) => opened.push(id)}
          onPause={() => {}}
          onResume={() => {}}
        />,
      );
    });

    const listbox = container.querySelector<HTMLElement>('[role="listbox"]')!;
    const firstRow = container.querySelector<HTMLElement>('[role="option"]')!;
    expect(listbox).toBeTruthy();
    expect(firstRow).toBeTruthy();

    await act(async () => {
      for (const key of ["ArrowDown", "ArrowUp", "Enter"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        listbox.dispatchEvent(prevented);
        listbox.dispatchEvent(keyEvent(key, { shiftKey: true }));
        listbox.dispatchEvent(keyEvent(key, { isComposing: true }));
        listbox.dispatchEvent(keyEvent(key, { keyCode: 229 }));
      }
      firstRow.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      firstRow.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      firstRow.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
    });
    expect(selected).toEqual([]);
    expect(opened).toEqual([]);

    const plainDown = keyEvent("ArrowDown");
    const plainEnter = keyEvent("Enter");
    await act(async () => {
      listbox.dispatchEvent(plainDown);
      firstRow.dispatchEvent(plainEnter);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(selected).toEqual(["m2"]);
    expect(opened).toEqual(["m1"]);
  });
});
