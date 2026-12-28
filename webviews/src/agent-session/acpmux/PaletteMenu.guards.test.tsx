// l10n-allow-file: test fixture labels, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PaletteMenu } from "./PaletteMenu";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.querySelector("main")!;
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

test("PaletteMenu trigger ignores modified and IME Arrow keys while plain Arrow opens", async () => {
  await act(async () =>
    root!.render(
      <PaletteMenu label="Add" button="+" sections={[{ title: "Tools", choices: [{ id: "tool", name: "Tool" }] }]} />,
    ),
  );
  const trigger = container.querySelector<HTMLButtonElement>(".acpmux-picker-button")!;
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
    for (const key of ["ArrowDown", "ArrowUp"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void trigger.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  const composing = new dom!.window.KeyboardEvent("keydown", {
    key: "ArrowDown",
    bubbles: true,
    cancelable: true,
    isComposing: true,
  });
  Object.defineProperty(composing, "keyCode", { value: 229 });
  await act(async () => void trigger.dispatchEvent(composing));
  expect(trigger.getAttribute("aria-expanded")).toBe("false");

  await act(
    async () =>
      void trigger.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true })),
  );
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
});

test("PaletteMenu ignores modified keys in search and listbox, keeps Shift+Tab close, and stops Enter propagation", async () => {
  const picked: string[] = [];
  let bubbled = 0;
  await act(async () =>
    root!.render(
      <div
        role="presentation"
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <PaletteMenu
          label="Add"
          button="+"
          sections={[
            {
              title: "Tools",
              choices: [
                { id: "first", name: "First" },
                { id: "second", name: "Second" },
              ],
              onPick: (id) => {
                picked.push(id);
                return "keep";
              },
            },
          ]}
        />
      </div>,
    ),
  );
  const trigger = container.querySelector<HTMLButtonElement>(".acpmux-picker-button")!;
  await act(async () => trigger.click());
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  const list = container.querySelector<HTMLElement>("[role=listbox]")!;
  const initialActive = input.getAttribute("aria-activedescendant");

  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
    for (const key of ["Escape", "ArrowDown", "ArrowUp", "Enter"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
    for (const key of ["Home", "End"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void list.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }] as const) {
    const event = new dom!.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true, ...mod });
    await act(async () => void input.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
  }
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
  expect(input.getAttribute("aria-activedescendant")).toBe(initialActive);
  expect(picked).toEqual([]);

  // Plain Enter dispatches the active row and does not bubble to parent listeners.
  bubbled = 0;
  const enter = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
  await act(async () => void input.dispatchEvent(enter));
  expect(enter.defaultPrevented).toBe(true);
  expect(picked).toEqual(["first"]);
  expect(bubbled).toBe(0);

  // Shift+Tab still closes the menu as focus leaves.
  await act(
    async () =>
      void input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Tab", shiftKey: true, bubbles: true })),
  );
  expect(trigger.getAttribute("aria-expanded")).toBe("false");
});

test("PaletteMenu trigger ignores already-prevented ArrowDown/ArrowUp", async () => {
  await act(async () =>
    root!.render(
      <PaletteMenu label="Insert" button="+" sections={[{ title: "Tools", choices: [{ id: "a", name: "Alpha" }] }]} />,
    ),
  );
  const trigger = container.querySelector<HTMLButtonElement>("button.acpmux-picker-button")!;
  for (const key of ["ArrowDown", "ArrowUp"]) {
    const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    event.preventDefault();
    await act(async () => void trigger.dispatchEvent(event));
  }
  expect(container.querySelector(".acpmux-palette-menu")).toBeNull();
});
