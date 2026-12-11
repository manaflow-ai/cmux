// A chat whose conversation a terminal holds (Antigravity: one process at a time runs a conversation; acpmux tags
// the chat `held: terminal`) takes it back through the app: only the app can end the terminal's agent, so the
// chat's Switch to Chat and a reply run the app's Toggle Terminal and Chat (`heldTakeBack`), never acpmux's own
// take over, which would start a second process on the conversation. The chat runs it once acpmux says so.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { NativeError } from "./nativeError";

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
type Snapshot = { sessionId?: string; summary?: { watching?: string; held?: boolean } };

const agentSessionId = "11111111-2222-3333-4444-555555555555";

/// A pane on chat `held-1`, whose Antigravity conversation a terminal holds (`watched`: another watched
/// conversation). `takenBack()` is acpmux saying the chat runs its conversation again.
async function open(
  watched: { watching: string; tags: Record<string, string> } = { watching: "antigravity", tags: { held: "terminal" } },
) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { newSessionSummary } = await import("./mockFixture");
  const methods: string[] = [];
  let takenBack = () => undefined as void;
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      const held = {
        ...newSessionSummary("held-1", "~/code/cmux", Date.now()),
        ...watched,
        agentSessionId,
      };
      hooks.sessions.push(held);
      hooks.answer = async (method, params) => {
        methods.push(method);
        return answer(method, params);
      };
      takenBack = () => {
        const session = { ...held, watching: null, tags: {} };
        hooks.sessions.splice(hooks.sessions.indexOf(held), 1, session);
        hooks.deliver({ jsonrpc: "2.0", method: "_acpmux/session_changed", params: { kind: "updated", session } });
      };
    }
  }
  let snapshot: Snapshot = {};
  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: "held-1" },
    (next) => (snapshot = next as Snapshot),
    undefined,
    () => new Held() as unknown as WebSocket,
  );
  await settle(() => snapshot.sessionId === "held-1" && snapshot.summary?.watching === watched.watching);
  return { client, methods, now: () => snapshot, takenBack: () => takenBack() };
}

test("a held chat takes its conversation back through the app, and runs it once acpmux says so", async () => {
  const { client, methods, now, takenBack } = await open();
  try {
    // The pane reads the snapshot, which carries no tags: it says the chat is held itself, so the banner is
    // "Running in a terminal" with Switch to Chat and a reply takes the conversation back.
    expect(now().summary?.held).toBe(true);
    const asked: string[] = [];
    client.heldTakeBack = async (session) => void asked.push(session);
    let taken: boolean | undefined;
    void client.takeOver().then((answer) => (taken = answer));
    await settle(() => asked.length > 0);
    expect(asked).toEqual(["held-1"]);
    // The app asked: the chat still only shows the conversation, so the take over has no answer yet.
    await settle(() => false);
    expect(taken).toBeUndefined();
    takenBack();
    await settle(() => taken !== undefined);
    expect(taken).toBe(true);
    expect(now().summary?.watching ?? undefined).toBeUndefined();
    expect(now().summary?.held ?? false).toBe(false);
    // acpmux's own take over never ran: it would start a second process on the conversation.
    expect(methods).not.toContain("_acpmux/watch_take_over");
  } finally {
    client.close?.();
  }
});

test("a take back the app refuses says the app's reason and leaves the chat as it was", async () => {
  const { client, methods, now } = await open();
  try {
    const said: string[] = [];
    client.toastSink = (text) => void said.push(text);
    client.heldTakeBack = () =>
      Promise.reject(
        new NativeError({
          code: "unavailable",
          details: { reason: "Quit the agent in the terminal, then switch again." },
        }),
      );
    expect(await client.takeOver()).toBe(false);
    expect(said).toEqual(["Quit the agent in the terminal, then switch again."]);
    expect(now().summary?.watching).toBe("antigravity");
    expect(methods).not.toContain("_acpmux/watch_take_over");
  } finally {
    client.close?.();
  }
});

test("outside the app a held chat keeps acpmux's own take over", async () => {
  const { client, methods } = await open();
  try {
    await client.takeOver();
    expect(methods).toContain("_acpmux/watch_take_over");
  } finally {
    client.close?.();
  }
});

test("a chat that follows a terminal of this app takes over through the app", async () => {
  const { client, methods, now, takenBack } = await open({ watching: "claude", tags: {} });
  try {
    expect(now().summary?.held ?? false).toBe(false);
    const asked: string[] = [];
    client.terminalRunsHere = async () => true;
    client.heldTakeBack = async (session) => void asked.push(session);
    let taken: boolean | undefined;
    void client.takeOver().then((answer) => (taken = answer));
    await settle(() => asked.length > 0);
    expect(asked).toEqual(["held-1"]);
    takenBack();
    await settle(() => taken !== undefined);
    expect(taken).toBe(true);
    // The app ended the terminal's agent: acpmux's own take over, which is refused while it runs, never ran.
    expect(methods).not.toContain("_acpmux/watch_take_over");
  } finally {
    client.close?.();
  }
});

test("a watched conversation no terminal of this app runs keeps acpmux's own take over", async () => {
  const { client, methods } = await open({ watching: "claude", tags: {} });
  try {
    const asked: string[] = [];
    client.terminalRunsHere = async () => false;
    client.heldTakeBack = async (session) => void asked.push(session);
    await client.takeOver();
    expect(asked).toEqual([]);
    expect(methods).toContain("_acpmux/watch_take_over");
  } finally {
    client.close?.();
  }
});
