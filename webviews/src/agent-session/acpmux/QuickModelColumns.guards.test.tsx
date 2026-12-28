import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import type { QuickFamily } from "./quickModelMenuModel";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let QuickModelColumns: typeof import("./QuickModelColumns").QuickModelColumns;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  const caf = (id: number) => clearTimeout(id);
  win.requestAnimationFrame = raf;
  win.cancelAnimationFrame = caf;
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
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
  ({ QuickModelColumns } = await import("./QuickModelColumns"));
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

describe("QuickModelColumns keyboard guards", () => {
  test("trigger ArrowDown and update-action ArrowUp ignore IME, defaultPrevented, and modified chords", async () => {
    const families: QuickFamily[] = [
      {
        id: "claude",
        name: "Claude",
        mark: "claude",
        accountFamily: "claude",
        models: [{ id: "claude-opus", name: "Opus", family: "claude", efforts: [] }],
        more: [],
      },
    ];
    let isOpen = false;
    function Harness() {
      const [open, setOpen] = useState(false);
      const trigger = useRef<HTMLButtonElement | null>(null);
      isOpen = open;
      return (
        <UiProvider container={container!}>
          <QuickModelColumns
            open={open}
            onOpenChange={setOpen}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={{
              models: [],
              current: "claude-opus",
              onModel() {},
              families: {
                list: families,
                current: "claude",
                onPick() {},
                onLaunch: () => true,
                stars: { has: () => false, toggle() {} },
              },
              update: { text: "Update available", run() {} },
            }}
            onMore={() => {}}
          >
            Opus
          </QuickModelColumns>
        </UiProvider>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    const triggerBtn = container.querySelector<HTMLButtonElement>('[data-menu="model"]');
    expect(triggerBtn).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      triggerBtn!.dispatchEvent(prevented);
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { metaKey: true }));
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { ctrlKey: true }));
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { altKey: true }));
      triggerBtn!.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
    });
    expect(isOpen).toBe(false);

    // Plain ArrowDown opens the model popover.
    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      triggerBtn!.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(isOpen).toBe(true);

    // Update-action ArrowUp ignores guarded keys and moves focus on plain ArrowUp.
    const updateBtn = document.querySelector<HTMLButtonElement>(".acpmux-cols-update-action");
    expect(updateBtn).not.toBeNull();
    updateBtn!.focus();
    await act(async () => {
      const preventedUp = keyEvent("ArrowUp");
      preventedUp.preventDefault();
      updateBtn!.dispatchEvent(preventedUp);
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { isComposing: true }));
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { keyCode: 229 }));
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { metaKey: true }));
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { ctrlKey: true }));
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { altKey: true }));
      updateBtn!.dispatchEvent(keyEvent("ArrowUp", { shiftKey: true }));
    });
    expect(document.activeElement).toBe(updateBtn);

    const plainUp = keyEvent("ArrowUp");
    await act(async () => {
      updateBtn!.dispatchEvent(plainUp);
    });
    expect(plainUp.defaultPrevented).toBe(true);
  });

  test("grouped updates footer buttons ignore IME, defaultPrevented, and modified ArrowUp", async () => {
    const families: QuickFamily[] = [
      {
        id: "claude",
        name: "Claude",
        mark: "claude",
        accountFamily: "claude",
        models: [{ id: "claude-opus", name: "Opus", family: "claude", efforts: [] }],
        more: [],
      },
    ];
    function Harness() {
      const [open, setOpen] = useState(true);
      const trigger = useRef<HTMLButtonElement | null>(null);
      return (
        <UiProvider container={container!}>
          <QuickModelColumns
            open={open}
            onOpenChange={setOpen}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={{
              models: [],
              current: "claude-opus",
              onModel() {},
              families: {
                list: families,
                current: "claude",
                onPick() {},
                onLaunch: () => true,
                stars: { has: () => false, toggle() {} },
              },
              updates: {
                rows: [
                  { harness: "claude", agent: "Claude", version: "1.0.0", latest: "1.1.0", own: true, update() {} },
                  { harness: "codex", agent: "Codex", version: "1.0.0", latest: "1.2.0", update() {} },
                ],
                updateAll() {},
              },
            }}
            onMore={() => {}}
          >
            Opus
          </QuickModelColumns>
        </UiProvider>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    const updateAllBtn = document.querySelector<HTMLButtonElement>(".acpmux-harness-updates-all");
    expect(updateAllBtn).not.toBeNull();
    updateAllBtn!.focus();

    await act(async () => {
      const preventedUp = keyEvent("ArrowUp");
      preventedUp.preventDefault();
      updateAllBtn!.dispatchEvent(preventedUp);
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { isComposing: true }));
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { keyCode: 229 }));
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { metaKey: true }));
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { ctrlKey: true }));
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { altKey: true }));
      updateAllBtn!.dispatchEvent(keyEvent("ArrowUp", { shiftKey: true }));
    });
    expect(document.activeElement).toBe(updateAllBtn);

    const plainUp = keyEvent("ArrowUp");
    await act(async () => {
      updateAllBtn!.dispatchEvent(plainUp);
    });
    expect(plainUp.defaultPrevented).toBe(true);
  });
});
