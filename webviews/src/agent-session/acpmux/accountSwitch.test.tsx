import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ChatAccountList, ChatAccounts } from "./chatAccounts";

const ROUTES: ChatAccountList = {
  family: "codex",
  active: "personal",
  accounts: [
    { id: "personal", name: "Personal", email: "me@example.test", kind: "chatgpt-plan", enabled: true, signedIn: true },
    { id: "work", name: "Work", email: "work@example.test", kind: "chatgpt-plan", enabled: true, signedIn: true },
    { id: "off", name: "Signed Out", email: "old@example.test", kind: "chatgpt-plan", enabled: true, signedIn: false },
  ],
};

function installDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>");
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  };
  const g = globalThis as unknown as Record<string, unknown>;
  const saved = new Map<string, { existed: boolean; value: unknown }>();
  for (const [k, v] of Object.entries(globals)) {
    saved.set(k, { existed: Object.hasOwn(g, k), value: g[k] });
    g[k] = v;
  }
  return {
    dom,
    cleanup() {
      for (const [k, s] of saved) {
        if (s.existed) g[k] = s.value;
        else delete g[k];
      }
      dom.window.close();
    },
  };
}

let cleanup: (() => void) | undefined;
afterEach(() => {
  cleanup?.();
  cleanup = undefined;
});

describe("one-click account switching", () => {
  test("applySessionAccountPick passes stopWork: true on a started chat without prompting", async () => {
    const calls: Array<{ sessionId: string; routeId: string | null; stopWork?: boolean }> = [];
    const accounts: ChatAccounts = {
      list: async () => ROUTES,
      set: async (sessionId, routeId, stopWork) => {
        calls.push({ sessionId, routeId, stopWork });
      },
      isStarted: () => true,
    };
    const { applySessionAccountPick } = await import("./quickModelMenuModel");
    expect(await applySessionAccountPick(accounts, "s1", "work", "codex", true)).toBe(true);
    expect(calls).toEqual([{ sessionId: "s1", routeId: "work", stopWork: true }]);
  });

  test("useAccountList.pick switches immediately: stopWork false for new chat, true for started chat", async () => {
    const env = installDom();
    cleanup = env.cleanup;
    const { useAccountList } = await import("./quickModelMenuModel");
    const calls: Array<{ sessionId: string; routeId: string | null; stopWork?: boolean }> = [];
    let started = false;
    const accounts: ChatAccounts = {
      list: async () => ROUTES,
      set: async (sessionId, routeId, stopWork) => {
        calls.push({ sessionId, routeId, stopWork });
      },
      isStarted: () => started,
    };
    let api: ReturnType<typeof useAccountList> | undefined;
    function Harness() {
      api = useAccountList(true, { sessionId: "s1", family: "codex", accounts }, "codex");
      return null;
    }
    const root = createRoot(env.dom.window.document.getElementById("root")!);
    await act(async () => {
      root.render(<Harness />);
      await Promise.resolve();
      await Promise.resolve();
    });
    await act(async () => {
      expect(await api!.pick("work")).toBe(true);
    });
    expect(calls[0]).toEqual({ sessionId: "s1", routeId: "work", stopWork: undefined });
    started = true;
    await act(async () => {
      expect(await api!.pick("personal")).toBe(true);
    });
    expect(calls[1]).toEqual({ sessionId: "s1", routeId: "personal", stopWork: true });
    await act(async () => {
      root.unmount();
    });
  });
});
