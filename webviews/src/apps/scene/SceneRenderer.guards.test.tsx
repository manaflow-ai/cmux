import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import { SceneRenderer } from "./SceneRenderer";
import { SceneStore, type SceneOp } from "./store";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function renderScene(ops: SceneOp[]) {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const values: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Element: win.Element,
    MutationObserver: win.MutationObserver,
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    Event: win.Event,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [k, v] of Object.entries(values)) {
    saved.set(k, scope[k]);
    scope[k] = v;
  }
  const container = document.getElementById("root")!;
  const store = new SceneStore();
  store.apply(ops);
  const calls: unknown[][] = [];
  root = createRoot(container);
  act(() => {
    root!.render(
      <UiProvider container={container}>
        <SceneRenderer
          store={store}
          dispatch={(...args) => {
            calls.push(args);
          }}
        />
      </UiProvider>,
    );
  });
  return { container, calls };
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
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

describe("SceneRenderer and SceneContextMenu keyboard guards", () => {
  test("TextField, tappable composite, and SceneContextMenu ignore IME, defaultPrevented, and modified chords", async () => {
    const ops: SceneOp[] = [
      { op: "create", id: "root", type: "VStack" },
      { op: "create", id: "field", type: "TextField", props: { text: "hello", placeholder: "Type" } },
      {
        op: "create",
        id: "card",
        type: "VStack",
        props: { onTap: true, menu: [{ id: "m1", label: "Action" }] },
      },
      { op: "create", id: "lbl", type: "Text", props: { text: "Tap me" } },
      { op: "children", id: "card", children: ["lbl"] },
      { op: "children", id: "root", children: ["field", "card"] },
      { op: "root", id: "root" },
    ];
    const { container, calls } = renderScene(ops);

    const input = container.querySelector<HTMLInputElement>("input.cmux-app-scene-field")!;
    const card = container.querySelector<HTMLElement>('[data-app-node="card"]')!;
    const contextWrap = container.querySelector<HTMLElement>(".cmux-app-scene-context")!;
    expect(input).toBeTruthy();
    expect(card).toBeTruthy();
    expect(contextWrap).toBeTruthy();

    await act(async () => {
      for (const key of ["Enter", "Escape"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        input.dispatchEvent(prevented);
        input.dispatchEvent(keyEvent(key, { isComposing: true }));
        input.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        input.dispatchEvent(keyEvent(key, { metaKey: true }));
        input.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        input.dispatchEvent(keyEvent(key, { altKey: true }));
        input.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
      for (const key of ["Enter", " "]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        card.dispatchEvent(prevented);
        card.dispatchEvent(keyEvent(key, { isComposing: true }));
        card.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        card.dispatchEvent(keyEvent(key, { metaKey: true }));
        card.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        card.dispatchEvent(keyEvent(key, { altKey: true }));
        card.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
      // Guarded ContextMenu / F10 chords do not open context menu.
      const preventedCtx = keyEvent("ContextMenu");
      preventedCtx.preventDefault();
      card.dispatchEvent(preventedCtx);
      card.dispatchEvent(keyEvent("ContextMenu", { isComposing: true }));
      card.dispatchEvent(keyEvent("ContextMenu", { keyCode: 229 }));
      card.dispatchEvent(keyEvent("ContextMenu", { shiftKey: true }));
      card.dispatchEvent(keyEvent("F10", { shiftKey: true, ctrlKey: true }));
      card.dispatchEvent(keyEvent("F10", { shiftKey: true, metaKey: true }));
      card.dispatchEvent(keyEvent("F10", { shiftKey: true, altKey: true }));
      card.dispatchEvent(keyEvent("F10", { shiftKey: true, isComposing: true }));
    });
    expect(calls).toEqual([]);
    expect(contextWrap.hasAttribute("data-popup-open")).toBe(false);

    // Plain Enter/Escape on TextField, plain Enter on tappable card, and plain Shift+F10 work.
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
      input.dispatchEvent(keyEvent("Escape"));
      card.dispatchEvent(keyEvent("Enter"));
      card.dispatchEvent(keyEvent("F10", { shiftKey: true }));
    });
    expect(calls).toEqual([
      ["field", "submit", { text: "hello" }],
      ["field", "cancel", { text: "hello" }],
      ["card", "tap"],
    ]);
    expect(contextWrap.hasAttribute("data-popup-open")).toBe(true);
  });
});
