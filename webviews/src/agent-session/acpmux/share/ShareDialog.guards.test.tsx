import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { ShareView } from "./shareState";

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

const VIEW: ShareView = {
  general: "restricted",
  inviteUrl: null,
  people: [],
  requests: [],
} as unknown as ShareView;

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

describe("ShareDialogBody IME Enter guard", () => {
  test("prevents Enter keydown during IME composition (isComposing / keyCode 229) from submitting the invite form", async () => {
    const { ShareDialogBody } = await import("./ShareDialog");
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <ShareDialogBody
          chat="Design review"
          view={VIEW}
          onInvite={() => {}}
          onRole={() => {}}
          onRemove={() => {}}
          onApprove={() => {}}
          onDecline={() => {}}
          onGeneral={() => {}}
          onCopy={() => {}}
          onDone={() => {}}
        />,
      );
    });

    const input = container.querySelector("input.share-dialog__field") as HTMLInputElement;
    expect(input).toBeTruthy();

    const composingEnter = keyEvent("Enter", { isComposing: true });
    const webkitImeEnter = keyEvent("Enter", { keyCode: 229 });
    const plainEnter = keyEvent("Enter");

    await act(async () => {
      input.dispatchEvent(composingEnter);
      input.dispatchEvent(webkitImeEnter);
      input.dispatchEvent(plainEnter);
    });

    expect(composingEnter.defaultPrevented).toBe(true);
    expect(webkitImeEnter.defaultPrevented).toBe(true);
    expect(plainEnter.defaultPrevented).toBe(false);
  });
});
