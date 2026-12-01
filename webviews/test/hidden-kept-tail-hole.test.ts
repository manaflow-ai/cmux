// l10n-allow-file: test fixture prompts and replies, not shipped UI.
//
// Regression test for hidden-tab hibernation caching a holey kept tail:
// While a pane is hidden (`host_hidden` or daemon `quietHidden`), stream updates (`session/update`)
// are omitted while turn boundaries (`turn_end`, `turn_result`) still arrive and advance `lastSeq`.
// If the hidden page is hibernated (`close` / `pagehide`) before showing again, `currentTail()`
// must not cache records past the hole — otherwise reopening restores the holey tail with
// `drawnThrough = turn_result.seq`, and `settledAppend()` discards the real reply from the
// daemon's settled page.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type AcpmuxDirectClient = import("../src/agent-session/acpmux/direct").AcpmuxDirectClient;
const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const { keptTail, resetKeptTailsForTests } = await importWithDom(() => import("../src/agent-session/acpmux/tailCache"));

const START = Date.UTC(2026, 11, 1, 11, 14, 0);
const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document, had: "window" in scope };

let docHidden = false;

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => docHidden,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (docHidden ? "hidden" : "visible"),
  });
});

afterAll(async () => {
  await settleReact();
  if (saved.had) Object.assign(scope, { window: saved.window, document: saved.document });
  else {
    delete scope.window;
    delete scope.document;
  }
});

const SESSION = "hidden-tail-chat";

const promptRecord = (seq: number, text: string) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "mux",
  kind: "user_message",
  msg: { promptId: `p-${seq}`, text },
});

const turnStartedRecord = (seq: number, promptText: string) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "mux",
  kind: "turn_started",
  msg: { turnId: "turn-1", promptId: "p-1", prompt: promptText, persons: true },
});

const toolCallRecord = (seq: number, callId: string, title: string) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "in",
  kind: "tool_call",
  msg: {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      update: {
        sessionUpdate: "tool_call",
        toolCallId: callId,
        kind: "execute",
        status: "completed",
        title,
      },
    },
  },
});

const replyChunkRecord = (seq: number, text: string) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "in",
  kind: "agent_message_chunk",
  msg: {
    jsonrpc: "2.0",
    method: "session/update",
    params: {
      sessionId: SESSION,
      update: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text },
      },
    },
  },
});

const turnEndRecord = (seq: number) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "mux",
  kind: "turn_end",
  msg: { stopReason: "end_turn", turnId: "turn-1", turnSeq: 2 },
});

const turnResultRecord = (seq: number) => ({
  sessionId: SESSION,
  seq,
  at: START + seq * 1000,
  dir: "mux",
  kind: "turn_result",
  msg: { status: "completed", stopReason: "end_turn", turnId: "turn-1", turnSeq: 2, turnCount: 1 },
});

type RecordEntry = {
  sessionId: string;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  msg: Record<string, unknown>;
};

class LocalDaemon {
  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: ((event?: { code: number }) => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;
  log: RecordEntry[];
  readonly asked: { id?: number; method: string; params?: Record<string, unknown> }[] = [];

  constructor(log: RecordEntry[]) {
    this.log = log;
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  summary() {
    const last = this.log.at(-1);
    return {
      sessionId: SESSION,
      name: "antigravity-58",
      cwd: "/tmp/project",
      title: "Hidden tail test",
      harness: "antigravity",
      status: "ready",
      turnCount: 1,
      updatedAt: last?.at ?? START,
      createdAt: START,
      lastSeq: last?.seq ?? 0,
    };
  }

  notify(method: string, params: Record<string, unknown>): void {
    this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method, params }) });
  }

  send(raw: string): void {
    const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, unknown> };
    this.asked.push(msg);
    if (msg.id === undefined) return;
    const answer = (result: unknown) =>
      queueMicrotask(() => this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) }));
    if (msg.method === "initialize") {
      return answer({
        protocolVersion: 1,
        _meta: { acpmux: { origin: "local", extensions: ["_acpmux/view", "settled-attach-v1"] } },
      });
    }
    if (msg.method === "_acpmux/watch" || msg.method === "_acpmux/list") return answer({ sessions: [this.summary()] });
    if (msg.method === "_acpmux/attach") {
      const lastSeq = this.log.at(-1)?.seq ?? 0;
      // Simulate a byte-bounded settled page containing the newest records (including the reply).
      const page = this.log.filter((e) => e.seq >= Math.max(1, lastSeq - 12));
      return answer({
        session: this.summary(),
        events: page,
        hasMore: page[0]!.seq > 1,
        lastSeq,
        pageThrough: lastSeq,
        settled: { schema: 1, lastSeq, forkSeqs: [] },
      });
    }
    if (msg.method === "_acpmux/events") {
      const afterSeq = typeof msg.params?.afterSeq === "number" ? msg.params.afterSeq : 0;
      const events = this.log.filter((e) => e.seq > afterSeq);
      return answer({ events, hasMore: false, lastSeq: this.log.at(-1)?.seq ?? 0 });
    }
    if (msg.method === "_acpmux/view") return answer({});
    answer({});
  }

  close(): void {
    this.readyState = 3;
    this.onclose?.({ code: 1000 });
  }
}

const flush = async (ticks = 12) => {
  for (let i = 0; i < ticks; i += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

const openClients: AcpmuxDirectClient[] = [];

afterEach(() => {
  docHidden = false;
  for (const client of openClients.splice(0)) client.close();
  resetKeptTailsForTests();
});

const startClient = async (daemon: LocalDaemon, onLost?: () => void) => {
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://acpmux.invalid/",
      token: "t",
      sessionId: SESSION,
      sessionMustExist: true,
    },
    (snapshot) => {
      if (snapshot.type === "snapshot") latest = snapshot;
    },
    onLost,
    () => daemon as unknown as WebSocket,
  );
  openClients.push(client);
  await flush();
  return { client, snapshot: () => latest };
};

const assistantTextOf = (snapshot: AcpmuxSnapshot | undefined) =>
  (snapshot?.rows ?? [])
    .filter((row) => row.kind === "assistant")
    .map((row) => row.text)
    .join("\n");

test("hibernating after host_hidden + turn_end does not cache a holey kept tail that hides the reply on reopen", async () => {
  const initialLog: RecordEntry[] = [
    promptRecord(1, "why is this failing"),
    turnStartedRecord(2, "why is this failing"),
    toolCallRecord(3, "call-1", "ls -la"),
  ];
  const daemon1 = new LocalDaemon(initialLog);
  const first = await startClient(daemon1);
  // Seed the in-page tail map so `close()` (`rememberCurrentTail(false)`) also refreshes it.
  first.client.handOverCurrentTail();

  // Host starts hiding the pane's stream right after seq 3.
  daemon1.notify("_acpmux/lagged", { dropped: 0, reason: "host_hidden", phase: "start" });

  // While hidden, the agent runs more tools and writes the full assistant reply (seq 4..20),
  // which are omitted from the hidden pane, while turn_end (21) and turn_result (22) still arrive.
  const fullLog: RecordEntry[] = [
    ...initialLog,
    toolCallRecord(4, "call-2", "rg OAuth"),
    replyChunkRecord(18, "### Why this happens\n\nHere is the complete diagnosis."),
    turnEndRecord(21),
    turnResultRecord(22),
  ];
  daemon1.log = fullLog;
  daemon1.notify("_acpmux/event", fullLog[5]!); // turn_end (21)
  daemon1.notify("_acpmux/event", fullLog[6]!); // turn_result (22)
  await flush();

  // Hibernation closes the hidden page, calling rememberCurrentTail(false).
  first.client.close();
  openClients.pop();

  const savedTail = keptTail(SESSION);
  expect(savedTail).toBeDefined();
  expect(savedTail!.events.map((e) => e.seq)).toEqual([1, 2, 3]);
  expect(savedTail!.historyExhausted).toBe(false);

  // Reopening the tab draws the kept tail and attaches to the daemon's settled page.
  const daemon2 = new LocalDaemon(fullLog);
  const reopened = await startClient(daemon2);
  expect(assistantTextOf(reopened.snapshot())).toContain("Here is the complete diagnosis.");
});

test("hibernating after daemon quiet_hidden (visibilitychange) + turn_end does not cache a holey kept tail", async () => {
  const initialLog: RecordEntry[] = [
    promptRecord(1, "why is this failing"),
    turnStartedRecord(2, "why is this failing"),
    toolCallRecord(3, "call-1", "ls -la"),
  ];
  const daemon1 = new LocalDaemon(initialLog);
  const first = await startClient(daemon1);
  first.client.handOverCurrentTail();

  // User switches away from the tab; no host_hidden marker is sent because acpmux's quiet_hidden
  // omits session/update at the daemon before the host socket sees them.
  docHidden = true;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  await flush();
  expect(daemon1.asked.some((m) => m.method === "_acpmux/view" && m.params?.visible === false)).toBe(true);

  const fullLog: RecordEntry[] = [
    ...initialLog,
    toolCallRecord(4, "call-2", "rg OAuth"),
    replyChunkRecord(18, "### Why this happens\n\nQuiet-hidden reply must not disappear."),
    turnEndRecord(21),
    turnResultRecord(22),
  ];
  daemon1.log = fullLog;
  daemon1.notify("_acpmux/event", fullLog[5]!); // turn_end (21)
  daemon1.notify("_acpmux/event", fullLog[6]!); // turn_result (22)
  await flush();

  // Hibernation closes the hidden page.
  first.client.close();
  openClients.pop();

  const savedTail = keptTail(SESSION);
  expect(savedTail).toBeDefined();
  expect(savedTail!.events.map((e) => e.seq)).toEqual([1, 2, 3]);
  expect(savedTail!.historyExhausted).toBe(false);

  // User switches back; fresh page opens from kept tail + settled attach.
  docHidden = false;
  const daemon2 = new LocalDaemon(fullLog);
  const reopened = await startClient(daemon2);
  expect(assistantTextOf(reopened.snapshot())).toContain("Quiet-hidden reply must not disappear.");
});

test("carry() preserves hidden holes in gapSeqs so a replacement client does not skip missed events", async () => {
  const initialLog: RecordEntry[] = [
    promptRecord(1, "why is this failing"),
    turnStartedRecord(2, "why is this failing"),
    toolCallRecord(3, "call-1", "ls -la"),
  ];
  const daemon = new LocalDaemon(initialLog);
  const first = await startClient(daemon, () => {});

  daemon.notify("_acpmux/lagged", { dropped: 0, reason: "host_hidden", phase: "start" });
  daemon.notify("_acpmux/event", turnEndRecord(21));
  daemon.notify("_acpmux/event", turnResultRecord(22));
  await flush();

  // Socket drop triggers carryOver(); takeCarried() hands it to the next client.
  daemon.close();
  await flush();
  const carried = first.client.takeCarried();
  expect(carried).toBeDefined();
  expect(carried!.gapSeqs).toContain(3);
});

test("attaching while hidden without pageThrough anchors quietHiddenHole at pageEnd, not log end", async () => {
  const initialLog: RecordEntry[] = [
    promptRecord(1, "why is this failing"),
    turnStartedRecord(2, "why is this failing"),
    toolCallRecord(3, "call-1", "ls -la"),
  ];
  const fullLog: RecordEntry[] = [
    ...initialLog,
    toolCallRecord(4, "call-2", "rg OAuth"),
    replyChunkRecord(18, "### Why this happens\n\nReply past pageEnd must not be skipped."),
    turnEndRecord(21),
    turnResultRecord(22),
  ];

  // Daemon omits `pageThrough` and reports `lastSeq = 20` (already past the page's events 1..3).
  class NoPageThroughDaemon extends LocalDaemon {
    override send(raw: string): void {
      const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, unknown> };
      if (msg.method === "_acpmux/attach" && msg.id !== undefined) {
        this.asked.push(msg);
        return queueMicrotask(() =>
          this.onmessage?.({
            data: JSON.stringify({
              jsonrpc: "2.0",
              id: msg.id,
              result: {
                session: this.summary(),
                events: initialLog,
                hasMore: false,
                lastSeq: 20,
              },
            }),
          }),
        );
      }
      super.send(raw);
    }
  }

  // Attach while the document is already hidden.
  docHidden = true;
  const daemon1 = new NoPageThroughDaemon(fullLog);
  const first = await startClient(daemon1);
  first.client.handOverCurrentTail();

  // Turn boundaries arrive past the omitted range (4..20), advancing lastSeq to 22.
  daemon1.notify("_acpmux/event", turnEndRecord(21));
  daemon1.notify("_acpmux/event", turnResultRecord(22));
  await flush();

  first.client.close();
  openClients.pop();

  const savedTail = keptTail(SESSION);
  expect(savedTail).toBeDefined();
  expect(savedTail!.events.map((e) => e.seq)).toEqual([1, 2, 3]);
  expect(savedTail!.historyExhausted).toBe(false);

  docHidden = false;
  const daemon2 = new LocalDaemon(fullLog);
  const reopened = await startClient(daemon2);
  expect(assistantTextOf(reopened.snapshot())).toContain("Reply past pageEnd must not be skipped.");
});
