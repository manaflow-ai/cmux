import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { HomeKeyActions } from "./useHomeKeys";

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
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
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

describe("useHomeKeys modifier & IME guards", () => {
  test("ignores IME (keyCode 229), Ctrl+Cmd+K, Ctrl+Alt+Arrow, and modified Escape; handles plain Escape and Cmd+K", async () => {
    const { useHomeKeys } = await import("./useHomeKeys");
    const calls: string[] = [];
    const actions: HomeKeyActions = {
      openPalette: () => calls.push("palette"),
      move: (d, unread) => calls.push(`move:${d}:${unread}`),
      escape: (inField) => {
        calls.push(`escape:${inField}`);
        return true;
      },
      back: () => false,
      step: (d) => calls.push(`step:${d}`),
      reply: () => calls.push("reply"),
      thread: () => calls.push("thread"),
      copyLink: () => calls.push("copy"),
      resolve: () => calls.push("resolve"),
    };
    function Harness() {
      useHomeKeys(actions);
      return <div contentEditable="plaintext-only" data-testid="editor" />;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      window.dispatchEvent(keyEvent("k", { metaKey: true, ctrlKey: true }));
      window.dispatchEvent(keyEvent("ArrowDown", { altKey: true, ctrlKey: true }));
      const editor = container?.querySelector('[data-testid="editor"]') as HTMLElement;
      editor.dispatchEvent(keyEvent("j"));
    });
    expect(calls).toEqual([]);

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
      window.dispatchEvent(keyEvent("k", { metaKey: true }));
      window.dispatchEvent(keyEvent("ArrowDown", { altKey: true }));
    });
    expect(calls).toEqual(["escape:false", "palette", "move:1:false"]);
  });
});
