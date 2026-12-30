import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { ModelPickerProps } from "./modelPickerLayout";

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

const BASE_PROPS: ModelPickerProps = {
  catalog: [
    {
      id: "claude",
      name: "Claude Code",
      pickable: true,
      models: [{ id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high"] }],
    },
  ],
  harness: "claude",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
  efforts: [],
  recents: [],
  quick: {},
  onLand: () => undefined,
  onEffort: () => undefined,
  onHarness: () => undefined,
  onCombo: () => undefined,
  onSetUpPick: () => undefined,
};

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
    MutationObserver: win.MutationObserver,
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

describe("ModelPicker Cmd+Ctrl+M shortcut guards", () => {
  test("ignores Cmd+Ctrl+Shift+M, IME, and defaultPrevented; handles plain Cmd+Ctrl+M", async () => {
    const { ModelPicker } = await import("./ModelPicker");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(<ModelPicker {...BASE_PROPS} />);
    });

    await act(async () => {
      const shiftM = keyEvent("M", { metaKey: true, ctrlKey: true, shiftKey: true });
      window.dispatchEvent(shiftM);
      expect(shiftM.defaultPrevented).toBe(false);

      const imeM = keyEvent("m", { metaKey: true, ctrlKey: true, isComposing: true });
      window.dispatchEvent(imeM);
      expect(imeM.defaultPrevented).toBe(false);

      const webkitM = keyEvent("m", { metaKey: true, ctrlKey: true, keyCode: 229 });
      window.dispatchEvent(webkitM);
      expect(webkitM.defaultPrevented).toBe(false);

      const prevented = keyEvent("m", { metaKey: true, ctrlKey: true });
      prevented.preventDefault();
      window.dispatchEvent(prevented);
    });

    const plainM = keyEvent("m", { metaKey: true, ctrlKey: true });
    await act(async () => {
      window.dispatchEvent(plainM);
    });
    expect(plainM.defaultPrevented).toBe(true);
  });
});
