import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { ChiefHistory } = await importWithDom(() => import("../src/pages/home-channels/ChiefHistory"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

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

describe("Wave 106 zero-shift pre-paint resets", () => {
  test("ChiefHistory clears stale revisions synchronously on frame 0 when chief.id changes", async () => {
    let resolveB!: (rows: Array<{ rev: number; at: string; summary: string; actor?: string }>) => void;
    const service = {
      history: (id: string) => {
        if (id === "chief-a") {
          return Promise.resolve([{ rev: 1, at: "2026-12-01T00:00:00Z", summary: "Dec 1, 2026" }]);
        }
        return new Promise((resolve) => {
          resolveB = resolve;
        });
      },
    } as never;
    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;
    const chiefA = { id: "chief-a", name: "Alpha" } as never;
    const chiefB = { id: "chief-b", name: "Beta" } as never;

    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <ChiefHistory
          service={service}
          strings={strings}
          chief={chiefA}
          disabled={false}
          chiefName={() => undefined}
          onUndo={() => {}}
        />,
      );
    });
    await flush();
    expect(host.textContent ?? "").toContain("Dec 1, 2026");

    // Switching chief clears Alpha revisions synchronously on frame 0 before Beta resolves
    await act(async () => {
      root.render(
        <ChiefHistory
          service={service}
          strings={strings}
          chief={chiefB}
          disabled={false}
          chiefName={() => undefined}
          onUndo={() => {}}
        />,
      );
    });
    expect(host.textContent ?? "").not.toContain("Dec 1, 2026");

    resolveB([{ rev: 2, at: "2026-12-02T00:00:00Z", summary: "Dec 2, 2026" }]);
    await flush();
    expect(host.textContent ?? "").toContain("Dec 2, 2026");
  });
});
