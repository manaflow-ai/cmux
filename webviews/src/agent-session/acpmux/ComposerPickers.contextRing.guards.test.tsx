import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";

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
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("ContextRing keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape/Tab; closes on plain Escape", async () => {
    const { ContextRing } = await import("./ComposerPickers");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <ContextRing chat="chat-ring-1" used={500} size={1000} onOpenDetails={() => {}} />
        </UiProvider>,
      );
    });

    const ring = container.querySelector<HTMLButtonElement>(".acpmux-context-ring");
    expect(ring).not.toBeNull();
    expect(ring?.getAttribute("aria-expanded")).toBe("false");

    await act(async () => {
      ring?.click();
    });
    expect(ring?.getAttribute("aria-expanded")).toBe("true");

    // Capture-phase Escape must ignore defaultPrevented, IME, and modified chords
    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      document.dispatchEvent(prevented);
      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Escape", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(ring?.getAttribute("aria-expanded")).toBe("true");

    // Trigger Tab with modifiers / IME / defaultPrevented must not move focus into the card
    ring?.focus();
    expect(document.activeElement).toBe(ring);
    await act(async () => {
      const preventedTab = keyEvent("Tab");
      preventedTab.preventDefault();
      ring?.dispatchEvent(preventedTab);
      ring?.dispatchEvent(keyEvent("Tab", { metaKey: true }));
      ring?.dispatchEvent(keyEvent("Tab", { ctrlKey: true }));
      ring?.dispatchEvent(keyEvent("Tab", { altKey: true }));
      ring?.dispatchEvent(keyEvent("Tab", { isComposing: true }));
      ring?.dispatchEvent(keyEvent("Tab", { keyCode: 229 }));
    });
    expect(document.activeElement).toBe(ring);
    expect(ring?.getAttribute("aria-expanded")).toBe("true");

    // Plain Escape closes the card
    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(ring?.getAttribute("aria-expanded")).toBe("false");
  });
});
