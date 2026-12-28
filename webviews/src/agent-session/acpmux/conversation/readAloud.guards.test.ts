import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";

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

afterEach(async () => {
  const { setReadAloudState } = await import("./readAloud");
  setReadAloudState({ id: null });
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("readAloud capture Escape guards", () => {
  test("ignores IME (keyCode 229), defaultPrevented, and modified Escape; stops reading on plain Escape", async () => {
    const { setReadAloudState } = await import("./readAloud");
    let stops = 0;
    (window as unknown as { cmuxAcpmuxActions?: Record<string, () => Promise<void>> }).cmuxAcpmuxActions = {
      "readAloud.stop": async () => {
        stops += 1;
      },
    };
    setReadAloudState({ id: "msg-1" });

    for (const event of [
      keyEvent("Escape", { isComposing: true }),
      keyEvent("Escape", { keyCode: 229 }),
      keyEvent("Escape", { metaKey: true }),
      keyEvent("Escape", { ctrlKey: true }),
      keyEvent("Escape", { altKey: true }),
      keyEvent("Escape", { shiftKey: true }),
    ]) {
      window.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(false);
    }
    const prevented = keyEvent("Escape");
    prevented.preventDefault();
    window.dispatchEvent(prevented);
    expect(stops).toBe(0);

    const plain = keyEvent("Escape");
    window.dispatchEvent(plain);
    expect(plain.defaultPrevented).toBe(true);
    expect(stops).toBe(1);
  });
});
