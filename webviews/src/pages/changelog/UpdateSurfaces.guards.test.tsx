import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import type { UpdateHighlights } from "./updateHighlights";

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

const STRINGS: Strings = {
  language: "en",
  t: (key: string) => key,
  format: (key: string) => key,
} as unknown as Strings;

const DATA: UpdateHighlights = {
  version: "1.2.3",
  fromVersion: "1.2.2",
  items: [{ id: "1", title: "Faster webviews", summary: "Cleaner keyboard guards", category: "added" }],
} as unknown as UpdateHighlights;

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
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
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

describe("UpdateReadyHighlights scroll key guards", () => {
  test("ignores IME and modified scroll keys on body; scrolls on plain ArrowDown", async () => {
    const { UpdateReadyHighlights } = await import("./UpdateSurfaces");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(<UpdateReadyHighlights data={DATA} strings={STRINGS} actions={{ openChangelog: () => {} }} />);
    });

    const list = container.querySelector(".wn-pop-scroll, .wn-pop-brief") as HTMLElement;
    expect(list).toBeTruthy();
    list.scrollTop = 0;

    await act(async () => {
      const cmdDown = keyEvent("ArrowDown", { metaKey: true });
      document.body.dispatchEvent(cmdDown);
      expect(cmdDown.defaultPrevented).toBe(false);

      const ctrlDown = keyEvent("ArrowDown", { ctrlKey: true });
      document.body.dispatchEvent(ctrlDown);
      expect(ctrlDown.defaultPrevented).toBe(false);

      const shiftSpace = keyEvent(" ", { shiftKey: true });
      document.body.dispatchEvent(shiftSpace);
      expect(shiftSpace.defaultPrevented).toBe(false);

      const imeDown = keyEvent("ArrowDown", { isComposing: true });
      document.body.dispatchEvent(imeDown);
      expect(imeDown.defaultPrevented).toBe(false);

      const webkitIme = keyEvent("ArrowDown", { keyCode: 229 });
      document.body.dispatchEvent(webkitIme);
      expect(webkitIme.defaultPrevented).toBe(false);
    });
    expect(list.scrollTop).toBe(0);

    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      document.body.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(list.scrollTop).toBeGreaterThan(0);
  });
});
