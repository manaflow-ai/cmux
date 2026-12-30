import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { useShareNudge } = await importWithDom(() => import("../src/agent-session/acpmux/share/shareNudgeModel"));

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
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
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

describe("Wave 108 zero-shift pre-paint hook resets", () => {
  test("useShareNudge retires stale nudge synchronously on frame 0 when chat resumes working", async () => {
    const renders: boolean[] = [];
    const host = {
      read: async () => ({ records: {} }),
      claim: async () => true,
    } as never;
    const context = { nativeHost: true, quick: false, subagentPane: false, tipsOn: true };

    function Probe({ working, turnsEnded }: { working: boolean; turnsEnded: number }) {
      const state = useShareNudge(
        {
          sessionId: "s-1",
          origin: "local",
          isWorking: working,
          turnsEnded,
          sessions: [{ sessionId: "s-1" }],
          rows: [{ kind: "turnSummary", status: "completed" }],
          listedSessions: true,
        } as never,
        context,
        host,
      );
      renders.push(state.shown);
      return <div>{String(state.shown)}</div>;
    }

    const { root } = createHost();
    await act(async () => {
      root.render(<Probe working={true} turnsEnded={0} />);
    });
    await act(async () => {
      root.render(<Probe working={false} turnsEnded={1} />);
    });
    await flush();
    expect(renders.at(-1)).toBe(true);

    // Next turn starts working -> nudge must dismiss synchronously on frame 0 without stale shown frame
    renders.length = 0;
    await act(async () => {
      root.render(<Probe working={true} turnsEnded={1} />);
    });
    expect(renders.at(-1)).toBe(false);
  });
});
