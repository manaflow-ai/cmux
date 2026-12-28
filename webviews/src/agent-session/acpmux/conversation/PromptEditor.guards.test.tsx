// l10n-allow-file: test fixture prompt text, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { PromptEditor } from "./UserBubble";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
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

test("PromptEditor deduplicates same-tick sends, recovers from sync throws/rejections, and guards modified keys", async () => {
  const sent: string[] = [];
  let resolveFirst!: () => void;
  let cancels = 0;
  let bubbled = 0;
  const onSend = (text: string) => {
    sent.push(text);
    if (sent.length === 1) {
      return new Promise<void>((resolve) => {
        resolveFirst = resolve;
      });
    }
    if (sent.length === 2) throw new Error("bridge offline");
    return Promise.reject(new Error("rejected"));
  };

  await act(async () =>
    root!.render(
      <div
        role="presentation"
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <PromptEditor
          initial="Fix the flaky test"
          canSend
          onCancel={() => {
            cancels += 1;
          }}
          onSend={onSend}
        />
      </div>,
    ),
  );

  const textarea = container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendBtn = container.querySelector<HTMLButtonElement>(".cv-user__edit-button--send")!;

  // Modified Escape and Enter chords must pass through untouched.
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }] as const) {
    for (const key of ["Escape", "Enter"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => {
        textarea.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
  }
  const shiftEsc = new dom!.window.KeyboardEvent("keydown", {
    key: "Escape",
    shiftKey: true,
    bubbles: true,
    cancelable: true,
  });
  await act(async () => {
    textarea.dispatchEvent(shiftEsc);
  });
  expect(shiftEsc.defaultPrevented).toBe(false);
  expect(cancels).toBe(0);
  expect(sent).toEqual([]);

  // Same-tick double Enter sends only once and stops propagation.
  bubbled = 0;
  await act(async () => {
    textarea.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    textarea.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(sent).toEqual(["Fix the flaky test"]);
  expect(sendBtn.disabled).toBe(true);
  expect(bubbled).toBe(0);

  await act(async () => {
    resolveFirst();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(sendBtn.disabled).toBe(false);

  // Sync throw and rejection both unlock Send instead of stranding disabled.
  await act(async () => {
    sendBtn.click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(sendBtn.disabled).toBe(false);

  await act(async () => {
    sendBtn.click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(sendBtn.disabled).toBe(false);
  expect(sent.length).toBe(3);

  // Plain Escape cancels and stops propagation.
  bubbled = 0;
  const plainEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => {
    textarea.dispatchEvent(plainEsc);
  });
  expect(plainEsc.defaultPrevented).toBe(true);
  expect(cancels).toBe(1);
  expect(bubbled).toBe(0);
});
