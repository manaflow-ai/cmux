import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { UiProvider } from "../../../ui/UiProvider";
import { AllChatsList } from "./AllChatsList";
import { resetDeviceChatsForTests } from "./deviceChats";
import { resetSettledChatsForTests } from "./settledCache";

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

class FakeResizeObserver {
  private cb: ResizeObserverCallback;
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(target: Element) {
    this.cb(
      [
        {
          target,
          contentRect: {
            width: 600,
            height: 400,
            top: 0,
            left: 0,
            right: 600,
            bottom: 400,
            x: 0,
            y: 0,
            toJSON: () => ({}),
          } as DOMRectReadOnly,
          borderBoxSize: [{ inlineSize: 600, blockSize: 400 }],
          contentBoxSize: [{ inlineSize: 600, blockSize: 400 }],
          devicePixelContentBoxSize: [{ inlineSize: 600, blockSize: 400 }],
        },
      ],
      this as unknown as ResizeObserver,
    );
  }
  unobserve() {}
  disconnect() {}
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  win.HTMLElement.prototype.getBoundingClientRect = () =>
    ({ width: 600, height: 400, top: 0, left: 0, right: 600, bottom: 400, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
  Object.defineProperty(win.HTMLElement.prototype, "offsetHeight", { configurable: true, get: () => 400 });
  Object.defineProperty(win.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 400 });
  (win as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
  const replacements: Record<string, unknown> = {
    ResizeObserver: FakeResizeObserver,
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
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
  resetDeviceChatsForTests();
  resetSettledChatsForTests();
  window.localStorage.clear();
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("AllChatsList selection keyboard guards", () => {
  test("ignores IME, modified, defaultPrevented, and contenteditable Enter/Escape; opens selection on plain Enter", async () => {
    const brought: string[][] = [];
    const now = 1_700_000_000_000;
    const load = async () => ({
      chats: [
        { key: "chat-1", title: "First chat", harness: "claude", updatedAt: now - 1000, cwd: "/tmp/cmux" },
        { key: "chat-2", title: "Second chat", harness: "codex", updatedAt: now - 2000, cwd: "/tmp/cmux" },
      ],
      nextCursor: undefined,
      ready: true,
      enabled: true,
    });

    container = document.createElement("div");
    const editable = document.createElement("div");
    editable.setAttribute("contenteditable", "plaintext-only");
    document.body.append(editable, container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <AllChatsList load={load} onOpen={() => {}} onBring={(keys) => brought.push(keys)} now={now} />
        </UiProvider>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const row = container.querySelector<HTMLButtonElement>(".nt-all-row");
    expect(row).not.toBeNull();

    // Cmd-click selects the row without opening it
    await act(async () => {
      row?.dispatchEvent(new window.MouseEvent("click", { bubbles: true, cancelable: true, metaKey: true }));
    });
    expect(row?.getAttribute("data-selected")).toBe("true");

    // IME, modified, defaultPrevented, and contenteditable Enter/Escape must not bring or clear selection
    await act(async () => {
      const preventedEnter = keyEvent("Enter");
      preventedEnter.preventDefault();
      document.dispatchEvent(preventedEnter);
      document.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      document.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      document.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      document.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Enter", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      editable.dispatchEvent(keyEvent("Enter"));
      editable.dispatchEvent(keyEvent("Escape"));
    });
    expect(brought).toEqual([]);
    expect(row?.getAttribute("data-selected")).toBe("true");

    // Plain Enter brings the selected chat and clears selection
    await act(async () => {
      document.dispatchEvent(keyEvent("Enter"));
    });
    expect(brought).toEqual([["chat-1"]]);

    editable.remove();
  });
});
