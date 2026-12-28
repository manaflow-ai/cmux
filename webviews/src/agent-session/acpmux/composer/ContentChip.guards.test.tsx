import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { ContentChip } from "./ContentChip";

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

describe("ContentChip Escape keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Escape; folds open chip on plain Escape", async () => {
    const changes: boolean[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <ContentChip
          host="strip"
          kind="paste"
          opening={{ kind: "panel", collapse: "footer" }}
          icon={<span>P</span>}
          preview="Hello world"
          label={[{ part: "name", text: "1 line" }]}
          accessibleName="Pasted text"
          text="Hello world"
          onOpenChange={(next) => changes.push(next)}
        />,
      );
    });

    const face = container.querySelector<HTMLButtonElement>("button.acpmux-paste-chip__face");
    expect(face).not.toBeNull();
    await act(async () => {
      face!.click();
    });
    expect(changes).toEqual([true]);

    const chip = container.querySelector<HTMLElement>(".acpmux-paste-chip");
    expect(chip?.hasAttribute("data-open")).toBe(true);

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      face!.dispatchEvent(prevented);
      face!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      face!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      face!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      face!.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      face!.dispatchEvent(keyEvent("Escape", { altKey: true }));
      face!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(changes).toEqual([true]);
    expect(chip?.hasAttribute("data-open")).toBe(true);

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      face!.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(changes).toEqual([true, false]);
    expect(chip?.hasAttribute("data-open")).toBe(false);
  });
});
