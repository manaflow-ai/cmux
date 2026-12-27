import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { PageClient } from "../shared/pageClient";
import { AddDeviceOps, type AddDeviceSnapshot } from "./types";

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

function enterCodeSnapshot(): AddDeviceSnapshot {
  return {
    screen: "enterCode",
    platform: "macOrLinux",
    canGoBackFromPair: true,
    installCommand: "curl -fsSL https://cmux.sh | sh",
    pairingCommand: "cmux pair ABCD-EFGH",
    invite: null,
  } as unknown as AddDeviceSnapshot;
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
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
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

describe("AddDeviceSheetPage keyboard, copy, and re-entrancy guards", () => {
  test("ignores IME/modified Escape & Enter and prevents same-tick double submitCode", async () => {
    const { AddDeviceSheetPage } = await import("./AddDeviceSheetPage");
    const submitDeferred = deferred<{ ok?: boolean; error?: string }>();
    const ops: string[] = [];
    const client = {
      call: (op: string) => {
        ops.push(op);
        if (op === AddDeviceOps.state) return Promise.resolve(enterCodeSnapshot());
        if (op === AddDeviceOps.submitCode) return submitDeferred.promise;
        return Promise.resolve(null);
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<AddDeviceSheetPage client={client} />);
      await Promise.resolve();
    });
    ops.length = 0;

    // IME and modified Escape must not close the sheet.
    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      window.dispatchEvent(keyEvent("[", { metaKey: true, isComposing: true }));
    });
    expect(ops).toEqual([]);

    const input = container.querySelector("input") as HTMLInputElement;
    expect(input).toBeTruthy();
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(input, "ABCD-EFGH");
      input.dispatchEvent(new window.Event("input", { bubbles: true }));
    });

    // IME and Shift+Enter must not submit pairing code.
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(ops).toEqual([]);

    // Same-tick double plain Enter submits only once.
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(ops.filter((op) => op === AddDeviceOps.submitCode).length).toBe(1);

    await act(async () => {
      submitDeferred.resolve({ ok: true });
      await Promise.resolve();
    });
  });

  test("does not show Copied feedback when AddDeviceOps.copy fails", async () => {
    const { AddDeviceSheetPage } = await import("./AddDeviceSheetPage");
    const homeSnap: AddDeviceSnapshot = {
      screen: "home",
      platform: "macOrLinux",
      canGoBackFromPair: true,
      installCommand: "curl -fsSL https://cmux.sh | sh",
      pairingCommand: "cmux pair ABCD-EFGH",
      invite: null,
    } as unknown as AddDeviceSnapshot;
    const client = {
      call: (op: string) => {
        if (op === AddDeviceOps.state) return Promise.resolve(homeSnap);
        if (op === AddDeviceOps.copy) return Promise.reject(new Error("clipboard denied"));
        return Promise.resolve(null);
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<AddDeviceSheetPage client={client} />);
      await Promise.resolve();
    });

    const copyBtn = Array.from(container.querySelectorAll("button")).find((btn) =>
      btn.textContent?.toLowerCase().includes("copy"),
    ) as HTMLButtonElement | undefined;
    if (copyBtn) {
      await act(async () => {
        copyBtn.click();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(copyBtn.textContent?.toLowerCase()).not.toContain("copied");
    }
  });
});
