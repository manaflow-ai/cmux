import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { KeyboardEvent as ReactKeyboardEvent } from "react";
import { MenuWindow, ROW_ATTRIBUTE } from "./menuWindow";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];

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
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(() => {
  document.body.innerHTML = "";
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("MenuWindow spaceKey keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Space during typeahead; consumes plain Space", () => {
    const popup = document.createElement("div");
    popup.className = "ui-popup";
    const row = document.createElement("div");
    row.setAttribute(ROW_ATTRIBUTE, "0");
    popup.append(row);
    document.body.append(popup);

    const menu = new MenuWindow();
    const labels = ["foo bar", "foo baz"];
    menu.update([2], (i) => labels[i] ?? "", undefined);
    // IME keyDown must be ignored
    const imeKey = {
      key: "f",
      defaultPrevented: false,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      keyCode: 229,
      nativeEvent: { isComposing: true },
      currentTarget: popup,
      target: row,
      preventDefault: () => {},
    } as unknown as ReactKeyboardEvent<HTMLElement>;
    expect(menu.keyDown(imeKey)).toBe(false);

    // Plain keyDown starts typeahead ("f")
    const startTypeahead = {
      key: "f",
      defaultPrevented: false,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      keyCode: 70,
      nativeEvent: { isComposing: false },
      currentTarget: popup,
      target: row,
      preventDefault: () => {},
    } as unknown as ReactKeyboardEvent<HTMLElement>;
    expect(menu.keyDown(startTypeahead)).toBe(true);

    for (const event of [
      keyEvent(" ", { metaKey: true }),
      keyEvent(" ", { ctrlKey: true }),
      keyEvent(" ", { altKey: true }),
      keyEvent(" ", { shiftKey: true }),
      keyEvent(" ", { isComposing: true }),
      keyEvent(" ", { keyCode: 229 }),
    ]) {
      Object.defineProperty(event, "target", { value: row });
      menu.spaceKey(event);
      expect(event.defaultPrevented).toBe(false);
    }

    const plain = keyEvent(" ");
    Object.defineProperty(plain, "target", { value: row });
    menu.spaceKey(plain);
    expect(plain.defaultPrevented).toBe(true);
    menu.reset();
  });

  test("ignores Shift-modified navigation keys in keyDown while preserving Shift+letter typeahead", () => {
    const popup = document.createElement("div");
    popup.className = "ui-popup";
    const row0 = document.createElement("div");
    row0.setAttribute(ROW_ATTRIBUTE, "0");
    row0.scrollIntoView = () => {};
    const row1 = document.createElement("div");
    row1.setAttribute(ROW_ATTRIBUTE, "1");
    row1.scrollIntoView = () => {};
    popup.append(row0, row1);
    document.body.append(popup);

    const menu = new MenuWindow();
    const labels = ["Alpha", "Beta"];
    menu.update([2], (i) => labels[i] ?? "", undefined);

    for (const key of ["ArrowDown", "ArrowUp", "Home", "End"]) {
      const shifted = {
        key,
        shiftKey: true,
        defaultPrevented: false,
        metaKey: false,
        ctrlKey: false,
        altKey: false,
        keyCode: 0,
        nativeEvent: { isComposing: false },
        currentTarget: popup,
        target: row0,
        preventDefault: () => {},
      } as unknown as ReactKeyboardEvent<HTMLElement>;
      expect(menu.keyDown(shifted)).toBe(false);
    }

    const upperTypeahead = {
      key: "B",
      shiftKey: true,
      defaultPrevented: false,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      keyCode: 66,
      nativeEvent: { isComposing: false },
      currentTarget: popup,
      target: row0,
      preventDefault: () => {},
    } as unknown as ReactKeyboardEvent<HTMLElement>;
    expect(menu.keyDown(upperTypeahead)).toBe(true);
    menu.reset();
  });
});
