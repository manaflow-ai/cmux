// l10n-allow-file: test fixture feature tip strings, not shipped UI.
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
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    PointerEvent: win.MouseEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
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

describe("FeatureTip Escape key guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; closes on plain Escape", async () => {
    let closed = 0;
    container = document.createElement("div");
    const anchor = document.createElement("button");
    container.append(anchor);
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <FeatureTip
            anchor={anchor}
            open
            title="New shortcut"
            body="Try this shortcut."
            newLabel="New"
            closeLabel="Close tip"
            onClose={() => {
              closed += 1;
            }}
          />
        </UiProvider>,
      );
    });

    const popup = container.querySelector<HTMLElement>("[data-feature-tip]")!;
    expect(popup).toBeTruthy();

    const prevented = keyEvent("Escape");
    prevented.preventDefault();
    await act(async () => {
      popup.dispatchEvent(prevented);
    });

    for (const init of [
      { isComposing: true },
      { keyCode: 229 },
      { metaKey: true },
      { ctrlKey: true },
      { altKey: true },
      { shiftKey: true },
    ]) {
      const event = keyEvent("Escape", init);
      await act(async () => {
        popup.dispatchEvent(event);
      });
    }
    expect(closed).toBe(0);

    const plain = keyEvent("Escape");
    await act(async () => {
      popup.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(closed).toBe(1);
  });
});
