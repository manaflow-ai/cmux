import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { UiProvider } from "../../../ui/UiProvider";
import { CloudTriToggle } from "./CloudTriToggle";
import type { HybridPin } from "./hybridModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "CSS",
    "MouseEvent",
    "KeyboardEvent",
    "getComputedStyle",
    "MutationObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    if (!saved.has(key)) saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    CSS: { escape: (value: string) => value.replace(/[^\w-]/g, (char) => `\\${char}`) },
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle,
    MutationObserver: dom.window.MutationObserver,
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

describe("CloudTriToggle radio arrow keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified ArrowLeft/ArrowRight; switches on plain arrows", async () => {
    const container = installDom();
    const picks: HybridPin[] = [];
    root = createRoot(container);
    await act(async () => {
      root!.render(
        <UiProvider container={container}>
          <CloudTriToggle pin="local" onChange={(next) => picks.push(next)} />
        </UiProvider>,
      );
    });

    const active = container.querySelector<HTMLButtonElement>('[role="radio"][aria-checked="true"]');
    expect(active).not.toBeNull();

    await act(async () => {
      for (const key of ["ArrowRight", "ArrowLeft"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        active!.dispatchEvent(prevented);
        active!.dispatchEvent(keyEvent(key, { isComposing: true }));
        active!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        active!.dispatchEvent(keyEvent(key, { metaKey: true }));
        active!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        active!.dispatchEvent(keyEvent(key, { altKey: true }));
        active!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
    });
    expect(picks).toEqual([]);

    const plainRight = keyEvent("ArrowRight");
    await act(async () => {
      active!.dispatchEvent(plainRight);
    });
    expect(plainRight.defaultPrevented).toBe(true);
    expect(picks.length).toBe(1);
    expect(picks[0]).not.toBe("local");
  });
});
