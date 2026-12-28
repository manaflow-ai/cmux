import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { PageClient } from "../shared/pageClient";
import { FilesStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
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

describe("FilesStore native drag Escape guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; ends drag on plain Escape", async () => {
    const client: PageClient = {
      call: async () => ({ awaited: false }) as never,
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    const store = new FilesStore(client);
    store.startDrag("README.md");
    expect(store.getSnapshot().draggingPath).toBe("README.md");

    const blocked: KeyboardEvent[] = [
      (() => {
        const event = keyEvent("Escape");
        event.preventDefault();
        return event;
      })(),
      keyEvent("Escape", { isComposing: true }),
      keyEvent("Escape", { keyCode: 229 }),
      keyEvent("Escape", { metaKey: true }),
      keyEvent("Escape", { ctrlKey: true }),
      keyEvent("Escape", { altKey: true }),
      keyEvent("Escape", { shiftKey: true }),
    ];
    for (const event of blocked) {
      window.dispatchEvent(event);
    }
    expect(store.getSnapshot().draggingPath).toBe("README.md");

    window.dispatchEvent(keyEvent("Escape"));
    expect(store.getSnapshot().draggingPath).toBeUndefined();
    store.dispose();
  });
});
