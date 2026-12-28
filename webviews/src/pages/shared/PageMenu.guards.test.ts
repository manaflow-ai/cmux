import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { KeyboardEvent as ReactKeyboardEvent } from "react";
import { pageMenuKey } from "./PageMenu";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    HTMLElement: win.HTMLElement,
    getComputedStyle: win.getComputedStyle.bind(win),
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

function makeEvent(overrides: Partial<ReactKeyboardEvent> & { isComposing?: boolean }): ReactKeyboardEvent {
  const target = document.createElement("button");
  target.getBoundingClientRect = () =>
    ({ left: 10, right: 50, top: 20, bottom: 40, width: 40, height: 20, x: 10, y: 20, toJSON: () => ({}) }) as DOMRect;
  let prevented = false;
  return {
    key: "ContextMenu",
    keyCode: 0,
    defaultPrevented: false,
    metaKey: false,
    ctrlKey: false,
    altKey: false,
    shiftKey: false,
    target,
    nativeEvent: { isComposing: Boolean(overrides.isComposing) },
    preventDefault: () => {
      prevented = true;
    },
    get _prevented() {
      return prevented;
    },
    ...overrides,
  } as unknown as ReactKeyboardEvent;
}

describe("pageMenuKey IME and modifier guards", () => {
  test("ignores IME (isComposing / keyCode 229), defaultPrevented, and Shift+ContextMenu; accepts plain ContextMenu and Shift+F10", () => {
    expect(pageMenuKey(makeEvent({ key: "ContextMenu", isComposing: true }))).toBeNull();
    expect(pageMenuKey(makeEvent({ key: "ContextMenu", keyCode: 229 }))).toBeNull();
    expect(pageMenuKey(makeEvent({ key: "ContextMenu", defaultPrevented: true }))).toBeNull();
    expect(pageMenuKey(makeEvent({ key: "ContextMenu", shiftKey: true }))).toBeNull();
    expect(pageMenuKey(makeEvent({ key: "F10", shiftKey: false }))).toBeNull();
    expect(pageMenuKey(makeEvent({ key: "F10", shiftKey: true, isComposing: true }))).toBeNull();

    expect(pageMenuKey(makeEvent({ key: "ContextMenu" }))).not.toBeNull();
    expect(pageMenuKey(makeEvent({ key: "F10", shiftKey: true }))).not.toBeNull();
  });
});
