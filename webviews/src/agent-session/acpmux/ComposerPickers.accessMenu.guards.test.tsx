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

describe("AccessMenu 1-9 keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified digits; picks mode on plain digit", async () => {
    const { AccessMenu } = await import("./ComposerPickers");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    const picked: string[] = [];
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <AccessMenu
            label="Access"
            modes={[
              { id: "default", name: "Ask" },
              { id: "auto", name: "Auto" },
            ]}
            current="default"
            scope="chat-access-1"
            warning="Full access warning"
            managed={false}
            managedReason="Managed"
            help="Choose access"
            refusedReason="Refused"
            onMode={(id) => {
              picked.push(id);
            }}
          />
        </UiProvider>,
      );
    });

    const trigger = container.querySelector<HTMLButtonElement>(".acpmux-access-trigger");
    expect(trigger).not.toBeNull();
    await act(async () => {
      trigger?.click();
    });
    const popup = document.querySelector<HTMLElement>(".acpmux-access-menu");
    expect(popup).not.toBeNull();

    const blocked: KeyboardEvent[] = [
      (() => {
        const event = keyEvent("2");
        event.preventDefault();
        return event;
      })(),
      keyEvent("2", { isComposing: true }),
      keyEvent("2", { keyCode: 229 }),
      keyEvent("2", { metaKey: true }),
      keyEvent("2", { ctrlKey: true }),
      keyEvent("2", { altKey: true }),
    ];
    for (const event of blocked) {
      await act(async () => {
        popup?.dispatchEvent(event);
      });
    }
    expect(picked).toEqual([]);

    const plain = keyEvent("2");
    await act(async () => {
      popup?.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(picked).toEqual(["auto"]);
  });
});
