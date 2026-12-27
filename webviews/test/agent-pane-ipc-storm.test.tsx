// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { afterAll, afterEach, beforeAll, expect, jest, setSystemTime, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const {
  TYPED_DRAFT_DEBOUNCE_MS,
  TYPED_DRAFT_MAX_WAIT_MS,
  flushScheduledDraftWrites,
  forgetQueuedDraft,
  noteDraftHeld,
  readPersistedDraft,
  scheduleTypedDraftWrite,
  settlePendingDraftWrites,
  writePersistedDraft,
} = await importWithDom(() => import("../src/agent-session/acpmux/composerDraft"));
const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const { readAheadTail, resetKeptTailsForTests } = await importWithDom(
  () => import("../src/agent-session/acpmux/tailCache"),
);
const { PROCESS_LIST_RECENT, useProcessRegistry } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/processes"),
);
type ProcessRegistry = import("../src/agent-session/acpmux/session-info/processes").ProcessRegistry;
type ProcessSource = import("../src/agent-session/acpmux/session-info/processes").ProcessSource;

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
  "getComputedStyle",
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
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
  });
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = window.document.getElementById("root")!;
});

afterEach(async () => {
  jest.useRealTimers();
  setSystemTime();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  delete (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions;
  dom.window.localStorage.clear();
  resetKeptTailsForTests();
  await settlePendingDraftWrites();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

test("writePersistedDraft deduplicates identical writes including repeated clears and recovers after failure", async () => {
  const writes: Array<{ sessionId: string; text: string }> = [];
  let failNext = false;
  (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions = {
    "chat.writeDraft": async ({ sessionId, text }: Record<string, unknown>) => {
      if (failNext) {
        failNext = false;
        throw new Error("disconnected");
      }
      writes.push({ sessionId: String(sessionId), text: String(text) });
    },
  };

  noteDraftHeld("dedupe-empty", "");
  writePersistedDraft("dedupe-empty", "");
  await settlePendingDraftWrites();
  expect(writes).toEqual([]);

  writePersistedDraft("dedupe-a", "hello");
  await settlePendingDraftWrites();
  writePersistedDraft("dedupe-a", "hello");
  await settlePendingDraftWrites();
  expect(writes).toEqual([{ sessionId: "dedupe-a", text: "hello" }]);

  writePersistedDraft("dedupe-a", "");
  await settlePendingDraftWrites();
  writePersistedDraft("dedupe-a", "");
  await settlePendingDraftWrites();
  expect(writes).toEqual([
    { sessionId: "dedupe-a", text: "hello" },
    { sessionId: "dedupe-a", text: "" },
  ]);

  // A failed write does not poison deduplication; subsequent retries still deliver.
  failNext = true;
  writePersistedDraft("dedupe-fail", "retry me");
  await settlePendingDraftWrites();
  expect(writes.filter((w) => w.sessionId === "dedupe-fail")).toEqual([]);
  writePersistedDraft("dedupe-fail", "retry me");
  await settlePendingDraftWrites();
  expect(writes.filter((w) => w.sessionId === "dedupe-fail")).toEqual([{ sessionId: "dedupe-fail", text: "retry me" }]);

  forgetQueuedDraft("dedupe-empty");
  forgetQueuedDraft("dedupe-a");
  forgetQueuedDraft("dedupe-fail");
});

test("scheduleTypedDraftWrite coalesces rapid typing and enforces max-wait ceiling while keeping localStorage fresh", async () => {
  const writes: Array<{ sessionId: string; text: string }> = [];
  (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions = {
    "chat.writeDraft": async ({ sessionId, text }: Record<string, unknown>) => {
      writes.push({ sessionId: String(sessionId), text: String(text) });
    },
  };

  jest.useFakeTimers();
  try {
    // 10 keystrokes 200 ms apart (total 1800 ms < TYPED_DRAFT_MAX_WAIT_MS): 0 daemon writes until pause,
    // while localStorage always has the latest text immediately.
    let typed = "";
    for (let i = 0; i < 6; i += 1) {
      typed += String(i);
      scheduleTypedDraftWrite("typed-burst", typed);
      expect(readPersistedDraft("typed-burst")).toBe(typed);
      jest.advanceTimersByTime(200);
    }
    expect(writes).toEqual([]);

    // Pausing for TYPED_DRAFT_DEBOUNCE_MS flushes one single coalesced write.
    jest.advanceTimersByTime(TYPED_DRAFT_DEBOUNCE_MS);
    await Promise.resolve();
    expect(writes).toEqual([{ sessionId: "typed-burst", text: "012345" }]);

    // Continuous typing past TYPED_DRAFT_MAX_WAIT_MS still flushes boundedly instead of starving forever.
    writes.length = 0;
    const steps = Math.ceil(TYPED_DRAFT_MAX_WAIT_MS / 200) + 1;
    for (let i = 0; i < steps; i += 1) {
      typed += "x";
      scheduleTypedDraftWrite("typed-burst", typed);
      jest.advanceTimersByTime(200);
      await Promise.resolve();
    }
    expect(writes.length).toBeGreaterThanOrEqual(1);
    expect(writes.length).toBeLessThanOrEqual(2);

    // Explicit flush sends immediately with zero delay.
    scheduleTypedDraftWrite("typed-burst", `${typed}!`);
    flushScheduledDraftWrites("typed-burst");
    await Promise.resolve();
    expect(writes.at(-1)).toEqual({ sessionId: "typed-burst", text: `${typed}!` });
  } finally {
    jest.useRealTimers();
    forgetQueuedDraft("typed-burst");
  }
});

test("switching between untouched chats in Composer sends zero _acpmux/draft_set writes", async () => {
  const durable = new Map<string, string>([["switch-a", "existing draft"]]);
  const writes: Array<{ sessionId: string; text: string }> = [];
  (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions = {
    "chat.readDraft": async ({ sessionId }: Record<string, unknown>) => ({
      draft: durable.get(String(sessionId)) ?? null,
    }),
    "chat.writeDraft": async ({ sessionId, text }: Record<string, unknown>) => {
      writes.push({ sessionId: String(sessionId), text: String(text) });
    },
  };
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  const Chips = () => null;
  const renderChat = async (sessionId: string) => {
    const snapshot = noChat([], {
      sessionId,
      summary: { sessionId, harness: "claude", cwd: "/Users/you/src/app", turnCount: 0 },
    });
    root ??= createRoot(host);
    await act(async () =>
      root!.render(
        <Composer
          snapshot={snapshot}
          sessionId={sessionId}
          chips={Chips}
          onSend={() => true}
          onStop={() => {}}
          onProject={() => {}}
          onNewChat={() => {}}
          localName="studio"
          projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
        />,
      ),
    );
    await act(async () => {
      await tick();
      await tick();
    });
  };

  await renderChat("switch-a");
  await renderChat("switch-b");
  await renderChat("switch-c");
  await settlePendingDraftWrites();
  expect(writes).toEqual([]);
});

test("useProcessRegistry skips _acpmux/process/list {calls} when omitted === 0 or call is already held", async () => {
  const { createRoot } = await import("react-dom/client");
  const CHAT = "proc-storm-chat";
  const callQueries: string[][] = [];
  const source: ProcessSource = {
    async listProcesses(_sessionId, recent) {
      return {
        recent,
        omitted: 0,
        processes: [
          {
            id: `${CHAT}/p1`,
            sessionId: CHAT,
            toolCallId: "call-1",
            command: "echo hi",
            state: "exited",
            startedAt: 100,
            endedAt: 200,
          },
        ],
      };
    },
    async listProcessCalls(_sessionId, calls) {
      callQueries.push([...calls]);
      return [];
    },
    watchProcesses: () => () => {},
  };

  let registry: ProcessRegistry = { processes: [], listed: false };
  function View({ calls }: { calls: string[] }) {
    registry = useProcessRegistry(source, CHAT, true, { calls, endedWithin: 60_000 });
    return null;
  }

  root = createRoot(host);
  await act(async () => root!.render(<View calls={["call-1", "call-2"]} />));
  await act(tick);
  expect(registry.listed).toBe(true);
  expect(callQueries).toEqual([]);

  // New transcript tool calls while omitted === 0 must not trigger `_acpmux/process/list {calls}`.
  await act(async () => root!.render(<View calls={["call-1", "call-2", "call-3", "call-4"]} />));
  await act(tick);
  expect(callQueries).toEqual([]);

  // When omitted > 0, calls already present in processes are skipped while missing ones are queried.
  const partialQueries: string[][] = [];
  const partialSource: ProcessSource = {
    async listProcesses(_sessionId, recent) {
      return {
        recent,
        omitted: 50,
        endedBefore: 150,
        processes: [
          {
            id: `${CHAT}-partial/p1`,
            sessionId: `${CHAT}-partial`,
            toolCallId: "call-held",
            command: "echo held",
            state: "exited",
            startedAt: 160,
            endedAt: 200,
          },
        ],
      };
    },
    async listProcessCalls(_sessionId, calls) {
      partialQueries.push([...calls]);
      return [];
    },
    watchProcesses: () => () => {},
  };
  function PartialView({ calls }: { calls: string[] }) {
    useProcessRegistry(partialSource, `${CHAT}-partial`, true, { calls, endedWithin: 60_000 });
    return null;
  }
  await act(async () => root!.render(<PartialView calls={["call-held", "call-old-missing"]} />));
  await act(tick);
  expect(partialQueries).toEqual([["call-old-missing"]]);
  expect(PROCESS_LIST_RECENT).toBeGreaterThan(0);
});

test("brief tab hide/show keeps readAheadTails warm and avoids double scheduleReadAhead or full _acpmux/events re-fetch", async () => {
  resetKeptTailsForTests();
  const START = Date.UTC(2026, 11, 1, 9, 0, 0);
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
      sessionId: "warm-chat",
      cwd: "/proj",
      harness: "claude",
      family: "claude",
      status: "idle",
      createdAt: START - 10_000,
      updatedAt: START - 100,
      lastSeq: 3,
      transcriptSeq: 3,
    },
  ];
  const eventCalls: string[] = [];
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
        result = { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      } else if (msg.method === "_acpmux/watch" || msg.method === "_acpmux/sessions") {
        result = { sessions: rows };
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
  try {
    for (let i = 0; i < 6; i += 1) {
      jest.advanceTimersByTime(1_000);
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(eventCalls).toEqual(["warm-chat"]);
    expect(readAheadTail("warm-chat")).toBeDefined();

    // Hide briefly (5 s < 30 s grace) and return: warm read-ahead tail is preserved and zero
    // extra `_acpmux/events` re-fetches occur.
    visibility = "hidden";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    jest.advanceTimersByTime(5_000);
    await Promise.resolve();
    expect(readAheadTail("warm-chat")).toBeDefined();

    visibility = "visible";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    for (let i = 0; i < 6; i += 1) {
      jest.advanceTimersByTime(1_000);
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(eventCalls).toEqual(["warm-chat"]);

    // Staying hidden past 30 s still releases speculative read-ahead tails.
    visibility = "hidden";
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    jest.advanceTimersByTime(31_000);
    await Promise.resolve();
    expect(readAheadTail("warm-chat")).toBeUndefined();
  } finally {
    client.close();
  }
});
