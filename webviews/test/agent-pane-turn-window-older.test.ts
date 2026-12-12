// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Older history as windows of whole turns (direct/turnWindow.ts): Leo, "size it per the loaded chat,
// and simply load "enough" and have that sliding window and favour recency". It is optional and off by
// default: with an explicit setting and a daemon offering `turn-window-v1`, older reads ask `{turns, cursor}`
// and chain the reply's cursor; otherwise they ask `beforeSeq` as before.
import { expect, test } from "bun:test";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";
import { setComposerSettings } from "../src/agent-session/acpmux/composerSettings";

const CHAT = "0190a000-0000-7000-8000-0000000000f1";
const START = Date.UTC(2026, 11, 1, 9, 0, 0);
const TURNS = 300;
type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
const say = (text: string) => ({
  method: "session/update",
  params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
});
const history: Rec[] = Array.from({ length: TURNS }, (_, index) => {
  const n = index + 1;
  return [
    ["mux", "user_message", { text: `Question ${n}`, promptId: `p-${n}` }],
    ["mux", "turn_started", {}],
    ["in", "agent_message_chunk", say(`Answer ${n}`)],
    ["mux", "turn_result", { stopReason: "end_turn" }],
  ] as [string, string, Record<string, unknown>][];
})
  .flat()
  .map(([dir, kind, msg], index) => ({ sessionId: CHAT, seq: index + 1, at: START + index * 1000, dir, kind, msg }));
const lastSeq = history.length;

function fakeDaemon(capabilities: string[]) {
  let socket: any;
  const asks: any[] = [];
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "long chat",
    harness: "claude",
    family: "claude",
    status: "ready",
    turnCount: TURNS,
    updatedAt: START,
    lastSeq,
  };
  const before = (beforeSeq: number, limit: number) => {
    const all = history.filter((event) => event.seq < beforeSeq);
    const events = all.slice(-limit);
    return { events, hasMore: all.length > events.length, lastSeq };
  };
  // hub/turn_window.rs: the newest `turns` turns before the cursor's seq, from their opening prompt.
  const window = (cursor: string, turns: number) => {
    const seq = Number(cursor.slice(3));
    const all = history.filter((event) => event.seq < seq);
    let start = all.length;
    for (let seen = 0; start > 0 && seen < turns;) if (all[--start]!.kind === "user_message") seen++;
    const events = all.slice(start);
    return { events, hasMore: start > 0, lastSeq, turns, cursor: start > 0 ? `w1.${events[0]!.seq}` : null };
  };
  const answer = (method: string, params: any): { result?: unknown; error?: unknown } => {
    switch (method) {
      case "initialize":
        return {
          result: {
            protocolVersion: 1,
            _meta: { acpmux: { origin: "local", extensions: [], operations: [], capabilities } },
          },
        };
      case "_acpmux/watch":
        return { result: { sessions: [session] } };
      case "_acpmux/attach":
        return { result: { session, ...before(lastSeq + 1, params?.limit ?? 400) } };
      case "_acpmux/events":
        if (params?.kinds?.includes("transcript")) asks.push(params);
        if (params?.turns !== undefined) return { result: window(params.cursor, params.turns) };
        return { result: before(params?.beforeSeq ?? lastSeq + 1, params?.limit ?? 400) };
      default:
        return { result: null };
    }
  };
  const open = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw);
        if (message.id === undefined) return;
        queueMicrotask(() =>
          socket.onmessage?.({
            data: JSON.stringify({ jsonrpc: "2.0", id: message.id, ...answer(message.method, message.params) }),
          }),
        );
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  return { open, asks };
}

const settle = async () => {
  for (let i = 0; i < 8; i++) await new Promise((resolve) => setTimeout(resolve, 0));
};

async function open(capabilities: string[], boundedChatWindow = false) {
  setComposerSettings({ boundedChatWindow });
  const daemon = fakeDaemon(capabilities);
  let snapshot: any = { canLoadOlder: false };
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    (next: any) => (snapshot = next),
    undefined,
    daemon.open,
  );
  await settle();
  return { client, daemon, snapshot: () => snapshot };
}

test("with the capability offered, older reads ask whole turns and chain the cursor", async () => {
  const { client, daemon, snapshot } = await open(["turn-window-v1"], true);
  const from = snapshot().historyFrom!;
  expect(from).toBeGreaterThan(1);
  daemon.asks.length = 0;
  await client.loadOlder(undefined, false, true);
  await settle();
  await client.loadOlder(undefined, false, true);
  await settle();
  const windows = daemon.asks.filter((ask) => ask.turns !== undefined);
  expect(windows.length).toBeGreaterThanOrEqual(2);
  expect(daemon.asks.some((ask) => ask.beforeSeq !== undefined && ask.afterSeq === undefined)).toBe(false);
  for (const ask of windows) expect(ask.cursor).toMatch(/^w1\.\d+$/);
  // Each window ends where the one under it began: no record read twice, none skipped.
  const seqs = windows.map((ask) => Number(ask.cursor.slice(3)));
  for (let i = 1; i < seqs.length; i++) expect(seqs[i]!).toBeLessThan(seqs[i - 1]!);
  expect(snapshot().historyFrom).toBeLessThan(from);
  expect(snapshot().turnWindowHistory).toBe(true);
  client.close();
});

test("the capability alone keeps the optional bounded window off", async () => {
  const { client, daemon, snapshot } = await open(["turn-window-v1"]);
  daemon.asks.length = 0;
  await client.loadOlder(undefined, false, true);
  await settle();
  expect(daemon.asks.length).toBeGreaterThan(0);
  expect(daemon.asks.some((ask) => ask.turns !== undefined)).toBe(false);
  expect(snapshot().turnWindowHistory).toBeUndefined();
  client.close();
});

test("a daemon without the capability keeps the beforeSeq read and the whole-chat scrollbar", async () => {
  const { client, daemon, snapshot } = await open([]);
  daemon.asks.length = 0;
  await client.loadOlder(undefined, false, true);
  await settle();
  expect(daemon.asks.length).toBeGreaterThan(0);
  expect(daemon.asks.some((ask) => ask.turns !== undefined)).toBe(false);
  expect(snapshot().turnWindowHistory).toBeUndefined();
  client.close();
});
