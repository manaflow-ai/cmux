import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { TunableControlView } from "./TunableControl";
import type { TunableRow, TunableValue } from "./types";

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

const NUMBER_ROW: TunableRow = {
  key: "motion.duration",
  label: "Duration",
  value: 10,
  defaultValue: 10,
  changed: false,
  control: {
    type: "number",
    min: 0,
    max: 100,
    step: 1,
    unit: "points",
  },
} as unknown as TunableRow;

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

describe("TunableControl NumberField key guards", () => {
  test("ignores IME, defaultPrevented, and modified Enter/Escape; commits on plain Enter and drops draft on plain Escape", async () => {
    const changes: TunableValue[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(<TunableControlView row={NUMBER_ROW} onChange={(v) => changes.push(v)} />);
    });

    const field = container.querySelector<HTMLInputElement>('[data-testid="ds.control.motion.duration.field"]')!;
    expect(field).toBeTruthy();

    const setFieldValue = (val: string) => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(field, val);
      field.dispatchEvent(new window.Event("input", { bubbles: true }));
    };

    await act(async () => {
      field.focus();
    });
    await act(async () => {
      setFieldValue("42");
    });
    expect(field.value).toBe("42");

    await act(async () => {
      field.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      field.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      field.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      field.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      field.dispatchEvent(keyEvent("Enter", { altKey: true }));
      field.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      const preventedEnter = keyEvent("Enter");
      preventedEnter.preventDefault();
      field.dispatchEvent(preventedEnter);

      field.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      field.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      field.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      field.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      field.dispatchEvent(preventedEsc);
    });
    expect(changes).toEqual([]);
    expect(field.value).toBe("42");

    // Plain Escape drops the draft back to stored value ("10").
    await act(async () => {
      const esc = keyEvent("Escape");
      field.dispatchEvent(esc);
      expect(esc.defaultPrevented).toBe(true);
    });
    expect(changes).toEqual([]);
    expect(field.value).toBe("10");

    // Typing again and pressing plain Enter commits the value.
    await act(async () => {
      setFieldValue("25");
    });
    await act(async () => {
      field.dispatchEvent(keyEvent("Enter"));
    });
    expect(changes).toEqual([25]);
  });
});
