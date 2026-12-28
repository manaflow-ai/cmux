import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { installUiPointer, type UiPointerControl } from "./picker";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let control: UiPointerControl | null = null;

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
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(() => {
  control?.stop();
  control = null;
  document.body.innerHTML = "";
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("installUiPointer capture keyboard guards", () => {
  test("ignores defaultPrevented, IME (isComposing / keyCode 229), and Shift/Cmd/Ctrl/Alt keys; handles plain Escape", () => {
    const target = document.createElement("button");
    target.textContent = "Inspect me";
    target.getBoundingClientRect = () =>
      ({
        left: 10,
        top: 10,
        width: 100,
        height: 30,
        right: 110,
        bottom: 40,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      }) as DOMRect;
    document.body.append(target);
    document.elementFromPoint = () => target;

    let posted = 0;
    let cancelled = 0;
    control = installUiPointer(document, {
      post: () => {
        posted += 1;
      },
      cancel: () => {
        cancelled += 1;
      },
    });
    control.start();
    control.highlight(20, 20);

    for (const event of [
      keyEvent("Enter", { isComposing: true }),
      keyEvent("Enter", { keyCode: 229 }),
      keyEvent("Enter", { shiftKey: true }),
      keyEvent("Enter", { metaKey: true }),
      keyEvent("Escape", { isComposing: true }),
      keyEvent("Escape", { keyCode: 229 }),
      keyEvent("Escape", { shiftKey: true }),
      keyEvent("Escape", { ctrlKey: true }),
      keyEvent("Escape", { altKey: true }),
    ]) {
      window.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(false);
    }
    const prevented = keyEvent("Escape");
    prevented.preventDefault();
    window.dispatchEvent(prevented);

    expect(posted).toBe(0);
    expect(cancelled).toBe(0);

    const plainEscape = keyEvent("Escape");
    window.dispatchEvent(plainEscape);
    expect(plainEscape.defaultPrevented).toBe(true);
    expect(cancelled).toBe(1);
  });
});
