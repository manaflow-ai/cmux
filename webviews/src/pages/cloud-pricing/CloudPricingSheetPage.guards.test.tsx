import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { PageClient } from "../shared/pageClient";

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

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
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
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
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

describe("CloudPricingSheetPage keyboard & subscribe guards", () => {
  test("ignores IME and modified Escape; closes on plain Escape", async () => {
    const { CloudPricingSheetPage } = await import("./CloudPricingSheetPage");
    const ops: string[] = [];
    const client = {
      call: async (op: string) => {
        ops.push(op);
        return null;
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<CloudPricingSheetPage client={client} />);
    });
    ops.length = 0;

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      window.dispatchEvent(prevented);
    });
    expect(ops).toEqual([]);

    const plain = keyEvent("Escape");
    await act(async () => {
      window.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(ops).toEqual(["cmux.cloudPricing.close"]);
  });

  test("prevents same-tick double subscribe and recovers from sync throw", async () => {
    const { CloudPricingSheetPage } = await import("./CloudPricingSheetPage");
    const pending = deferred<void>();
    let subscribeCalls = 0;
    let shouldThrow = false;
    const client = {
      call: (op: string) => {
        if (op === "cmux.cloudPricing.subscribe") {
          subscribeCalls += 1;
          if (shouldThrow) throw new Error("bridge unavailable");
          return pending.promise;
        }
        return Promise.resolve(null);
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<CloudPricingSheetPage client={client} />);
    });

    const primaryButton = () => container?.querySelector('button[data-action="subscribe"]') as HTMLButtonElement;
    expect(primaryButton()).toBeTruthy();

    await act(async () => {
      primaryButton().click();
      primaryButton().click();
    });
    expect(subscribeCalls).toBe(1);

    await act(async () => {
      pending.resolve();
      await Promise.resolve();
    });

    shouldThrow = true;
    await act(async () => {
      primaryButton().click();
      await Promise.resolve();
    });
    expect(subscribeCalls).toBe(2);
    expect(primaryButton().disabled).toBe(false);
  });
});
