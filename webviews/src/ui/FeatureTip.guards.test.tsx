import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { FeatureTip } from "./FeatureTip";
import { UiProvider } from "./UiProvider";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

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
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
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

describe("FeatureTip Escape keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; closes on plain Escape", async () => {
    container = document.createElement("div");
    const anchor = document.createElement("button");
    document.body.append(anchor, container);
    root = createRoot(container);

    let closed = 0;
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <FeatureTip
            anchor={anchor}
            open
            title="New feature"
            body="Try this shortcut."
            newLabel="New"
            closeLabel="Close tip"
            onClose={() => (closed += 1)}
          />
        </UiProvider>,
      );
    });

    const tip = document.querySelector<HTMLElement>("[data-feature-tip]")!;
    expect(tip).toBeTruthy();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      tip.dispatchEvent(prevented);
      tip.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      tip.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      tip.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      tip.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      tip.dispatchEvent(keyEvent("Escape", { altKey: true }));
      tip.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(closed).toBe(0);

    await act(async () => {
      tip.dispatchEvent(keyEvent("Escape"));
    });
    expect(closed).toBe(1);
    anchor.remove();
  });
});
