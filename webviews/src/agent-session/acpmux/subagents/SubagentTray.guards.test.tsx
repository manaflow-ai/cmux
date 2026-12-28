import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { TrayItem } from "./runningTray";
import { SubagentTray } from "./SubagentTray";
import { rememberTrayOpen, resetTrayOpenMemory } from "./trayFoldMemory";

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
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent() {
        return false;
      },
    }),
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: () => 1,
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  resetTrayOpenMemory();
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

describe("SubagentTray Escape keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; folds open tray on plain Escape", async () => {
    const items: TrayItem[] = [
      {
        kind: "agent",
        id: "ag-1",
        depth: 0,
        agent: {
          id: "ag-1",
          name: "Worker",
          state: "running",
          startedAt: 1_000,
          calls: 1,
        } as never,
      },
    ];
    rememberTrayOpen("chat-1", true);

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <SubagentTray chat="chat-1" foldHeadLook="line" items={items} working waiting={new Set()} onOpen={() => {}} />,
      );
    });

    const headBtn = container.querySelector<HTMLButtonElement>('button[aria-expanded="true"]');
    expect(headBtn).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      headBtn!.dispatchEvent(prevented);
      headBtn!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      headBtn!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      headBtn!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      headBtn!.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      headBtn!.dispatchEvent(keyEvent("Escape", { altKey: true }));
      headBtn!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(headBtn!.getAttribute("aria-expanded")).toBe("true");

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      headBtn!.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(headBtn!.getAttribute("aria-expanded")).toBe("false");
  });
});
