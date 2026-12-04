// Opening a past Claude Code chat showed the loading state until `session/new` answered, which
// waits for the `claude` process to start and take its settings (1.7 to 2.4 s measured). The chat's
// past needs none of that: acpmux writes it first and tells the connection that adopts
// (`_acpmux/adopt_shown`), and the pane selects the chat then. `session/new` still decides whether
// the tab keeps it.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

const settle = async (done: () => boolean) => {
  for (let tries = 0; tries < 500 && !done(); tries += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

type Hooks = {
  answer: (method: string, params: any) => Promise<unknown>;
  deliver: (message: unknown) => void;
  sessions: Record<string, unknown>[];
};
type Snapshot = { sessionId?: string; rows?: { kind: string; text?: string }[] };

const agentSessionId = "11111111-2222-3333-4444-555555555555";
const adopt = { harness: "claude", agentSessionId };

/// A daemon that adopts the chat as `adopted-1`. With `early` it says the chat is shown before its
/// start is done; the start ends when `start` settles (a rejection is a failed start, which removes
/// the session first, as acpmux does).
async function open({ early, start }: { early: boolean; start: Promise<void> }) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { newSessionSummary } = await import("./mockFixture");
  const methods: string[] = [];
  let other = "";
  class Adopting extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      const changed = (kind: string, session: Record<string, unknown>) =>
        hooks.deliver({ jsonrpc: "2.0", method: "_acpmux/session_changed", params: { kind, session } });
      if (!hooks.sessions.length) {
        const session = newSessionSummary("other-1", "~/code/cmux", Date.now());
        hooks.sessions.push(session);
        changed("created", session);
      }
      other = String(hooks.sessions[0]!.sessionId);
      hooks.answer = async (method, params) => {
        methods.push(`${method}${params?.sessionId ? `:${params.sessionId}` : ""}`);
        if (method !== "session/new") return answer(method, params);
        const session = { ...newSessionSummary("adopted-1", "~/code/cmux", Date.now()), agentSessionId };
        hooks.sessions.push(session);
        changed("created", session);
        if (early)
          hooks.deliver({
            jsonrpc: "2.0",
            method: "_acpmux/adopt_shown",
            params: { sessionId: "adopted-1", harness: "claude", agentSessionId },
          });
        try {
          await start;
        } catch (error) {
          hooks.sessions.splice(hooks.sessions.indexOf(session), 1);
          changed("purged", session);
          throw error;
        }
        return { sessionId: "adopted-1", _meta: { acpmux: { agentSessionId } } };
      };
    }
  }
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: undefined, newSession: true },
    (next) => (snapshot = next as Snapshot),
    undefined,
    () => new Adopting() as unknown as WebSocket,
  );
  const attaches = () => methods.filter((method) => method === "_acpmux/attach:adopted-1").length;
  return { client, methods, attaches, other: () => other, now: () => snapshot };
}

function gate() {
  let release = () => undefined as void;
  let fail = (_error: unknown) => undefined as void;
  const start = new Promise<void>((resolve, reject) => {
    release = resolve;
    fail = reject;
  });
  start.catch(() => undefined);
  return { start, release, fail };
}

test("an adopted chat draws while its harness still starts, and the tab keeps it once the start answers", async () => {
  const { start, release } = gate();
  const { client, attaches, now } = await open({ early: true, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => now().sessionId === "adopted-1" && attaches() === 1);
    // On screen with `session/new` still open: the tab does not keep a chat whose start may fail.
    expect(now().sessionId).toBe("adopted-1");
    expect(client.adopted).toBeUndefined();
    release();
    expect(await resumed).toBe("adopted-1");
    await settle(() => false);
    expect(now().sessionId).toBe("adopted-1");
    // The early select is the only one: no second attach redraws the chat.
    expect(attaches()).toBe(1);
  } finally {
    client.close?.();
  }
});

test("the pane's own second select of the chat drawn early is no move: the tab keeps it", async () => {
  const { start, release } = gate();
  const { client, attaches, now } = await open({ early: true, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => now().sessionId === "adopted-1" && attaches() === 1);
    // What a fallen store sub does (`chatRows.fell`): the same chat is selected again.
    await client.select("adopted-1");
    release();
    expect(await resumed).toBe("adopted-1");
    expect(client.adopted).toBe("adopted-1");
    expect(now().sessionId).toBe("adopted-1");
  } finally {
    client.close?.();
  }
});

test("a daemon that sends no early word opens the adopted chat when the start answers", async () => {
  const { start, release } = gate();
  const { client, attaches, now } = await open({ early: false, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => false);
    expect(now().sessionId).not.toBe("adopted-1");
    release();
    expect(await resumed).toBe("adopted-1");
    expect(now().sessionId).toBe("adopted-1");
    expect(attaches()).toBe(1);
  } finally {
    client.close?.();
  }
});

test("a start that fails after the early draw empties the pane and says why, in no other chat", async () => {
  const { start, fail } = gate();
  const { client, other, now } = await open({ early: true, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => now().sessionId === "adopted-1");
    fail(Object.assign(new Error("claude did not start"), { data: { reason: "spawn.failed" } }));
    expect(await resumed).toBeUndefined();
    await settle(() => false);
    expect(now().sessionId).toBeUndefined();
    expect(now().sessionId).not.toBe(other());
    expect((now().rows ?? []).filter((row) => row.kind === "notice")).toHaveLength(1);
  } finally {
    client.close?.();
  }
});

test("a person who moved on after the early draw keeps their chat, and the tab does not keep the adopted one", async () => {
  const { start, release } = gate();
  const { client, other, now } = await open({ early: true, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => now().sessionId === "adopted-1");
    await client.select(other());
    release();
    expect(await resumed).toBeUndefined();
    await settle(() => false);
    expect(now().sessionId).toBe(other());
    expect(client.adopted).toBeUndefined();
    expect((now().rows ?? []).filter((row) => row.kind === "notice")).toHaveLength(0);
  } finally {
    client.close?.();
  }
});

test("a start that fails after the person moved on leaves no notice in their chat", async () => {
  const { start, fail } = gate();
  const { client, other, now } = await open({ early: true, start });
  try {
    const resumed = client.resume(adopt);
    await settle(() => now().sessionId === "adopted-1");
    await client.select(other());
    fail(Object.assign(new Error("claude did not start"), { data: { reason: "spawn.failed" } }));
    await resumed;
    await settle(() => false);
    expect(now().sessionId).toBe(other());
    expect((now().rows ?? []).filter((row) => row.kind === "notice")).toHaveLength(0);
  } finally {
    client.close?.();
  }
});
