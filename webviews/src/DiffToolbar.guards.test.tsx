// l10n-allow-file: test fixture diff paths, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, type ComponentProps } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../test/support/domTeardown";
import { JumpToFilePalette, SourceMenu } from "./DiffToolbar";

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

const label = (key: string) => key;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  win.requestAnimationFrame = (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number;
  win.cancelAnimationFrame = (id: number) => clearTimeout(id);
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const box = { x: 0, y: 0, top: 0, left: 0, right: 400, bottom: 400, width: 400, height: 400 };
  Object.defineProperties(win.HTMLElement.prototype, {
    getBoundingClientRect: { configurable: true, value: () => ({ ...box, toJSON: () => box }) },
    offsetHeight: { configurable: true, get: () => box.height },
    offsetWidth: { configurable: true, get: () => box.width },
    clientHeight: { configurable: true, get: () => box.height },
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    HTMLButtonElement: win.HTMLButtonElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame,
    cancelAnimationFrame: win.cancelAnimationFrame,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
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

describe("DiffToolbar keyboard guards", () => {
  test("JumpToFilePalette ignores IME, modified, and defaultPrevented Enter/Escape/Arrow keys", async () => {
    const jumped: string[] = [];
    const items = [
      { id: "file-a", title: "src/a.ts", patch: "" },
      { id: "file-b", title: "src/b.ts", patch: "" },
    ] as unknown as ComponentProps<typeof JumpToFilePalette>["items"];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<JumpToFilePalette items={items} label={label} onJump={(id) => jumped.push(id)} />);
    });

    const trigger = container.querySelector<HTMLButtonElement>("#jump-to-file-button")!;
    await act(async () => {
      trigger.click();
    });

    const input = document.body.querySelector<HTMLInputElement>("input.jump-palette-input")!;
    expect(input).toBeTruthy();

    for (const key of ["Enter", "Escape", "ArrowDown", "ArrowUp"]) {
      const prevented = keyEvent(key);
      prevented.preventDefault();
      await act(async () => {
        input.dispatchEvent(prevented);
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
          input.dispatchEvent(event);
        });
        expect(event.defaultPrevented).toBe(false);
      }
    }
    expect(jumped).toEqual([]);
    expect(document.body.querySelector("input.jump-palette-input")).toBeTruthy();

    // Plain ArrowDown highlights second item, plain Enter jumps to it.
    await act(async () => {
      input.dispatchEvent(keyEvent("ArrowDown"));
    });
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(jumped).toEqual(["file-b"]);
    expect(document.body.querySelector("input.jump-palette-input")).toBeNull();
  });

  test("SourceMenu ignores modified/IME/prevented ArrowDown on trigger and Escape inside menu", async () => {
    const model: ComponentProps<typeof SourceMenu>["model"] = {
      selected: { id: "working", text: "Working tree", checked: true, target: { kind: "working" } },
      sections: [[{ id: "working", text: "Working tree", checked: true, target: { kind: "working" } }]],
    } as unknown as ComponentProps<typeof SourceMenu>["model"];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<SourceMenu additions={1} deletions={0} label={label} model={model} onSelect={() => {}} />);
    });

    const button = container.querySelector<HTMLButtonElement>(".source-pill-button")!;
    for (const init of [{ shiftKey: true }, { metaKey: true }, { isComposing: true }, { keyCode: 229 }]) {
      const event = keyEvent("ArrowDown", init);
      await act(async () => {
        button.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(document.body.querySelector(".source-menu")).toBeNull();

    // Plain ArrowDown opens the menu.
    await act(async () => {
      button.dispatchEvent(keyEvent("ArrowDown"));
    });
    const menu = document.body.querySelector<HTMLElement>(".source-menu")!;
    expect(menu).toBeTruthy();

    // Modified / IME Escape does not close the menu.
    for (const init of [{ shiftKey: true }, { metaKey: true }, { isComposing: true }, { keyCode: 229 }]) {
      const event = keyEvent("Escape", init);
      await act(async () => {
        menu.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(document.body.querySelector(".source-menu")).toBeTruthy();

    // Plain Escape closes the menu.
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      menu.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(document.body.querySelector(".source-menu")).toBeNull();
  });

  test("SourceMenu committed submenu trigger suppresses native click from modified Enter/Space and opens on plain Enter", async () => {
    const model: ComponentProps<typeof SourceMenu>["model"] = {
      selected: { id: "working", text: "Working tree", checked: true, target: { kind: "working" } },
      sections: [
        [
          { id: "working", text: "Working tree", checked: true, target: { kind: "working" } },
          {
            id: "commits",
            text: "Commits",
            checked: false,
            children: [{ id: "c1", text: "abc123", checked: false, target: { kind: "commit", sha: "abc123" } }],
          },
        ],
      ],
    } as unknown as ComponentProps<typeof SourceMenu>["model"];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<SourceMenu additions={1} deletions={0} label={label} model={model} onSelect={() => {}} />);
    });

    const button = container.querySelector<HTMLButtonElement>(".source-pill-button")!;
    await act(async () => {
      button.click();
    });

    const submenuTrigger = Array.from(document.body.querySelectorAll<HTMLButtonElement>("[role=menuitem]")).find(
      (el) => el.getAttribute("aria-haspopup") === "menu",
    )!;
    expect(submenuTrigger).toBeTruthy();
    expect(submenuTrigger.getAttribute("aria-expanded")).toBe("false");

    // Shift+Enter + browser-synthesized native click must NOT toggle the submenu open.
    await act(async () => {
      const down = keyEvent("Enter", { shiftKey: true });
      submenuTrigger.dispatchEvent(down);
      expect(down.defaultPrevented).toBe(false);
      submenuTrigger.dispatchEvent(
        new window.MouseEvent("click", { bubbles: true, cancelable: true, detail: 0, shiftKey: true }),
      );
      submenuTrigger.dispatchEvent(
        new window.KeyboardEvent("keyup", { key: "Enter", shiftKey: true, bubbles: true, cancelable: true }),
      );
    });
    expect(submenuTrigger.getAttribute("aria-expanded")).toBe("false");

    // Plain Enter opens the submenu cleanly.
    await act(async () => {
      const plainEnter = keyEvent("Enter");
      submenuTrigger.dispatchEvent(plainEnter);
      expect(plainEnter.defaultPrevented).toBe(true);
    });
    expect(submenuTrigger.getAttribute("aria-expanded")).toBe("true");
  });
});
