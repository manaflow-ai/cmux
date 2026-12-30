import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { GridWidgetFrame } from "./WidgetEditing";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let nextFrameId = 1;
const pendingFrames = new Map<number, FrameRequestCallback>();

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function flushFrames() {
  const callbacks = Array.from(pendingFrames.entries());
  pendingFrames.clear();
  for (const [, cb] of callbacks) {
    cb(16);
  }
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrameId++;
    pendingFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    pendingFrames.delete(id);
  };
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  pendingFrames.clear();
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

describe("GridWidgetFrame keyboard guards and focus rAF cleanup", () => {
  test("ignores IME, defaultPrevented, and unexpected modifiers; cancels stale focus rAF on unmount", async () => {
    let removed = 0;
    const moves: Array<[string, string[]]> = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <GridWidgetFrame
          id="w1"
          label="Clock"
          order={["w1", "w2"]}
          size="small"
          sizes={["small", "medium"]}
          look="chips"
          onRemove={() => {
            removed += 1;
          }}
          onMove={(instance, next) => {
            moves.push([instance, next]);
          }}
          onResize={() => {}}
        >
          <span>Clock body</span>
        </GridWidgetFrame>,
      );
    });

    const frame = container.querySelector<HTMLDivElement>(".nt-widget-frame");
    expect(frame).not.toBeNull();

    await act(async () => {
      for (const key of ["Delete", "Backspace"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        frame!.dispatchEvent(prevented);
        frame!.dispatchEvent(keyEvent(key, { isComposing: true }));
        frame!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        frame!.dispatchEvent(keyEvent(key, { metaKey: true }));
        frame!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        frame!.dispatchEvent(keyEvent(key, { altKey: true }));
        frame!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
      const preventedMove = keyEvent("ArrowRight", { altKey: true });
      preventedMove.preventDefault();
      frame!.dispatchEvent(preventedMove);
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true, isComposing: true }));
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true, keyCode: 229 }));
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true, metaKey: true }));
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true, ctrlKey: true }));
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true, shiftKey: true }));
    });
    expect(removed).toBe(0);
    expect(moves).toEqual([]);
    expect(pendingFrames.size).toBe(0);

    await act(async () => {
      frame!.dispatchEvent(keyEvent("Delete"));
      frame!.dispatchEvent(keyEvent("Backspace"));
    });
    expect(removed).toBe(2);

    // No-op move at boundary (w1 is already first) schedules no focus frame.
    await act(async () => {
      frame!.dispatchEvent(keyEvent("ArrowLeft", { altKey: true }));
    });
    expect(moves).toEqual([]);
    expect(pendingFrames.size).toBe(0);

    // Valid Option+ArrowRight moves and schedules one focus frame; repeat cancels previous frame.
    await act(async () => {
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true }));
      frame!.dispatchEvent(keyEvent("ArrowRight", { altKey: true }));
    });
    expect(moves).toEqual([
      ["w1", ["w2", "w1"]],
      ["w1", ["w2", "w1"]],
    ]);
    expect(pendingFrames.size).toBe(1);

    // Unmounting before the rAF fires cancels the pending focus frame.
    await act(async () => {
      root?.unmount();
    });
    root = null;
    expect(pendingFrames.size).toBe(0);
    flushFrames();
  });
});
