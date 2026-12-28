import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { CommentComposer } from "./CommentComposer";
import { resolveCommentLabels } from "./labels";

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
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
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

describe("CommentComposer Cmd/Ctrl+Enter guards", () => {
  test("ignores IME, defaultPrevented, and extra-modified Enter; submits on plain Cmd/Ctrl+Enter", async () => {
    const savedMessages: string[] = [];
    const labels = resolveCommentLabels(undefined);
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <CommentComposer
          initialMessage="Ship it"
          labels={labels}
          onCancel={() => {}}
          onSave={(message) => savedMessages.push(message)}
        />,
      );
    });

    const textarea = container.querySelector("textarea");
    expect(textarea).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Enter", { metaKey: true });
      prevented.preventDefault();
      textarea!.dispatchEvent(prevented);
      textarea!.dispatchEvent(keyEvent("Enter", { metaKey: true, isComposing: true }));
      textarea!.dispatchEvent(keyEvent("Enter", { metaKey: true, keyCode: 229 }));
      textarea!.dispatchEvent(keyEvent("Enter", { metaKey: true, altKey: true }));
      textarea!.dispatchEvent(keyEvent("Enter", { metaKey: true, shiftKey: true }));
      textarea!.dispatchEvent(keyEvent("Enter", { ctrlKey: true, altKey: true }));
      textarea!.dispatchEvent(keyEvent("Enter", { ctrlKey: true, shiftKey: true }));
    });
    expect(savedMessages).toEqual([]);

    const cmdEnter = keyEvent("Enter", { metaKey: true });
    await act(async () => {
      textarea!.dispatchEvent(cmdEnter);
    });
    expect(cmdEnter.defaultPrevented).toBe(true);
    expect(savedMessages).toEqual(["Ship it"]);

    const ctrlEnter = keyEvent("Enter", { ctrlKey: true });
    await act(async () => {
      textarea!.dispatchEvent(ctrlEnter);
    });
    expect(ctrlEnter.defaultPrevented).toBe(true);
    expect(savedMessages).toEqual(["Ship it", "Ship it"]);
  });
});
