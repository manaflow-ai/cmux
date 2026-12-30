import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Dialog, DialogTitle } from "./Dialog";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MouseEvent",
  "PointerEvent",
  "KeyboardEvent",
  "FocusEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("Dialog Escape keyboard guards", () => {
  test("ignores IME, Shift+Escape, and defaultPrevented Escape while closing on plain Escape", async () => {
    dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window;
    for (const key of KEYS) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      Element: win.Element,
      MouseEvent: win.MouseEvent,
      PointerEvent: win.MouseEvent,
      KeyboardEvent: win.KeyboardEvent,
      FocusEvent: win.FocusEvent,
      getComputedStyle: win.getComputedStyle.bind(win),
      requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
      cancelAnimationFrame: (id: number) => clearTimeout(id),
      IS_REACT_ACT_ENVIRONMENT: true,
    });

    const closes: number[] = [];
    function Harness() {
      const [open, setOpen] = useState(true);
      return (
        <Dialog
          open={open}
          onOpenChange={(next) => {
            if (!next) closes.push(1);
            setOpen(next);
          }}
        >
          <DialogTitle>Confirm</DialogTitle>
          <input aria-label="Name" />
        </Dialog>
      );
    }

    root = createRoot(win.document.getElementById("root")!);
    await act(async () => {
      root!.render(<Harness />);
    });

    const input = win.document.querySelector<HTMLInputElement>("input")!;
    expect(input).toBeTruthy();
    input.focus();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      input.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      input.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      input.dispatchEvent(keyEvent("Escape", { altKey: true }));
    });
    expect(closes).toEqual([]);
    expect(win.document.querySelector('[role="dialog"]')).toBeTruthy();

    await act(async () => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(closes).toEqual([1]);
  });
});
