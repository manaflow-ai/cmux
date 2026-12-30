import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "../model";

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
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    CustomEvent: win.CustomEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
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

describe("useSessionInfo Escape guards", () => {
  test("ignores keyCode 229 and modified Escape while focus is in session-info aside; closes on plain Escape", async () => {
    const { setHeaderState, resetHeaderStateForTests } = await import("../header/headerState");
    const { useSessionInfo } = await import("./useSessionInfo");
    setHeaderState({ inspector: true });
    try {
      const snapshot = {
        sessionId: "sess-1",
        connection: "connected",
        rows: [],
        summary: { sessionId: "sess-1", status: "idle" },
      } as unknown as AcpmuxSnapshot;

      let toggleFn: (() => void) | undefined;
      let isOpen: boolean | undefined;
      function Harness({ shell }: { shell: HTMLElement }) {
        const info = useSessionInfo({
          snapshot,
          shell,
          grants: [],
        });
        toggleFn = info.toggle;
        isOpen = info.shown;
        return (
          <div>
            <aside className="acpmux-session-info">
              <button type="button" data-testid="inside">
                Inside
              </button>
            </aside>
          </div>
        );
      }

      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);
      await act(async () => {
        root?.render(<Harness shell={container!} />);
      });

      if (!isOpen && toggleFn) {
        await act(async () => {
          toggleFn?.();
        });
      }
      expect(isOpen).toBe(true);

      const btn = container.querySelector('[data-testid="inside"]') as HTMLButtonElement;
      btn.focus();

      await act(async () => {
        document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
        document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
        document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
        document.dispatchEvent(keyEvent("Escape", { altKey: true }));
        document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      });
      expect(isOpen).toBe(true);

      const plain = keyEvent("Escape");
      await act(async () => {
        document.dispatchEvent(plain);
      });
      expect(plain.defaultPrevented).toBe(true);
      expect(isOpen).toBe(false);
    } finally {
      resetHeaderStateForTests();
    }
  });
});
