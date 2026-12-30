import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { resetSectionOrderForTests } from "./sectionOrder";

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
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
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
  resetSectionOrderForTests();
  window.localStorage.clear();
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("SessionInfoSectionList and ReorderHandle keyboard guards", () => {
  test("guards ReorderHandle arrows and drag-cancel Escape against IME, defaultPrevented, and modifiers", async () => {
    const { SessionInfoSectionList } = await import("./SessionInfoGroup");
    const { SessionInfoSection } = await import("./SessionInfoSection");

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <SessionInfoSectionList
          look="all"
          sections={{
            context: (
              <SessionInfoSection id="context" title="Context" open={true}>
                <div>ctx</div>
              </SessionInfoSection>
            ),
            tasks: (
              <SessionInfoSection id="tasks" title="Tasks" open={true}>
                <div>tasks</div>
              </SessionInfoSection>
            ),
          }}
        />,
      );
    });

    const slotOrder = () =>
      [...(container?.querySelectorAll<HTMLElement>("[data-slot]") ?? [])].map((el) => el.dataset.slot);
    const initialOrder = slotOrder();
    expect(initialOrder.length).toBe(2);

    const firstHandle = container.querySelector<HTMLButtonElement>(".acpmux-session-info-section__handle");
    expect(firstHandle).not.toBeNull();

    // Modified / IME / defaultPrevented ArrowDown on ReorderHandle must not reorder
    await act(async () => {
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      firstHandle?.dispatchEvent(prevented);
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { metaKey: true }));
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { ctrlKey: true }));
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { altKey: true }));
      firstHandle?.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
    });
    expect(slotOrder()).toEqual(initialOrder);

    // Plain ArrowDown moves the first section down
    await act(async () => {
      firstHandle?.dispatchEvent(keyEvent("ArrowDown"));
    });
    expect(slotOrder()).toEqual([initialOrder[1], initialOrder[0]]);

    // Start a pointer drag on the first handle
    const dragHandle = container.querySelector<HTMLButtonElement>(".acpmux-session-info-section__handle");
    const listEl = container.querySelector<HTMLElement>(".acpmux-session-info-sections");
    await act(async () => {
      dragHandle?.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, cancelable: true, button: 0 }));
    });
    expect(listEl?.hasAttribute("data-dragging")).toBe(true);

    // IME / defaultPrevented / modified Escape must NOT cancel the drag
    await act(async () => {
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      window.dispatchEvent(preventedEsc);
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(listEl?.hasAttribute("data-dragging")).toBe(true);

    // Plain Escape cancels the drag
    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
    });
    expect(listEl?.hasAttribute("data-dragging")).toBe(false);
  });
});
