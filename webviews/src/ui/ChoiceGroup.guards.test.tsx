// l10n-allow-file: test fixture radio labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { ChoiceGroup } from "./ChoiceGroup";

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
    HTMLInputElement: win.HTMLInputElement,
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

describe("ChoiceGroup keyboard guards", () => {
  test("ignores defaultPrevented, IME, and Shift/modified Enter & Escape; handles plain keys", async () => {
    let submits = 0;
    let cancels = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <ChoiceGroup
          label="Choices"
          onSubmit={() => {
            submits += 1;
          }}
          onCancel={() => {
            cancels += 1;
          }}
        >
          <input type="radio" name="choice" value="a" aria-label="Option A" defaultChecked />
        </ChoiceGroup>,
      );
    });

    const radio = container.querySelector<HTMLInputElement>("input[type=radio]")!;
    expect(radio).toBeTruthy();

    for (const key of ["Enter", "Escape"]) {
      const prevented = keyEvent(key);
      prevented.preventDefault();
      await act(async () => {
        radio.dispatchEvent(prevented);
      });

      for (const init of [
        { isComposing: true },
        { keyCode: 229 },
        { shiftKey: true },
        { metaKey: true },
        { ctrlKey: true },
        { altKey: true },
      ]) {
        const event = keyEvent(key, init);
        await act(async () => {
          radio.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(submits).toBe(0);
    expect(cancels).toBe(0);

    const enter = keyEvent("Enter");
    await act(async () => {
      radio.dispatchEvent(enter);
    });
    expect(enter.defaultPrevented).toBe(true);
    expect(submits).toBe(1);

    const esc = keyEvent("Escape");
    await act(async () => {
      radio.dispatchEvent(esc);
    });
    expect(esc.defaultPrevented).toBe(true);
    expect(cancels).toBe(1);
  });
});
