import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { useEscapeToDismiss } from "../paneSurface";
import { useEscapeClosesSubagent } from "./subagentEscape";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit = {}) {
  return new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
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

describe("deferred Escape microtask cleanup guards", () => {
  test("useEscapeClosesSubagent and useEscapeToDismiss skip pending microtask callback after unmount", async () => {
    let subagentClosed = 0;
    let paneDismissed = 0;

    function Harness() {
      useEscapeClosesSubagent(true, () => {
        subagentClosed += 1;
      });
      useEscapeToDismiss(true, () => {
        paneDismissed += 1;
      });
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    // Dispatch Escape and synchronously unmount before queued microtasks run.
    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
      flushSync(() => {
        root?.unmount();
      });
      root = null;
      await Promise.resolve();
      await Promise.resolve();
    });

    expect(subagentClosed).toBe(0);
    expect(paneDismissed).toBe(0);

    // While still mounted, plain Escape fires both callbacks once the microtask runs.
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });
    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
      await Promise.resolve();
    });
    expect(subagentClosed).toBe(1);
    expect(paneDismissed).toBe(0); // first microtask called event.preventDefault()
  });
});
