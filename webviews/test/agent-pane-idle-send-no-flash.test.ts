// l10n-allow-file: test fixture prompts, not shipped UI.
// Sending a prompt on an idle steering-capable chat (e.g. Antigravity/Gemini, where Composer passes
// `steer: true` via `steersUnseen`) must keep `steer: true` on the wire RPC, must NOT stamp
// `delivery.queued: true` on the optimistic user row, and must NOT drop the live line or trigger
// `endsTurn` when a running summary arrives before `user_message` echoes.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import { LIVE_THINKING, WORKED, turnView } from "../src/agent-session/acpmux/conversation/turns";
import { endsTurn } from "../src/agent-session/acpmux/conversation/turnEndFold";
import { findActiveTurnPromptIndex } from "../src/agent-session/acpmux/list/tanStackRooms";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key] === undefined) delete scope[key];
    else scope[key] = had[key];
});

const CHAT = "0190a000-0000-7000-8000-0000000000f9";
const START = Date.UTC(2026, 11, 27, 12, 0, 0);

const settle = async () => {
  for (let i = 0; i < 8; i++) await new Promise((resolve) => setTimeout(resolve, 0));
};

function makeIdleAgyDaemon() {
  let seq = 4;
  const history = [
    { kind: "user_message", dir: "mux", msg: { text: "First prompt", promptId: "p-1", turnId: "t-1" } },
    { kind: "turn_started", dir: "mux", msg: { promptId: "p-1", turnId: "t-1" } },
    {
      kind: "agent_message_chunk",
      dir: "in",
      msg: {
        method: "session/update",
        params: {
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: "Existing Antigravity answer." },
            _meta: { acpmux: { segment: "t-1.1.1" } },
          },
        },
      },
    },
    { kind: "turn_result", dir: "mux", msg: { turnId: "t-1", status: "completed", durationMs: 3000 } },
  ].map((step, index) => ({ sessionId: CHAT, seq: index + 1, at: START + index * 1000, ...step }));

  const session: Record<string, unknown> = {
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "agy-chat",
    harness: "antigravity",
    family: "antigravity",
    status: "ready",
    steering: true,
    turnCount: 1,
    updatedAt: START + 4000,
    queue: [],
  };

  let socket: any;
  const sentPrompts: Record<string, any>[] = [];
  const emit = (method: string, params: unknown) =>
    socket.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method, params }) });
  const reply = (id: unknown, result: unknown) =>
    socket.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id, result }) });

  const make = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const msg = JSON.parse(raw);
        if (msg.id === undefined) return;
        if (msg.method === "session/prompt") {
          sentPrompts.push(msg.params ?? {});
          // Keep prompt pending until test advances events (realistic daemon round-trip).
          return;
        }
        const result = (() => {
          switch (msg.method) {
            case "initialize":
              return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
            case "_acpmux/watch":
              return { sessions: [session] };
            case "_acpmux/attach":
              return { session, lastSeq: seq, events: history, hasMore: false };
            case "_acpmux/events":
              return { events: [], hasMore: false, lastSeq: seq };
            default:
              return null;
          }
        })();
        queueMicrotask(() => reply(msg.id, result));
      },
      close() {
        this.readyState = 3;
      },
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };

  const pushRunningSummary = (promptId: string) => {
    const running = {
      ...session,
      status: "running",
      turn: { turnId: "t-2", promptId, startedAt: Date.now() },
      updatedAt: Date.now(),
    };
    emit("_acpmux/session_changed", { session: running });
  };
  const pushUserMessage = (promptId: string, text: string, steer = false) => {
    emit("_acpmux/event", {
      sessionId: CHAT,
      seq: ++seq,
      at: Date.now(),
      dir: "mux",
      kind: "user_message",
      msg: { promptId, text, turnId: "t-2", ...(steer ? { steer: true } : {}) },
    });
  };
  const pushTurnStarted = (promptId: string) => {
    emit("_acpmux/event", {
      sessionId: CHAT,
      seq: ++seq,
      at: Date.now(),
      dir: "mux",
      kind: "turn_started",
      msg: { promptId, turnId: "t-2" },
    });
  };

  return { make, sentPrompts, pushRunningSummary, pushUserMessage, pushTurnStarted };
}

test("idle send with steer=true (steersUnseen) does not mark delivery.queued, anchors sendTop immediately, and survives running-summary-before-echo without endsTurn", async () => {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  const server = makeIdleAgyDaemon();
  let latest: AcpmuxSnapshot | undefined;
  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    (snap: AcpmuxSnapshot) => {
      latest = snap;
    },
    undefined,
    server.make,
  );
  try {
    await settle();
    expect(latest?.isWorking).toBe(false);
    expect(latest?.rows.some((r) => r.kind === "assistant")).toBe(true);

    // Send on idle chat with steer=true (as Composer.tsx does via steersUnseen for Antigravity).
    const promptId = "p-idle-2";
    void client.send("Follow up prompt", [], promptId, undefined, undefined, true).catch(() => undefined);
    await settle();

    // Wire RPC must still carry steer: true in case an unseen turn started on the daemon.
    expect(server.sentPrompts[0]?._meta?.acpmux?.steer).toBe(true);

    // Optimistic local row must NOT carry delivery.queued: true while idle.
    const optRow = latest!.rows.find((r) => r.id === `local-${promptId}`);
    expect(optRow).toBeDefined();
    expect(optRow?.delivery?.queued).toBeUndefined();

    // Commit 1 turn view + sendTop anchor must pick local-p-idle-2 immediately.
    const view1 = turnView(latest!.rows, new Set(), {
      working: latest!.isWorking,
      turnStartedAtMs: latest!.turnStartedAtMs,
      agentFamily: "antigravity",
    });
    expect(view1.at(-1)?.id).toBe(LIVE_THINKING);
    expect(view1[findActiveTurnPromptIndex(view1)]?.id).toBe(`local-${promptId}`);

    // Commit 2: daemon broadcasts running summary BEFORE user_message echoes.
    server.pushRunningSummary(promptId);
    await settle();
    expect(latest!.isWorking).toBe(true);
    const view2 = turnView(latest!.rows, new Set(), {
      working: latest!.isWorking,
      turnStartedAtMs: latest!.turnStartedAtMs,
      agentFamily: "antigravity",
    });
    expect(view2.some((r) => r.id === `${WORKED}-local-${promptId}`)).toBe(true);
    expect(view2.at(-1)?.id).toBe(LIVE_THINKING);
    expect(endsTurn(view1, view2)).toBe(false);

    // Commit 3: user_message + turn_started arrive -> a subsequent steer while running DOES mark delivery.queued: true.
    server.pushUserMessage(promptId, "Follow up prompt", false);
    server.pushTurnStarted(promptId);
    await settle();
    const steerId = "p-steer-3";
    void client.send("Mid-turn steer", [], steerId, undefined, undefined, true).catch(() => undefined);
    await settle();
    const steerRow = latest!.rows.find((r) => r.id === `local-${steerId}`);
    expect(steerRow?.delivery?.queued).toBe(true);
  } finally {
    client.close();
  }
});
