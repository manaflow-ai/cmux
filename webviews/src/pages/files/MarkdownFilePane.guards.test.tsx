import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { ActiveFileState } from "./store";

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

function makeMdFile(): ActiveFileState {
  return {
    path: "README.md",
    name: "README.md",
    text: "# Title\n\n## Section One\n\nBody\n\n## Section Two\n\nMore",
    savedText: "# Title\n\n## Section One\n\nBody\n\n## Section Two\n\nMore",
    hash: "h1",
    navSeq: 1,
    loadSeq: 1,
    size: 64,
    binary: false,
    readOnly: true,
    loading: false,
    saving: false,
    dirty: false,
  };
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
    MutationObserver: win.MutationObserver,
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

describe("MarkdownFilePane keyboard shortcut guards", () => {
  test("ignores Cmd+Shift+S, Cmd+Alt+S, Ctrl+Cmd+S, IME, and defaultPrevented; saves on plain Cmd+S", async () => {
    const { MarkdownFilePane } = await import("./MarkdownFilePane");
    let saves = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <MarkdownFilePane
          file={makeMdFile()}
          reading={{ font: "sans", size: 15, width: "68ch" }}
          onChange={() => {}}
          onSave={() => {
            saves += 1;
          }}
        />,
      );
    });

    await act(async () => {
      const shiftS = keyEvent("S", { metaKey: true, shiftKey: true });
      window.dispatchEvent(shiftS);
      expect(shiftS.defaultPrevented).toBe(false);

      const altS = keyEvent("s", { metaKey: true, altKey: true });
      window.dispatchEvent(altS);
      expect(altS.defaultPrevented).toBe(false);

      const bothS = keyEvent("s", { metaKey: true, ctrlKey: true });
      window.dispatchEvent(bothS);
      expect(bothS.defaultPrevented).toBe(false);

      const imeS = keyEvent("s", { metaKey: true, isComposing: true });
      window.dispatchEvent(imeS);
      expect(imeS.defaultPrevented).toBe(false);

      const prevented = keyEvent("s", { metaKey: true });
      prevented.preventDefault();
      window.dispatchEvent(prevented);
    });
    expect(saves).toBe(0);

    const plainS = keyEvent("s", { metaKey: true });
    await act(async () => {
      window.dispatchEvent(plainS);
    });
    expect(plainS.defaultPrevented).toBe(true);
    expect(saves).toBe(1);
  });
});
