import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Tooltip, TooltipProvider } from "./Tooltip";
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
    HTMLButtonElement: win.HTMLButtonElement,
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

describe("Tooltip ui-card PageDown/PageUp scrollCard keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified PageDown/PageUp; scrolls on plain PageDown", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <TooltipProvider>
            <Tooltip label="Tall hover card" className="ui-card">
              <button type="button" className="tip-trigger">
                Info
              </button>
            </Tooltip>
          </TooltipProvider>
        </UiProvider>,
      );
    });

    const trigger = container.querySelector<HTMLButtonElement>(".tip-trigger")!;
    expect(trigger).toBeTruthy();
    await act(async () => {
      trigger.focus();
      trigger.dispatchEvent(new window.FocusEvent("focusin", { bubbles: true }));
    });
    const popup = document.querySelector<HTMLElement>(".ui-tooltip.ui-card");
    expect(popup).not.toBeNull();

    const scrolled: number[] = [];
    Object.defineProperty(popup!, "scrollHeight", { configurable: true, value: 400 });
    Object.defineProperty(popup!, "clientHeight", { configurable: true, value: 100 });
    popup!.scrollBy = (arg?: ScrollToOptions | number) => {
      if (typeof arg === "object" && arg?.top !== undefined) scrolled.push(arg.top);
    };

    const blocked: KeyboardEvent[] = [
      (() => {
        const event = keyEvent("PageDown");
        event.preventDefault();
        return event;
      })(),
      keyEvent("PageDown", { isComposing: true }),
      keyEvent("PageDown", { keyCode: 229 }),
      keyEvent("PageDown", { metaKey: true }),
      keyEvent("PageDown", { ctrlKey: true }),
      keyEvent("PageDown", { altKey: true }),
      keyEvent("PageDown", { shiftKey: true }),
      keyEvent("PageUp", { shiftKey: true }),
    ];
    for (const event of blocked) {
      await act(async () => {
        trigger.dispatchEvent(event);
      });
    }
    expect(scrolled).toEqual([]);

    const plain = keyEvent("PageDown");
    await act(async () => {
      trigger.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(scrolled.length).toBe(1);
    expect(scrolled[0]).toBeGreaterThan(0);
  });
});
