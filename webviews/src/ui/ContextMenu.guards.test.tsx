// l10n-allow-file: test fixture context menu items, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { ContextMenu, type ContextMenuItem } from "./ContextMenu";
import { installNativeMenu } from "./nativeMenu";
import { UiProvider } from "./UiProvider";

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
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  installNativeMenu(null);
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

describe("ContextMenu keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified navigation/select/close keys; handles plain keys", async () => {
    const picked: string[] = [];
    const items: ContextMenuItem[] = [
      { id: "a", label: "First", onSelect: () => picked.push("a") },
      { id: "b", label: "Second", onSelect: () => picked.push("b") },
    ];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <ContextMenu items={items}>
            <button type="button" className="target">
              Right click me
            </button>
          </ContextMenu>
        </UiProvider>,
      );
    });

    const target = container.querySelector<HTMLElement>(".target")!;
    await act(async () => {
      target.dispatchEvent(
        new window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
      );
    });

    const menu = document.querySelector<HTMLElement>("[role=menu]")!;
    expect(menu).toBeTruthy();

    for (const key of ["ArrowDown", "ArrowUp", "Home", "End", "Enter", " ", "Escape"]) {
      const prevented = keyEvent(key);
      prevented.preventDefault();
      await act(async () => {
        menu.dispatchEvent(prevented);
      });
      for (const init of [
        { isComposing: true },
        { keyCode: 229 },
        { metaKey: true },
        { ctrlKey: true },
        { altKey: true },
        { shiftKey: true },
      ]) {
        const event = keyEvent(key, init);
        await act(async () => {
          menu.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(picked).toEqual([]);
    expect(document.querySelector("[role=menu]")).toBeTruthy();

    // Plain ArrowDown moves to Second, plain Enter selects it and closes the menu.
    await act(async () => {
      menu.dispatchEvent(keyEvent("ArrowDown"));
    });
    await act(async () => {
      menu.dispatchEvent(keyEvent("Enter"));
    });
    expect(picked).toEqual(["b"]);
    expect(document.querySelector("[role=menu]")).toBeNull();
  });

  test("suppresses synthesized button clicks on focused menuitem after rejected Enter/Space", async () => {
    const picked: string[] = [];
    const items: ContextMenuItem[] = [
      { id: "a", label: "First", onSelect: () => picked.push("a") },
      { id: "b", label: "Second", onSelect: () => picked.push("b") },
    ];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <ContextMenu items={items}>
            <button type="button" className="target">
              Right click me
            </button>
          </ContextMenu>
        </UiProvider>,
      );
    });

    const target = container.querySelector<HTMLElement>(".target")!;
    await act(async () => {
      target.dispatchEvent(
        new window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 10, clientY: 10 }),
      );
    });

    const menuitem = document.querySelector<HTMLButtonElement>('[role="menuitem"]')!;
    expect(menuitem).toBeTruthy();
    menuitem.focus();

    for (const [key, init] of [
      ["Enter", { shiftKey: true }],
      ["Enter", { metaKey: true }],
      ["Enter", { ctrlKey: true }],
      ["Enter", { altKey: true }],
      ["Enter", { isComposing: true }],
      ["Enter", { keyCode: 229 }],
      [" ", { shiftKey: true }],
      [" ", { metaKey: true }],
      [" ", { ctrlKey: true }],
      [" ", { altKey: true }],
      [" ", { isComposing: true }],
      [" ", { keyCode: 229 }],
    ] as const) {
      await act(async () => {
        menuitem.dispatchEvent(keyEvent(key, init));
        if (key === " ") {
          menuitem.dispatchEvent(new window.KeyboardEvent("keyup", { key, bubbles: true, cancelable: true, ...init }));
        }
        menuitem.dispatchEvent(
          new window.MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 0,
            shiftKey: "shiftKey" in init ? init.shiftKey : false,
            metaKey: "metaKey" in init ? init.metaKey : false,
            ctrlKey: "ctrlKey" in init ? init.ctrlKey : false,
            altKey: "altKey" in init ? init.altKey : false,
          }),
        );
        if (key === "Enter") {
          menuitem.dispatchEvent(new window.KeyboardEvent("keyup", { key, bubbles: true, cancelable: true, ...init }));
        }
      });
    }

    expect(picked).toEqual([]);
    expect(document.querySelector("[role=menu]")).toBeTruthy();

    // Unmodified assistive-technology click (detail === 0 without prior rejected keydown) still activates.
    await act(async () => {
      menuitem.dispatchEvent(new window.MouseEvent("click", { bubbles: true, cancelable: true, detail: 0 }));
    });
    expect(picked).toEqual(["a"]);
    expect(document.querySelector("[role=menu]")).toBeNull();
  });
});
