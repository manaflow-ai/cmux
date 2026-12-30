import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { MoveProgress } = await importWithDom(() => import("../src/agent-session/acpmux/place/MoveProgress"));
const { useWorkspaceBackground } = await importWithDom(() => import("../src/pages/settings/components/BackdropScope"));
const { SettingsContext } = await importWithDom(() => import("../src/pages/settings/context"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));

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
  setPaneLanguage("en");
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

describe("Wave 103 zero-shift pre-paint resets and hidden-tab focus/scroll guards", () => {
  test("MoveProgress clears gone synchronously on frame 0 when transitioning out of a dismissed live move", async () => {
    const { host, root } = createHost();
    const base = {
      session: "s-1",
      direction: "to-cloud",
      trigger: "person",
      from: "Local",
      to: "Cloud",
      stepIndex: 1,
      stepCount: 8,
      startedMs: 1000,
      elapsedMs: 500,
      budgetMs: 30000,
      overBudget: false,
      canCancel: true,
      finishing: false,
      runsAt: "local",
      carries: [],
      interruptsTurn: false,
      canRetry: false,
    };
    const liveMove = { ...base, state: "live", step: "done" } as never;
    const movingMove = { ...base, state: "moving", step: "upload" } as never;

    const pending: Array<() => void> = [];
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    let nextId = 1;
    const callbacks = new Map<number, () => void>();
    (globalThis as unknown as { setTimeout: unknown }).setTimeout = ((fn: () => void, ms?: number) => {
      if (typeof ms === "number" && ms > 0 && ms <= 20) {
        const id = nextId++;
        callbacks.set(id, fn);
        pending.push(() => {
          const cb = callbacks.get(id);
          if (cb) {
            callbacks.delete(id);
            cb();
          }
        });
        return id;
      }
      return origSetTimeout(fn, ms);
    }) as typeof setTimeout;
    (globalThis as unknown as { clearTimeout: unknown }).clearTimeout = ((id: number) => {
      if (callbacks.delete(id)) return;
      origClearTimeout(id);
    }) as typeof clearTimeout;
    try {
      await act(async () => {
        root.render(<MoveProgress move={liveMove} linger={10} now={2000} onCancel={() => {}} onRetry={() => {}} />);
      });
      await act(async () => {
        for (const fire of pending.splice(0)) fire();
      });
      expect(host.innerHTML).toBe("");
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    }

    await act(async () => {
      root.render(<MoveProgress move={movingMove} linger={10} now={3100} onCancel={() => {}} onRetry={() => {}} />);
    });
    expect(host.innerHTML.length).toBeGreaterThan(0);
  });

  test("useWorkspaceBackground resets background and read synchronously during render on workspace id change", async () => {
    const renders: Array<{ id: string | null; bg: unknown; read: boolean }> = [];
    let resolveSecond!: (value: { background: string } | null) => void;
    const fakeStore = {
      workspaceBackground: (id: string) => {
        if (id === "ws-a") return Promise.resolve({ background: "ocean" });
        return new Promise<{ background: string } | null>((resolve) => {
          resolveSecond = resolve;
        });
      },
      onWorkspaceBackground: () => () => {},
    } as never;
    const ctxValue = { store: fakeStore, router: {} as never };

    function Probe({ id }: { id: string | null }) {
      const [bg, , read] = useWorkspaceBackground(id);
      renders.push({ id, bg, read });
      return <div data-read={String(read)}>{bg ? JSON.stringify(bg) : "none"}</div>;
    }

    const { root } = createHost();
    await act(async () => {
      root.render(
        <SettingsContext.Provider value={ctxValue}>
          <Probe id="ws-a" />
        </SettingsContext.Provider>,
      );
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(renders.at(-1)?.read).toBe(true);
    expect(renders.at(-1)?.bg).toEqual({ background: "ocean" });

    renders.length = 0;
    await act(async () => {
      root.render(
        <SettingsContext.Provider value={ctxValue}>
          <Probe id="ws-b" />
        </SettingsContext.Provider>,
      );
    });
    expect(renders.length).toBeGreaterThan(0);
    expect(renders.at(-1)).toEqual({ id: "ws-b", bg: null, read: false });
    resolveSecond(null);
  });
});
