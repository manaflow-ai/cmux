import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";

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

describe("NextStepCard keyboard & share guards", () => {
  test("ignores IME (isComposing / keyCode 229) and defaultPrevented digit keys; activates on plain digit", async () => {
    const { NextStepCard } = await import("./NextStepCard");
    const answered: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <NextStepCard
          ask={{
            tag: "",
            question: "Pick a step",
            rest: "",
            options: [{ label: "Ship it" }, { label: "Wait" }],
          }}
          onAnswer={(label) => {
            answered.push(label);
            return Promise.resolve();
          }}
        />,
      );
    });

    const card = container.querySelector("fieldset.acpmux-next-step") as HTMLFieldSetElement;
    expect(card).toBeTruthy();

    await act(async () => {
      card.dispatchEvent(keyEvent("1", { isComposing: true }));
      card.dispatchEvent(keyEvent("1", { keyCode: 229 }));
      card.dispatchEvent(keyEvent("1", { metaKey: true }));
      card.dispatchEvent(keyEvent("1", { shiftKey: true }));
      const prevented = keyEvent("1");
      prevented.preventDefault();
      card.dispatchEvent(prevented);
    });
    expect(answered).toEqual([]);

    await act(async () => {
      card.dispatchEvent(keyEvent("1"));
    });
    expect(answered).toEqual(["> Pick a step\n\nShip it"]);
  });
});
