import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { isSettleUndoKey } from "./settledChats";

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
    KeyboardEvent: win.KeyboardEvent,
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

describe("isSettleUndoKey IME & defaultPrevented guards", () => {
  test("rejects defaultPrevented, isComposing, and keyCode 229; accepts plain Cmd+Z", () => {
    expect(isSettleUndoKey(keyEvent("z", { metaKey: true, isComposing: true }))).toBe(false);
    expect(isSettleUndoKey(keyEvent("z", { metaKey: true, keyCode: 229 }))).toBe(false);
    const prevented = keyEvent("z", { metaKey: true });
    prevented.preventDefault();
    expect(isSettleUndoKey(prevented)).toBe(false);
    expect(isSettleUndoKey(keyEvent("z", { metaKey: true }))).toBe(true);
  });
});
