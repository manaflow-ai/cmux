import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { HeaderQuickTool } from "./headerQuickTools";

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

const TOOLS: readonly HeaderQuickTool[] = [
  { id: "terminal", icon: "terminal", label: "Terminal", run: () => {} },
  { id: "browser", icon: "browser", label: "Browser", run: () => {} },
];

const SHORTCUTS = {};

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

describe("TopRightLayouts MorphControl Escape guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape inside morph set; closes on plain Escape", async () => {
    const { TopRightLayouts } = await import("./TopRightLayouts");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(<TopRightLayouts layout="morph" tools={TOOLS} shortcuts={SHORTCUTS} />);
    });

    const morphRoot = container.querySelector(".acpmux-topright-morph") as HTMLDivElement;
    const trigger = container.querySelector(".acpmux-topright-morph > button") as HTMLButtonElement;
    expect(trigger).toBeTruthy();

    await act(async () => {
      trigger.click();
    });
    expect(morphRoot.getAttribute("data-open")).toBe("true");

    const innerBtn = container.querySelector(".acpmux-topright-morph-set button") as HTMLButtonElement;
    expect(innerBtn).toBeTruthy();

    await act(async () => {
      innerBtn.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      innerBtn.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      innerBtn.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      innerBtn.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      innerBtn.dispatchEvent(keyEvent("Escape", { altKey: true }));
      innerBtn.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      innerBtn.dispatchEvent(prevented);
    });
    expect(morphRoot.getAttribute("data-open")).toBe("true");

    const plain = keyEvent("Escape");
    await act(async () => {
      innerBtn.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(morphRoot.getAttribute("data-open")).toBeNull();
  });
});
