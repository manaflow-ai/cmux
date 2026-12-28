// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { afterAll, afterEach, beforeAll, expect, jest, setSystemTime, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const { HIDDEN_SEALED_PAGES_MAX_BYTES } = await importWithDom(
  () => import("../src/agent-session/acpmux/direct/sealedPages"),
);
const { readAheadTail, resetKeptTailsForTests, trimTailCacheForHidden } = await importWithDom(
  () => import("../src/agent-session/acpmux/tailCache"),
);
const refs = await importWithDom(() => import("../src/agent-session/acpmux/conversation/sessionRefs"));
const { SessionRefCode } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/SessionRef"));
const { SubsessionContext, SubsessionStore } = await importWithDom(
  () => import("../src/agent-session/acpmux/subagents/subsessions"),
);
const { directClientStub } = await import("./support/directClientStub");

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MutationObserver",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    MutationObserver: window.MutationObserver,
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  jest.useRealTimers();
  setSystemTime();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  refs.setSessionRefResolver(undefined);
  refs.resetSessionRefs();
  resetKeptTailsForTests();
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => "visible",
  });
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("markSeenRows coalesces rapid advancing rows into one _acpmux/seen RPC and cancels on hide", async () => {
  jest.useFakeTimers();
  const sessionId = "stream-chat";
  const sent: Array<[string, Record<string, unknown>]> = [];
  const client = directClientStub<{
    markSeenRows(session: string, rows: readonly { id: string; seq?: number }[]): void;
    syncView(): void;
    onScreen?: { sessionId: string; seq: number };
    viewSync: Promise<void>;
    close(): void;
  }>({
    selectedSessionId: sessionId,
    selectionGeneration: 1,
    shownToAcpmux: { sessionId, visible: true, attending: true },
    cursor: { sessionId, seq: 1 },
    viewSync: Promise.resolve(),
    attaching: Promise.resolve(),
    rows: { seqOf: () => undefined },
    typed: async (method: string, params: Record<string, unknown>) => {
      sent.push([method, params]);
      return { readThrough: params.seq };
    },
  });

  // Burst of 25 streaming row updates within 1 s coalesces into a single `_acpmux/seen` at seq 26.
  for (let seq = 2; seq <= 26; seq += 1) {
    client.markSeenRows(sessionId, [{ id: `row-${seq}`, seq }]);
  }
  expect(client.onScreen).toEqual({ sessionId, seq: 26 });
  expect(sent).toEqual([]);

  jest.advanceTimersByTime(3_000);
  await client.viewSync;
  expect(sent).toEqual([["_acpmux/seen", { sessionId, seq: 26 }]]);

  // Further advance followed by hide cancels the pending timer because `_acpmux/view` sends `seenSeq`.
  client.markSeenRows(sessionId, [{ id: "row-30", seq: 30 }]);
  expect(client.onScreen).toEqual({ sessionId, seq: 30 });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => "hidden",
  });
  client.syncView();
  jest.advanceTimersByTime(5_000);
  await client.viewSync;
  expect(sent.filter(([method]) => method === "_acpmux/seen")).toHaveLength(1);
  expect(sent.at(-1)).toEqual(["_acpmux/view", { sessionId, visible: false, attending: false, seenSeq: 30 }]);

  // Returning, advancing rows, then leaving immediately flushes the pending `_acpmux/seen` before detach.
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => "visible",
  });
  client.markSeenRows(sessionId, [{ id: "row-40", seq: 40 }]);
  expect(sent.filter(([method]) => method === "_acpmux/seen")).toHaveLength(1);
  (client as any).flushPendingSeenRowsOnLeave(sessionId);
  await Promise.resolve();
  expect(sent.filter(([method]) => method === "_acpmux/seen")).toEqual([
    ["_acpmux/seen", { sessionId, seq: 26 }],
    ["_acpmux/seen", { sessionId, seq: 40 }],
  ]);
});

test("sessionRefs skips unknown-host NAME_REF idle prefetch, wakes on new peer, and backs off repeat misses", async () => {
  jest.useFakeTimers();
  const baseNow = Date.UTC(2026, 11, 27, 15, 0, 0);
  setSystemTime(new Date(baseNow));
  const asked: string[] = [];
  refs.resetSessionRefs();
  refs.setSessionRefResolver(async (query) => {
    asked.push(query);
    if (query === "work-mac/active-lane") {
      return { session: { sessionId: "s-local", name: "active-lane", host: "work-mac" } };
    }
    if (query === "build-box/peer-lane") {
      return { session: { sessionId: "s-peer", name: "peer-lane", host: "build-box" } };
    }
    throw new Error("not found");
  });
  refs.setKnownSessionRefHosts(["local", "work-mac"]);

  const store = new SubsessionStore();
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <SubsessionContext.Provider value={{ store, open: () => {} }}>
        <SessionRefCode
          text="manaflow-ai/cmux"
          agentRef={{ kind: "name", query: "manaflow-ai/cmux" }}
          fallback={<code>manaflow-ai/cmux</code>}
        />
        <SessionRefCode
          text="origin/feat-cmux-next"
          agentRef={{ kind: "name", query: "origin/feat-cmux-next" }}
          fallback={<code>origin/feat-cmux-next</code>}
        />
        <SessionRefCode
          text="work-mac/active-lane"
          agentRef={{ kind: "name", query: "work-mac/active-lane" }}
          fallback={<code>work-mac/active-lane</code>}
        />
        <SessionRefCode
          text="build-box/peer-lane"
          agentRef={{ kind: "name", query: "build-box/peer-lane" }}
          fallback={<code>build-box/peer-lane</code>}
        />
      </SubsessionContext.Provider>,
    );
  });
  await act(async () => {
    jest.advanceTimersByTime(refs.NAME_RESOLVE_IDLE_MS + 100);
    await Promise.resolve();
    await Promise.resolve();
  });
  // Only the known local host is speculatively resolved; repo/branch/unconnected host code spans are skipped.
  expect(asked).toEqual(["work-mac/active-lane"]);

  // Once `build-box` joins the peer list, the visible `build-box/peer-lane` span wakes up and resolves.
  await act(async () => {
    refs.setKnownSessionRefHosts(["local", "work-mac", "build-box"]);
  });
  await act(async () => {
    jest.advanceTimersByTime(refs.NAME_RESOLVE_IDLE_MS + 100);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(asked).toEqual(["work-mac/active-lane", "build-box/peer-lane"]);

  // Repeat misses back off exponentially: 1x MISS_KEPT_MS, then 2x MISS_KEPT_MS.
  asked.length = 0;
  expect(await refs.resolveSessionRef("work-mac/missing")).toBeNull();
  expect(asked).toEqual(["work-mac/missing"]);

  jest.advanceTimersByTime(refs.MISS_KEPT_MS - 1);
  expect(await refs.resolveSessionRef("work-mac/missing")).toBeNull();
  expect(asked).toEqual(["work-mac/missing"]);

  jest.advanceTimersByTime(2);
  expect(await refs.resolveSessionRef("work-mac/missing")).toBeNull();
  expect(asked).toEqual(["work-mac/missing", "work-mac/missing"]);

  // Second miss is kept for 2 * MISS_KEPT_MS (not re-queried after only 1 * MISS_KEPT_MS).
  jest.advanceTimersByTime(refs.MISS_KEPT_MS + 1);
  expect(await refs.resolveSessionRef("work-mac/missing")).toBeNull();
  expect(asked).toEqual(["work-mac/missing", "work-mac/missing"]);

  jest.advanceTimersByTime(refs.MISS_KEPT_MS);
  expect(await refs.resolveSessionRef("work-mac/missing")).toBeNull();
  expect(asked).toEqual(["work-mac/missing", "work-mac/missing", "work-mac/missing"]);
});

test("readAhead avoids eviction-refill thrash on unchanged or running chats and brief hide skips catalog refetch", async () => {
  resetKeptTailsForTests();
  const START = Date.UTC(2026, 11, 27, 15, 0, 0);
  setSystemTime(new Date(START));
  const rows: Record<string, any>[] = [
    {
      sessionId: "active-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START,
      lastSeq: 3,
      transcriptSeq: 3,
    },
    {
      sessionId: "unchanged-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 100,
      lastSeq: 3,
      transcriptSeq: 3,
    },
    {
      sessionId: "running-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "running",
      createdAt: START - 10_000,
      updatedAt: START - 50,
      lastSeq: 3,
      transcriptSeq: 3,
    },
  ];
  const eventCalls: string[] = [];
  let peerCalls = 0;
  class FakeDaemon {
    readyState = 0;
    onopen: (() => void) | null = null;
    onerror: (() => void) | null = null;
    onclose: (() => void) | null = null;
    onmessage: ((message: { data: string }) => void) | null = null;
    constructor() {
      queueMicrotask(() => {
        this.readyState = 1;
        this.onopen?.();
      });
    }
    send(raw: string) {
      const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
      if (msg.id === undefined) return;
      const params = msg.params ?? {};
      let result: unknown = {};
      if (msg.method === "initialize") {
        result = {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], operations: [], features: ["peerStateEvents"] } },
        };
      } else if (msg.method === "_acpmux/watch" || msg.method === "_acpmux/sessions") {
        result = params.enabled === false ? {} : { sessions: rows };
      } else if (msg.method === "_acpmux/peers") {
        peerCalls += 1;
        result = { peers: [] };
      } else if (msg.method === "_acpmux/attach") {
        const row = rows.find((r) => r.sessionId === params.sessionId);
        result = { session: row, lastSeq: row?.lastSeq ?? 0, events: [], hasMore: false };
      } else if (msg.method === "_acpmux/events") {
        const row = rows.find((r) => r.sessionId === params.sessionId)!;
        if (params.sessionId !== "active-chat" && Array.isArray(params.kinds) && params.kinds.includes("transcript")) {
          eventCalls.push(params.sessionId);
        }
        result = {
          events: [
            { sessionId: row.sessionId, seq: 2, at: START, dir: "mux", kind: "user_message", msg: { text: "hi" } },
            {
              sessionId: row.sessionId,
              seq: 3,
              at: START + 1,
              dir: "mux",
              kind: "turn_result",
              msg: { status: "completed" },
            },
          ],
          hasMore: false,
          lastSeq: row.lastSeq,
          pageThrough: row.lastSeq,
        };
      }
      queueMicrotask(() => this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) }));
    }
    close() {
      this.readyState = 3;
    }
  }

  let visibility: "visible" | "hidden" = "visible";
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => visibility,
  });

  const daemon = new FakeDaemon();
  jest.useFakeTimers();
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://opt.invalid/",
      token: "t",
      sessionId: "active-chat",
    },
    () => {},
    undefined,
    () => daemon as unknown as WebSocket,
  );
  let harnessRefreshes = 0;
  client.onHarnessesChanged = () => {
    harnessRefreshes += 1;
  };
  try {
    for (let i = 0; i < 6; i += 1) {
      jest.advanceTimersByTime(1_000);
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(eventCalls.sort()).toEqual(["running-chat", "unchanged-chat"]);
    eventCalls.length = 0;

    // Simulate byte-budget / hidden-trim eviction of readAheadTails while chats are unchanged / running.
    trimTailCacheForHidden("active-chat");
    expect(readAheadTail("unchanged-chat")).toBeUndefined();
    jest.advanceTimersByTime(10_000);
    rows[2]!.transcriptSeq = 4;
    rows[2]!.updatedAt = Date.now();

    // Background read-ahead must NOT thrash-refetch unchanged or still-running evicted chats.
    (client as any).queueReadAhead(["unchanged-chat", "running-chat"], false);
    for (let i = 0; i < 3; i += 1) {
      jest.advanceTimersByTime(1_000);
      await Promise.resolve();
    }
    expect(eventCalls).toEqual([]);

    // Explicit hover/host prefetch (`first = true`) still refills an evicted tail on demand.
    (client as any).queueReadAhead(["unchanged-chat"], true);
    for (let i = 0; i < 3; i += 1) {
      jest.advanceTimersByTime(1_000);
      await Promise.resolve();
    }
    expect(eventCalls).toEqual(["unchanged-chat"]);

    // Brief hide (5 s < 15 s peers / 60 s catalog thresholds) skips redundant peers & catalog refetches.
    const peersBefore = peerCalls;
    visibility = "hidden";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    for (let i = 0; i < 4; i += 1) await Promise.resolve();
    jest.advanceTimersByTime(5_000);
    visibility = "visible";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    for (let i = 0; i < 6; i += 1) await Promise.resolve();
    expect(harnessRefreshes).toBe(0);
    expect(peerCalls).toBe(peersBefore);

    // Long hide (65 s >= 60 s) still refreshes catalogs and peers on show.
    visibility = "hidden";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    for (let i = 0; i < 4; i += 1) await Promise.resolve();
    jest.advanceTimersByTime(65_000);
    visibility = "visible";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    for (let i = 0; i < 6; i += 1) await Promise.resolve();
    expect(harnessRefreshes).toBe(1);
    expect(peerCalls).toBeGreaterThan(peersBefore);
    expect(HIDDEN_SEALED_PAGES_MAX_BYTES).toBe(1 * 1024 * 1024);
  } finally {
    client.close();
  }
});
