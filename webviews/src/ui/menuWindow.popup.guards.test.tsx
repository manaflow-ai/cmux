import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import { Menu, MenuButton, MenuItem, MenuPopup } from "./Menu";
import { MenuWindow, ROW_ATTRIBUTE } from "./menuWindow";
import { UiProvider } from "./UiProvider";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit = {}) {
  return new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  win.HTMLElement.prototype.scrollIntoView = () => {};
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    HTMLButtonElement: win.HTMLButtonElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("MenuPopup with MenuWindow Shift navigation guards", () => {
  test("Shift+Arrow/Home/End leaves focus unchanged; plain navigation and Shift+letter typeahead move focus", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    const labels = ["Alpha", "Beta", "Gamma"];
    const menu = new MenuWindow();
    menu.update([labels.length], (row) => labels[row] ?? "", 0);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <Menu open onOpenChange={() => {}}>
            <MenuButton label="Modes">Modes</MenuButton>
            <MenuPopup onKeyDown={(event) => void menu.keyDown(event)}>
              {labels.map((label, index) => (
                <div key={label} data-menu-row={index}>
                  <MenuItem onSelect={() => {}}>{label}</MenuItem>
                </div>
              ))}
            </MenuPopup>
          </Menu>
        </UiProvider>,
      );
    });

    const rows = [...document.querySelectorAll<HTMLElement>(`[${ROW_ATTRIBUTE}]`)];
    expect(rows).toHaveLength(3);
    const items = rows.map((row) => row.firstElementChild as HTMLElement);
    items[0]!.focus();
    expect(document.activeElement).toBe(items[0]);

    for (const key of ["ArrowDown", "ArrowUp", "Home", "End"]) {
      const event = keyEvent(key, { shiftKey: true });
      await act(async () => {
        items[0]!.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
      expect(document.activeElement).toBe(items[0]);
    }

    // Plain ArrowDown moves focus to row 1 ("Beta").
    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      items[0]!.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(document.activeElement).toBe(items[1]);

    // Shift+G typeahead moves focus to row 2 ("Gamma").
    const upperG = keyEvent("G", { shiftKey: true });
    await act(async () => {
      items[1]!.dispatchEvent(upperG);
    });
    expect(upperG.defaultPrevented).toBe(true);
    expect(document.activeElement).toBe(items[2]);

    menu.reset();
  });
});
