import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { frameKeyStep, useFrameKeys } from "./frameKeys";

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

describe("frameKeyStep and useFrameKeys keyboard guards", () => {
  test("frameKeyStep accepts plain navigation keys and rejects IME, defaultPrevented, and modifiers", () => {
    expect(frameKeyStep({ key: "ArrowLeft", metaKey: false, ctrlKey: false, altKey: false })).toBe(-1);
    expect(frameKeyStep({ key: "ArrowRight", metaKey: false, ctrlKey: false, altKey: false })).toBe(1);
    expect(frameKeyStep({ key: "Home", metaKey: false, ctrlKey: false, altKey: false })).toBe(-Infinity);
    expect(frameKeyStep({ key: "End", metaKey: false, ctrlKey: false, altKey: false })).toBe(Infinity);

    expect(
      frameKeyStep({ key: "ArrowRight", metaKey: false, ctrlKey: false, altKey: false, shiftKey: true }),
    ).toBeUndefined();
    expect(
      frameKeyStep({ key: "ArrowRight", metaKey: false, ctrlKey: false, altKey: false, defaultPrevented: true }),
    ).toBeUndefined();
    expect(
      frameKeyStep({ key: "ArrowRight", metaKey: false, ctrlKey: false, altKey: false, isComposing: true }),
    ).toBeUndefined();
    expect(
      frameKeyStep({ key: "ArrowRight", metaKey: false, ctrlKey: false, altKey: false, keyCode: 229 }),
    ).toBeUndefined();
  });

  test("useFrameKeys ignores IME keys and Shift+Escape while fullscreen; exits fullscreen on plain Escape", async () => {
    const steps: number[] = [];
    const fullCalls: boolean[] = [];

    function Harness() {
      useFrameKeys(
        (delta) => steps.push(delta),
        true,
        (next) => fullCalls.push(next),
      );
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    await act(async () => {
      window.dispatchEvent(keyEvent("f", { isComposing: true }));
      window.dispatchEvent(keyEvent("f", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      window.dispatchEvent(keyEvent("ArrowRight", { shiftKey: true }));
      window.dispatchEvent(keyEvent("ArrowRight", { keyCode: 229 }));
    });
    expect(fullCalls).toEqual([]);
    expect(steps).toEqual([]);

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
      window.dispatchEvent(keyEvent("ArrowRight"));
    });
    expect(fullCalls).toEqual([false]);
    expect(steps).toEqual([1]);
  });
});
