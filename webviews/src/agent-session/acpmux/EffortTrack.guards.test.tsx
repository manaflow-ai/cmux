// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { EffortTrack } from "./EffortTrack";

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
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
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

describe("EffortTrack Escape key guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; handles plain Escape", async () => {
    let escapes = 0;
    let consumeEscape = true;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <EffortTrack
          efforts={[
            { id: "low", name: "Low" },
            { id: "high", name: "High", recommended: true },
          ]}
          current="high"
          onPick={() => {}}
          onRangeKey={(event) => {
            if (consumeEscape && event.key === "Escape") event.preventDefault();
          }}
          onEscape={() => {
            escapes += 1;
          }}
        />,
      );
    });

    const range = container.querySelector<HTMLInputElement>("input[type=range]")!;

    // When onRangeKey consumes Escape, onEscape must not fire.
    await act(async () => {
      range.dispatchEvent(keyEvent("Escape"));
    });
    expect(escapes).toBe(0);

    // Disable onRangeKey consumption and test IME + modifier guards.
    consumeEscape = false;
    const guarded = [
      keyEvent("Escape", { isComposing: true }),
      keyEvent("Escape", { keyCode: 229 }),
      keyEvent("Escape", { metaKey: true }),
      keyEvent("Escape", { ctrlKey: true }),
      keyEvent("Escape", { altKey: true }),
      keyEvent("Escape", { shiftKey: true }),
    ];
    for (const event of guarded) {
      await act(async () => {
        range.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(escapes).toBe(0);

    // Plain Escape fires onEscape once and prevents default.
    const plain = keyEvent("Escape");
    await act(async () => {
      range.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(escapes).toBe(1);
  });
});
