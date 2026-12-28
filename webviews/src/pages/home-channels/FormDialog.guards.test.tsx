import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { FormDialog } from "./FormDialog";
import { PeoplePicker } from "./PeoplePicker";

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
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 0;
    },
    cancelAnimationFrame: () => {},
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

describe("FormDialog Cmd/Ctrl+Enter guards", () => {
  test("ignores IME, defaultPrevented, and extra modifiers on Cmd/Ctrl+Enter; submits on plain Cmd+Enter", async () => {
    let submits = 0;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <FormDialog
          title="Test"
          onClose={() => {}}
          onSubmit={() => {
            submits += 1;
          }}
          actions={<button type="submit">Save</button>}
        >
          <input type="text" aria-label="Name" />
        </FormDialog>,
      );
    });

    const input = document.body.querySelector<HTMLInputElement>("input")!;
    expect(input).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Enter", { metaKey: true });
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { ctrlKey: true, keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, shiftKey: true }));
      input.dispatchEvent(keyEvent("Enter", { ctrlKey: true, altKey: true }));
    });
    expect(submits).toBe(0);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
    });
    expect(submits).toBe(1);
  });

  test("ignores Cmd+Shift+Enter and composing Enter on a focused PeoplePicker checkbox, while allowing plain Enter and Cmd+Enter", async () => {
    let submits = 0;
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <FormDialog
          title="Invite"
          onClose={() => {}}
          onSubmit={() => {
            submits += 1;
          }}
          actions={<button type="submit">Add</button>}
        >
          <PeoplePicker
            people={[{ id: "u1", name: "Alice", kind: "human", chief: false }]}
            picked={["u1"]}
            onPicked={() => {}}
            strings={strings}
          />
        </FormDialog>,
      );
    });

    const checkbox = document.body.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    expect(checkbox).not.toBeNull();
    checkbox.focus();

    await act(async () => {
      checkbox.dispatchEvent(keyEvent("Enter", { metaKey: true, shiftKey: true }));
      checkbox.dispatchEvent(keyEvent("Enter", { metaKey: true, isComposing: true }));
      checkbox.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      checkbox.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      checkbox.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(submits).toBe(0);

    // Plain Enter on checkbox submits once via PeoplePicker
    await act(async () => {
      checkbox.dispatchEvent(keyEvent("Enter"));
    });
    expect(submits).toBe(1);

    // Clean Cmd+Enter submits once via FormDialog without double-submitting via PeoplePicker
    await act(async () => {
      checkbox.dispatchEvent(keyEvent("Enter", { metaKey: true }));
    });
    expect(submits).toBe(2);
  });
});
