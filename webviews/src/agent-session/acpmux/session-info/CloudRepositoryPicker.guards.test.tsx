import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { CloudRepositoryPicker } from "./CloudRepositoryPicker";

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

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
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

describe("CloudRepositoryPicker option Tab keyboard guards", () => {
  test("option button ignores defaultPrevented and IME Tab; moves focus on plain Tab", async () => {
    dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
    const win = dom.window;
    const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
    const caf = (id: number) => clearTimeout(id);
    win.requestAnimationFrame = raf;
    win.cancelAnimationFrame = caf;
    const rect = { top: 0, left: 0, bottom: 300, right: 300, width: 300, height: 300, x: 0, y: 0, toJSON: () => ({}) };
    Object.defineProperty(win.HTMLElement.prototype, "getBoundingClientRect", {
      configurable: true,
      value: () => rect,
    });
    Object.defineProperty(win.HTMLElement.prototype, "offsetHeight", { configurable: true, get: () => 300 });
    Object.defineProperty(win.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 300 });
    Object.defineProperty(win.HTMLElement.prototype, "offsetWidth", { configurable: true, get: () => 300 });
    Object.defineProperty(win.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 300 });

    for (const key of [
      "window",
      "document",
      "navigator",
      "Node",
      "HTMLElement",
      "SVGElement",
      "Element",
      "Document",
      "ShadowRoot",
      "MouseEvent",
      "KeyboardEvent",
      "getComputedStyle",
      "ResizeObserver",
      "requestAnimationFrame",
      "cancelAnimationFrame",
      "IS_REACT_ACT_ENVIRONMENT",
    ]) {
      saved.set(key, scope[key]);
    }
    Object.assign(scope, {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      SVGElement: win.SVGElement,
      Element: win.Element,
      Document: win.Document,
      ShadowRoot: win.ShadowRoot,
      MouseEvent: win.MouseEvent,
      KeyboardEvent: win.KeyboardEvent,
      getComputedStyle: win.getComputedStyle.bind(win),
      ResizeObserver: class {
        private cb: ResizeObserverCallback;
        constructor(cb: ResizeObserverCallback) {
          this.cb = cb;
        }
        observe(target: Element) {
          this.cb(
            [
              {
                target,
                contentRect: rect,
                borderBoxSize: [{ blockSize: 300, inlineSize: 300 }],
                contentBoxSize: [{ blockSize: 300, inlineSize: 300 }],
                devicePixelContentBoxSize: [{ blockSize: 300, inlineSize: 300 }],
              } as ResizeObserverEntry,
            ],
            this as unknown as ResizeObserver,
          );
        }
        unobserve() {}
        disconnect() {}
      },
      requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
      cancelAnimationFrame: (id: number) => clearTimeout(id),
      IS_REACT_ACT_ENVIRONMENT: true,
    });

    const container = win.document.getElementById("root")!;
    const anchor = createRef<HTMLElement>();
    const request = async <T = unknown,>(method: string): Promise<T> => {
      if (method === "cloud.repo.list") {
        return {
          repos: [
            { fullName: "manaflow-ai/cmux", source: "installation" as const },
            { fullName: "manaflow-ai/docs", source: "installation" as const },
          ],
        } as T;
      }
      return {} as T;
    };

    root = createRoot(container);
    await act(async () => {
      root!.render(
        <CloudRepositoryPicker
          session="sess-tab"
          anchor={anchor}
          point={{ left: 10, top: 10, right: 50, bottom: 34 }}
          open
          onOpenChange={() => {}}
          onAttached={() => {}}
          request={request}
        />,
      );
    });

    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });

    const options = Array.from(win.document.querySelectorAll<HTMLButtonElement>('[data-action="repository-option"]'));
    expect(options.length).toBe(2);
    const [firstOption, secondOption] = options;
    firstOption!.focus();

    const preventedTab = keyEvent("Tab");
    preventedTab.preventDefault();
    const imeTab = keyEvent("Tab", { isComposing: true });
    const key229Tab = keyEvent("Tab", { keyCode: 229 });
    await act(async () => {
      firstOption!.dispatchEvent(preventedTab);
      firstOption!.dispatchEvent(imeTab);
      firstOption!.dispatchEvent(key229Tab);
    });
    expect(imeTab.defaultPrevented).toBe(false);
    expect(key229Tab.defaultPrevented).toBe(false);
    expect(win.document.activeElement).toBe(firstOption);

    // Plain Tab on the first option moves focus to the second option and prevents default.
    const plainTab = keyEvent("Tab");
    await act(async () => {
      firstOption!.dispatchEvent(plainTab);
    });
    expect(plainTab.defaultPrevented).toBe(true);
    expect(win.document.activeElement).toBe(secondOption);
  });
});
