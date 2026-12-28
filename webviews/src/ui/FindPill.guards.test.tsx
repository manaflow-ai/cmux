// l10n-allow-file: test fixture labels, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import { FindPill } from "./FindPill";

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

const labels = {
  placeholder: "Find",
  previous: "Previous",
  next: "Next",
  close: "Close",
};

test("FindPill ignores invalid modifier chords on Enter/Cmd-G/Escape and stops propagation when handled", async () => {
  let next = 0;
  let prev = 0;
  let closed = 0;
  let replaced = 0;
  let replacedAll = 0;
  let bubbled = 0;

  await act(async () =>
    root!.render(
      <div
        role="presentation"
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <FindPill
          query="foo"
          onQueryChange={() => {}}
          status="1 of 3"
          noMatches={false}
          canStep
          onNext={() => {
            next += 1;
          }}
          onPrevious={() => {
            prev += 1;
          }}
          onClose={() => {
            closed += 1;
          }}
          labels={labels}
          icon={() => null}
          replace={{
            open: true,
            value: "bar",
            onChange: () => {},
            onReplace: () => {
              replaced += 1;
            },
            onReplaceAll: () => {
              replacedAll += 1;
            },
            labels: { field: "Replace", replace: "Replace", replaceAll: "All", toggle: "Toggle replace" },
          }}
        />
      </div>,
    ),
  );

  const inputs = container.querySelectorAll<HTMLInputElement>("input.find-pill__field");
  const findInput = inputs[0]!;
  const replaceInput = inputs[1]!;

  // Modified Enter (Cmd/Ctrl/Alt) and Ctrl+Cmd+G / Opt+Cmd+G must be ignored in search input.
  for (const init of [
    { key: "Enter", metaKey: true },
    { key: "Enter", ctrlKey: true },
    { key: "Enter", altKey: true },
    { key: "g", metaKey: true, ctrlKey: true },
    { key: "g", metaKey: true, altKey: true },
  ]) {
    const event = new dom!.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
    await act(async () => {
      findInput.dispatchEvent(event);
    });
    expect(event.defaultPrevented).toBe(false);
  }
  expect(next).toBe(0);
  expect(prev).toBe(0);

  // Modified Escape chords must not close FindPill from input, replace input, or root buttons.
  const closeBtn = container.querySelector<HTMLButtonElement>('button[aria-label="Close"]')!;
  for (const target of [findInput, replaceInput, closeBtn]) {
    for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
      const event = new dom!.window.KeyboardEvent("keydown", {
        key: "Escape",
        bubbles: true,
        cancelable: true,
        ...mod,
      });
      await act(async () => {
        target.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
  }
  expect(closed).toBe(0);

  // Ctrl+Enter / Shift+Enter in replace input must not trigger replace.
  for (const mod of [{ ctrlKey: true }, { shiftKey: true }, { metaKey: true, shiftKey: true }] as const) {
    const event = new dom!.window.KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
      ...mod,
    });
    await act(async () => {
      replaceInput.dispatchEvent(event);
    });
    expect(event.defaultPrevented).toBe(false);
  }
  expect(replaced).toBe(0);
  expect(replacedAll).toBe(0);

  // Handled Enter, Shift+Enter, Cmd+G, Replace Enter, Cmd+Enter, and Escape all stop propagation.
  bubbled = 0;
  for (const [target, init] of [
    [findInput, { key: "Enter" }],
    [findInput, { key: "Enter", shiftKey: true }],
    [findInput, { key: "g", metaKey: true }],
    [replaceInput, { key: "Enter" }],
    [replaceInput, { key: "Enter", metaKey: true }],
    [findInput, { key: "Escape" }],
    [closeBtn, { key: "Escape" }],
  ] as const) {
    const event = new dom!.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
    await act(async () => {
      target.dispatchEvent(event);
    });
    expect(event.defaultPrevented).toBe(true);
  }
  expect(next).toBe(2);
  expect(prev).toBe(1);
  expect(replaced).toBe(1);
  expect(replacedAll).toBe(1);
  expect(closed).toBe(2);
  expect(bubbled).toBe(0);

  // Non-primary pointerdown does not leave pressActive set.
  const rightPress = new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 2 });
  await act(async () => {
    closeBtn.dispatchEvent(rightPress);
  });
  expect(closeBtn.dataset.pressActive).toBeUndefined();
});
