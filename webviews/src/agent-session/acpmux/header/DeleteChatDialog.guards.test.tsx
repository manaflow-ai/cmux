// l10n-allow-file: test fixture dialog text, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { DeleteChatDialog } from "./DeleteChatDialog";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("DeleteChatDialog ignores IME and modified Enter chords and stops propagation on plain Enter", async () => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);

  let confirmed = 0;
  let bubbled = 0;
  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <div
        role="presentation"
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <DeleteChatDialog
          open
          onOpenChange={() => undefined}
          onDismiss={() => undefined}
          onConfirm={() => {
            confirmed += 1;
          }}
          title="Delete"
          body="Delete this chat?"
          closeLabel="Close"
        />
      </div>,
    );
  });

  const heading = dom.window.document.querySelector(".acpmux-delete-dialog h2")!;

  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
    const event = new dom.window.KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
      ...mod,
    });
    await act(async () => {
      heading.dispatchEvent(event);
    });
    expect(event.defaultPrevented).toBe(false);
  }
  const composing = new dom.window.KeyboardEvent("keydown", {
    key: "Enter",
    bubbles: true,
    cancelable: true,
    isComposing: true,
  });
  Object.defineProperty(composing, "keyCode", { value: 229 });
  await act(async () => {
    heading.dispatchEvent(composing);
  });
  expect(confirmed).toBe(0);

  bubbled = 0;
  const plain = new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
  await act(async () => {
    heading.dispatchEvent(plain);
  });
  expect(plain.defaultPrevented).toBe(true);
  expect(confirmed).toBe(1);
  expect(bubbled).toBe(0);
});
