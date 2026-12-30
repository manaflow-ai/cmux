// Compiled-hook regression tests for useSessionAuth and useTrayLinger (React Compiler enabled).
// Verifies that React Compiler memoization preserves:
// 1. useSessionAuth stale-while-revalidate across epoch bumps after an async auth answer, and
// 2. useTrayLinger timer-driven `tick` invalidation when a lingering item expires.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import type { Root } from "react-dom/client";
import { transformAsync } from "@babel/core";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { settleReact } from "./support/domTeardown";
import type { ReadSessionAuth, SessionAuth } from "../src/agent-session/acpmux/sessionAuth";
import type { LingerCandidate, Lingering } from "../src/agent-session/acpmux/subagents/trayLinger";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-session-auth-tray-linger",
  setup(build) {
    build.onLoad({ filter: /acpmux\/(sessionAuth|subagents\/trayLinger)\.ts$/ }, async ({ path: file }) => {
      const result = await transformAsync(readFileSync(file, "utf8"), {
        filename: file,
        babelrc: false,
        configFile: false,
        parserOpts: { plugins: ["typescript"] },
        plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
      });
      const code = result!.code!;
      if (code.includes("react/compiler-runtime")) compiledFiles.add(file);
      return { contents: code, loader: "ts" };
    });
  },
});

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  host = window.document.getElementById("root")!;
});

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  host.innerHTML = "";
});

afterAll(() => {
  dom?.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

function withControlledTimers<T>(run: (flushTimers: () => Promise<void>) => Promise<T>): Promise<T> {
  const realSet = globalThis.setTimeout;
  const realClear = globalThis.clearTimeout;
  const scheduled = new Map<number, () => void>();
  let nextId = 1;
  globalThis.setTimeout = ((fn: TimerHandler, _ms?: number, ...args: unknown[]) => {
    const id = nextId++;
    scheduled.set(id, () => {
      if (typeof fn === "function") fn(...args);
    });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    scheduled.delete(id as unknown as number);
  }) as typeof clearTimeout;
  const flushTimers = async () => {
    const pending = [...scheduled.entries()];
    scheduled.clear();
    for (const [, cb] of pending) cb();
    await Promise.resolve();
  };
  return run(flushTimers).finally(() => {
    globalThis.setTimeout = realSet;
    globalThis.clearTimeout = realClear;
  });
}

test("compiled useSessionAuth keeps stale-while-revalidate verdict across epoch bumps and chat revisits", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useSessionAuth } = await import("../src/agent-session/acpmux/sessionAuth");
  expect([...compiledFiles].some((file) => file.endsWith("sessionAuth.ts"))).toBe(true);

  const pendingResolvers: Array<(reply: unknown) => void> = [];
  const read: ReadSessionAuth = () =>
    new Promise((resolve) => {
      pendingResolvers.push(resolve);
    });

  let latest: { auth: SessionAuth; pending: boolean; revalidating: boolean } | undefined;
  function Probe({ sessionId, epoch }: { sessionId: string; epoch: number }) {
    const view = useSessionAuth({ sessionId }, read, epoch);
    latest = { auth: view.auth, pending: view.pending, revalidating: view.revalidating };
    return null;
  }

  await withControlledTimers(async (flushTimers) => {
    root = createRoot(host);
    await act(async () => {
      root!.render(createElement(Probe, { sessionId: "chat-1", epoch: 0 }));
    });
    await act(flushTimers);
    expect(latest?.pending).toBe(true);
    expect(pendingResolvers.length).toBe(1);

    // Resolve the initial async auth probe for chat-1.
    await act(async () => {
      pendingResolvers.shift()!({ state: "ready", source: "authCheck", fromSessionId: "chat-1" });
      await Promise.resolve();
    });
    expect(latest?.auth.state).toBe("ready");
    expect(latest?.pending).toBe(false);
    expect(latest?.revalidating).toBe(false);

    // Bump epoch while the recheck probe stays pending: compiled hook must serve cached signedIn
    // rather than returning a stale compiler-memoized `undefined` from the first render.
    await act(async () => {
      root!.render(createElement(Probe, { sessionId: "chat-1", epoch: 1 }));
    });
    await act(flushTimers);
    expect(latest?.auth.state).toBe("ready");
    expect(latest?.pending).toBe(false);
    expect(latest?.revalidating).toBe(true);
    expect(pendingResolvers.length).toBe(1);

    // Resolve epoch 1 with signedOut, switch away to chat-2, then switch back to chat-1 at epoch 1:
    // compiled hook must serve chat-1's cached epoch-1 answer immediately via `known(...)`.
    await act(async () => {
      pendingResolvers.shift()!({ state: "signedOut", source: "authCheck", fromSessionId: "chat-1" });
      await Promise.resolve();
    });
    expect(latest?.auth.state).toBe("signedOut");

    await act(async () => {
      root!.render(createElement(Probe, { sessionId: "chat-2", epoch: 1 }));
    });
    expect(latest?.pending).toBe(true);

    await act(async () => {
      root!.render(createElement(Probe, { sessionId: "chat-1", epoch: 1 }));
    });
    expect(latest?.auth.state).toBe("signedOut");
    expect(latest?.pending).toBe(false);
  });
});

test("compiled useTrayLinger re-evaluates on timer-driven tick and drops expired items", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useTrayLinger } = await import("../src/agent-session/acpmux/subagents/trayLinger");
  expect([...compiledFiles].some((file) => file.endsWith("trayLinger.ts"))).toBe(true);

  let now = 1_000;
  const clock = () => now;
  const liveRun = ["cmd-1"];
  const emptyLive: readonly string[] = [];
  const noEnded: readonly LingerCandidate[] = [];
  const endedCmd: readonly LingerCandidate[] = [{ key: "cmd-1", endedAt: 1_010 }];

  let latest: Lingering | undefined;
  function Probe({ live, ended }: { live: readonly string[]; ended: readonly LingerCandidate[] }) {
    latest = useTrayLinger("chat-1", live, ended, false, {
      grace: 25,
      cooldown: 0,
      together: 0,
      seen: true,
      clock,
    });
    return null;
  }

  await withControlledTimers(async (flushTimers) => {
    root = createRoot(host);
    await act(async () => {
      root!.render(createElement(Probe, { live: liveRun, ended: noEnded }));
    });
    expect(latest?.kept.has("cmd-1")).toBe(false);

    // Command finishes: enters linger grace window.
    now = 1_010;
    await act(async () => {
      root!.render(createElement(Probe, { live: emptyLive, ended: endedCmd }));
    });
    expect(latest?.kept.has("cmd-1")).toBe(true);

    // Advance clock past grace expiry and let useTrayLinger's internal setTimeout -> setTick fire.
    now = 1_050;
    await act(flushTimers);
    expect(latest?.kept.has("cmd-1")).toBe(false);
  });
});
