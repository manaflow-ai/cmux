// cmux#83986: in a started chat, a pick of Grok 4.7 and a send flashed "Switching to Grok 4.7…" and
// left the prompt in the composer with no word why: acpmux refused the switch's fork, and every
// caller of `forkTo` (the composer's held pick, Continue In…, `/continue`) keeps the message or
// ignores the failure. The refused switch now says so in a toast, as a refused Fork does, and a
// switch that went through says nothing.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type AcpmuxDirectClient = import("../src/agent-session/acpmux/direct").AcpmuxDirectClient;
const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const { translate } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document, had: "window" in scope };

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});

afterAll(async () => {
  await settleReact();
  if (saved.had) Object.assign(scope, { window: saved.window, document: saved.document });
  else {
    delete scope.window;
    delete scope.document;
  }
});

const CHAT = "claude-chat";
const FORK = "grok-fork";
const START = Date.UTC(2026, 11, 14, 9, 0, 0);

// acpmux's refusal of a switch onto a harness that asks less than the chat (hub/subsession_guard.rs
// `asks_less`), as the nightly answered a pick of Grok in a chat that asks.
const ASKS_LESS = {
  code: -32602,
  message:
    "start_session refused: the new session would ask less than this one (its grok mode ask does not ask, and it has no mode that asks).",
  data: { reason: "subsessions.asks_less", why: "its grok mode ask does not ask, and it has no mode that asks" },
};

type Message = { id?: number; method: string; params?: Record<string, unknown> };

/// acpmux for one Claude chat; `refuse` answers its fork with ASKS_LESS, else with a Grok fork.
class Daemon {
  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;
  readonly forks: Record<string, unknown>[] = [];

  constructor(readonly refuse: boolean) {
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  send(raw: string): void {
    const message = JSON.parse(raw) as Message;
    if (message.id === undefined) return;
    queueMicrotask(() => this.answer(message));
  }

  close(): void {
    this.readyState = 3;
  }

  private summary(sessionId: string) {
    return {
      sessionId,
      cwd: "/home/dev/project",
      title: "Retry path",
      harness: sessionId === FORK ? "grok" : "claude",
      status: "idle",
      turnCount: 1,
      updatedAt: START,
      createdAt: START,
      ...(sessionId === FORK ? { parentId: CHAT } : {}),
    };
  }

  private answer(message: Message): void {
    const reply = (body: Record<string, unknown>) =>
      this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: message.id, ...body }) });
    const sessionId = String(message.params?.sessionId ?? "");
    if (message.method === "initialize")
      return reply({
        result: { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: ["acp.session.fork"] } } },
      });
    if (message.method === "_acpmux/watch") return reply({ result: { sessions: [this.summary(CHAT)] } });
    if (message.method === "acp.session.fork") {
      this.forks.push(message.params ?? {});
      if (this.refuse) return reply({ error: ASKS_LESS });
      return reply({
        result: { sessionId: FORK, modes: null, configOptions: [], _meta: { acpmux: this.summary(FORK) } },
      });
    }
    if (message.method === "_acpmux/attach")
      return reply({ result: { session: this.summary(sessionId), lastSeq: 0, events: [], hasMore: false } });
    if (message.method === "_acpmux/events") return reply({ result: { events: [], hasMore: false, lastSeq: 0 } });
    reply({ result: {} });
  }
}

const flush = async () => {
  for (let pass = 0; pass < 8; pass += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

let live: AcpmuxDirectClient[] = [];
afterEach(() => {
  for (const client of live) client.close();
  live = [];
});

async function chat(refuse: boolean) {
  const daemon = new Daemon(refuse);
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://switch.invalid/", token: "t", sessionId: CHAT },
    () => undefined,
    undefined,
    () => daemon as unknown as WebSocket,
  );
  live.push(client);
  const toasts: { text: string; kind?: "error" }[] = [];
  client.toastSink = (text, kind) => toasts.push({ text, kind });
  await flush();
  return { daemon, client, toasts };
}

test("a model switch acpmux refuses says so in a toast, and the send still fails so the composer keeps it", async () => {
  const { daemon, client, toasts } = await chat(true);
  await expect(client.forkTo({ harness: "grok", model: "grok-4.7" })).rejects.toBeDefined();
  expect(daemon.forks).toHaveLength(1);
  expect(daemon.forks[0]).toMatchObject({ sessionId: CHAT, live: true, harness: "grok", model: "grok-4.7" });
  expect(toasts).toHaveLength(1);
  expect(toasts[0]?.kind).toBe("error");
  expect(toasts[0]?.text.startsWith(translate("notice.forkFailed"))).toBe(true);
  // The chat stays shown, and no pending "Switching to…" line is left behind.
  expect(client.selectedSession).toBe(CHAT);
});

test("a model switch that goes through says nothing", async () => {
  const { client, toasts } = await chat(false);
  await expect(client.forkTo({ harness: "grok", model: "grok-4.7" })).resolves.toBe(FORK);
  expect(toasts).toEqual([]);
});
