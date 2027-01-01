import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { ChiefContactSheet } = await importWithDom(() => import("../src/pages/settings/components/ChiefContactSheet"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

function setPageHidden(hidden: boolean) {
  Object.defineProperty(dom.window.document, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(dom.window.document, "visibilityState", {
    value: hidden ? "hidden" : "visible",
    configurable: true,
  });
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

async function flush() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function createHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  const virtualConsole = new VirtualConsole();
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((k) => [k, Object.prototype.hasOwnProperty.call(scope, k), scope[k]] as const);
  for (const [k, v] of Object.entries(globals)) scope[k] = v;
});

afterEach(async () => {
  setPageHidden(false);
  for (const entry of activeRoots.splice(0)) {
    await act(async () => {
      entry.root.unmount();
    });
    entry.host.remove();
  }
  dom.window.document.body.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 105 zero-shift pre-paint resets and hidden-tab guards", () => {
  test("ChiefContactSheet resets status/loaded synchronously on frame 0 when service changes", async () => {
    const serviceA = {
      subscribe: async () => () => {},
      status: async () => ({ state: "connected", handle: "chief-alpha@example.com" }),
      connect: async () => ({ state: "connected", handle: "chief-alpha@example.com" }),
      disconnect: async () => ({ state: "idle" }),
    } as never;

    let resolveB!: (value: { state: "connected"; handle: string }) => void;
    const serviceB = {
      subscribe: async () => () => {},
      status: () =>
        new Promise<{ state: "connected"; handle: string }>((resolve) => {
          resolveB = resolve;
        }),
      connect: async () => ({ state: "idle" }),
      disconnect: async () => ({ state: "idle" }),
    } as never;

    const { root } = createHost();
    await act(async () => {
      root.render(<ChiefContactSheet service={serviceA} onClose={() => {}} />);
    });
    await flush();
    expect(dom.window.document.body.textContent ?? "").toContain("chief-alpha@example.com");

    // Switching service clears previous chief handle synchronously on frame 0 before serviceB resolves
    await act(async () => {
      root.render(<ChiefContactSheet service={serviceB} onClose={() => {}} />);
    });
    expect(dom.window.document.body.textContent ?? "").not.toContain("chief-alpha@example.com");

    resolveB({ state: "connected", handle: "chief-beta@example.com" });
    await flush();
    expect(dom.window.document.body.textContent ?? "").toContain("chief-beta@example.com");
  });
});
