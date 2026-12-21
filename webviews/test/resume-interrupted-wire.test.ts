// l10n-allow-file: fake daemon records and test messages, not shipped UI.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { Handoff } from "../src/agent-session/acpmux/handoff/protocol";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type AcpmuxDirectClient = import("../src/agent-session/acpmux/direct").AcpmuxDirectClient;
const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));
const { HANDOFF_OPS } = await importWithDom(() => import("../src/agent-session/acpmux/handoff/protocol"));
const { translate } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { setNativeHost } = await importWithDom(() => import("../src/agent-session/acpmux/native"));
const { PERMISSION_GROUP_OPS } = await importWithDom(() => import("../src/agent-session/acpmux/permissions/protocol"));

const CHAT = "resume-wire-chat";
const SESSION = {
  sessionId: CHAT,
  cwd: "/home/dev/project",
  harness: "codex",
  family: "codex",
  status: "idle",
  turnCount: 1,
  updatedAt: 1,
};
const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = ["window", "document"].map((key) => [key, key in scope, scope[key]] as const);
beforeAll(() => Object.assign(scope, { window: dom.window, document: dom.window.document }));
afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved)
    if (had) scope[key] = value;
    else delete scope[key];
  dom.window.close();
});

type Request = { id: number; method: string; params: Record<string, unknown> };
const promptMeta = (request: Request) => request.params._meta as { acpmux: { promptId: string }; cmuxGesture?: string };

class ResumeSocket {
  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;
  sent: Request[] = [];
  autoReplyPrompts = false;
  private promptWaiters: ((request: Request) => void)[] = [];

  constructor(private handoff?: Handoff) {
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  send(raw: string): void {
    const message = JSON.parse(raw) as Request;
    this.sent.push(message);
    if (message.method === "session/prompt") {
      for (const waiter of this.promptWaiters.splice(0)) waiter(message);
      if (this.autoReplyPrompts) queueMicrotask(() => this.reply(message, { stopReason: "end_turn" }));
      return;
    }
    if (message.id === undefined) return;
    const result =
      message.method === "initialize"
        ? {
            protocolVersion: 1,
            _meta: {
              acpmux: {
                origin: "local",
                operations: [
                  ...Object.values(PERMISSION_GROUP_OPS),
                  ...(this.handoff ? Object.values(HANDOFF_OPS) : []),
                ],
              },
            },
          }
        : message.method === "_acpmux/watch"
          ? { sessions: [SESSION] }
          : message.method === "_acpmux/attach"
            ? { session: SESSION, lastSeq: 0, events: [], hasMore: false }
            : message.method === HANDOFF_OPS.get
              ? this.handoff
              : message.method === PERMISSION_GROUP_OPS.groups
                ? {
                    groups: [],
                    chatAllowance: { active: false, expires: "session_stop_or_daemon_restart" },
                    coverage: { label: "acp_requests_only", isolation: "unverified", detail: "ACP requests only" },
                    batching: { windowMs: 100, maxItems: 32, maxPendingGroups: 64, maxReceipts: 64 },
                  }
                : {};
    queueMicrotask(() => this.reply(message, result));
  }

  nextPrompt(index = 0): Promise<Request> {
    const prompt = this.sent.filter((request) => request.method === "session/prompt")[index];
    return prompt ? Promise.resolve(prompt) : new Promise((resolve) => this.promptWaiters.push(resolve));
  }

  reply(request: Request, result: unknown): void {
    this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) });
  }

  accept(request: Request): void {
    this.onmessage?.({
      data: JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/prompt_accepted",
        params: { sessionId: CHAT, promptId: promptMeta(request).acpmux.promptId },
      }),
    });
  }

  refuse(request: Request): void {
    this.onmessage?.({
      data: JSON.stringify({
        jsonrpc: "2.0",
        id: request.id,
        error: {
          code: -32000,
          message: "Resume was refused",
          data: { code: "transport.gesture_required", origin: "native" },
        },
      }),
    });
  }

  sessionChanged(change: Partial<typeof SESSION>): void {
    this.onmessage?.({
      data: JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/session_changed",
        params: { session: { ...SESSION, ...change } },
      }),
    });
  }

  close(): void {
    this.readyState = 3;
  }
}

async function connect(handoff?: Handoff, onSnapshot?: (snapshot: AcpmuxSnapshot) => void) {
  let socket!: ResumeSocket;
  const snapshots: AcpmuxSnapshot[] = [];
  let shown!: () => void;
  const ready = new Promise<void>((resolve) => (shown = resolve));
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://resume.invalid/",
      token: "test",
      sessionId: CHAT,
    },
    (snapshot) => {
      snapshots.push(snapshot);
      if (snapshot.sessionId === CHAT && snapshot.summary?.sessionId === CHAT) shown();
      onSnapshot?.(snapshot);
    },
    undefined,
    () => {
      socket = new ResumeSocket(handoff);
      return socket as unknown as WebSocket;
    },
  );
  await ready;
  return { client, socket, snapshots };
}

test("Resume sends empty input with its bound identity, and acceptance releases the page before completion", async () => {
  const { client, socket, snapshots } = await connect();
  const gestures: Record<string, unknown>[] = [];
  setNativeHost(async (method, params) => {
    if (method === "transport.gesture") {
      gestures.push(params);
      return { ticket: "resume-ticket" };
    }
    return {};
  });
  try {
    let completed = false;
    const resumed = client.resumeInterrupted(CHAT, "resume-1").then((value) => {
      completed = true;
      return value;
    });
    const prompt = await socket.nextPrompt();
    expect(gestures).toEqual([
      { intent: { method: "session/prompt", params: { promptId: "resume-1", sessionId: CHAT } } },
    ]);
    expect(prompt.params.sessionId).toBe(CHAT);
    expect(prompt.params.prompt).toEqual([]);
    expect(promptMeta(prompt)).toMatchObject({ acpmux: { promptId: "resume-1" }, cmuxGesture: "resume-ticket" });
    expect(client.swapHold()).toBe("composer.send-untaken");
    expect(snapshots.flatMap((snapshot) => snapshot.rows).filter((row) => row.kind === "user")).toEqual([]);

    socket.accept(prompt);
    expect(client.swapHold()).toBeNull();
    expect(completed).toBe(false);
    socket.reply(prompt, { stopReason: "end_turn" });
    expect(await resumed).toBe(CHAT);
    expect(snapshots.flatMap((snapshot) => snapshot.rows).filter((row) => row.kind === "user")).toEqual([]);
  } finally {
    setNativeHost(undefined);
    client.close();
  }
});

test("a refused Resume leaves no empty failed prompt or page hold", async () => {
  const { client, socket, snapshots } = await connect();
  try {
    const resumed = client.resumeInterrupted(CHAT, "resume-refused", "ticket");
    const rejected = resumed.catch((error: unknown) => error);
    const prompt = await socket.nextPrompt();
    socket.refuse(prompt);
    expect(await rejected).toMatchObject({ message: "Resume was refused", sendNoticed: true });
    expect(client.swapHold()).toBeNull();
    expect(snapshots.flatMap((snapshot) => snapshot.rows).filter((row) => row.kind === "user")).toEqual([]);
  } finally {
    client.close();
  }
});

test("an unreviewed continuation blocks Resume before a prompt is dispatched", async () => {
  const enforcement = { policy: "default", label: "native_policy", isolation: "unverified", detail: null } as const;
  const handoff: Handoff = {
    handoffId: "handoff-review",
    handoffKey: "review-key",
    state: "draft",
    revision: 1,
    source: {
      sessionId: "source-chat",
      harness: "claude",
      cwd: "/home/dev/project",
      coverage: [],
      enforcement,
      seq: 1,
    },
    target: { sessionId: CHAT, harness: "codex", cwd: "/home/dev/project", coverage: [], enforcement },
    capsule: {
      text: "Review this continuation first.",
      maxBytes: 65536,
      context: { fromSeq: 0, toSeq: 1, truncated: false, bytes: 31, totalBytes: 31 },
      checkpoint: null,
      memoryRefs: [],
    },
    promptId: null,
    turnId: null,
    createdAt: "2026-11-13T00:00:00Z",
    updatedAt: "2026-11-13T00:00:00Z",
  };
  const { client, socket, snapshots } = await connect(handoff);
  try {
    await expect(client.resumeInterrupted(CHAT, "resume-unreviewed", "ticket")).rejects.toThrow(
      translate("error.reviewContinuation"),
    );
    expect(socket.sent.some((request) => request.method === HANDOFF_OPS.get)).toBe(true);
    expect(client.handoff.state.record?.handoffId).toBe(handoff.handoffId);
    expect(socket.sent.filter((request) => request.method === "session/prompt")).toEqual([]);
    expect(client.swapHold()).toBeNull();
    expect(snapshots.flatMap((snapshot) => snapshot.rows).filter((row) => row.kind === "user")).toEqual([]);
  } finally {
    client.close();
  }
});
