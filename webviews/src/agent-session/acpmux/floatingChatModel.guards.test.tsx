import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { QuickFloating } from "./floatingChatModel";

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

describe("useFloatingKeys capture shortcut guards", () => {
  test("ignores defaultPrevented and keyCode 229 on Cmd+J and Cmd+Shift+I; handles plain chords", async () => {
    const { useFloatingKeys } = await import("./floatingChatModel");
    const calls: string[] = [];
    const floating: QuickFloating = {
      state: { holding: true, collapsed: false, onTop: false },
      status: "idle",
      title: "Quick",
      setOnTop: () => {},
      setCollapsed: (next) => calls.push(`collapsed:${next}`),
      moveToTab: () => {},
      includeContext: () => calls.push("include"),
    };
    function Harness() {
      useFloatingKeys(floating);
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    await act(async () => {
      const webkitJ = keyEvent("j", { metaKey: true, keyCode: 229 });
      document.dispatchEvent(webkitJ);
      expect(webkitJ.defaultPrevented).toBe(false);

      const preventedJ = keyEvent("j", { metaKey: true });
      preventedJ.preventDefault();
      document.dispatchEvent(preventedJ);

      const webkitI = keyEvent("I", { metaKey: true, shiftKey: true, keyCode: 229 });
      document.dispatchEvent(webkitI);
      expect(webkitI.defaultPrevented).toBe(false);
    });
    expect(calls).toEqual([]);

    const plainJ = keyEvent("j", { metaKey: true });
    const plainI = keyEvent("I", { metaKey: true, shiftKey: true });
    await act(async () => {
      document.dispatchEvent(plainJ);
      document.dispatchEvent(plainI);
    });
    expect(plainJ.defaultPrevented).toBe(true);
    expect(plainI.defaultPrevented).toBe(true);
    expect(calls).toEqual(["collapsed:true", "include"]);
  });
});
