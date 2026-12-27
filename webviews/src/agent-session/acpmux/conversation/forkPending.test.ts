// l10n-allow-file: synthetic relay fixtures, not shipped UI.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { ModelSwitch } from "../model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = new Map(["window", "document"].map((key) => [key, { had: key in scope, value: scope[key] }]));
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const [key, previous] of saved) {
    if (previous.had) scope[key] = previous.value;
    else delete scope[key];
  }
  dom.window.close();
});

type Row = { id: string; kind: string; text?: string; modelSwitch?: ModelSwitch };
type Shown = { rows: Row[]; forkPending?: { since: number } };

/// A client whose fork waits for `answer`, and every request it sent besides.
async function forkingClient() {
  const { AcpmuxDirectClient } = await import("../direct");
  const { MockAcpmuxSocket, mockHost } = await import("../mock");
  const { FORK_OP } = await import("../operations");
  const shown: Shown = { rows: [] };
  const relay = new MockAcpmuxSocket(() => Promise.resolve());
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      if ((snapshot as { type?: string }).type !== "snapshot") return;
      const next = snapshot as unknown as Shown;
      shown.rows = next.rows;
      shown.forkPending = next.forkPending;
    },
    undefined,
    () => relay as unknown as WebSocket,
  );
  const answers: { resolve(value: unknown): void; reject(error: Error): void }[] = [];
  const sent: { method: string; params: any }[] = [];
  const internals = client as unknown as {
    canFork: boolean;
    selectedSessionId?: string;
    request(method: string, params: unknown): Promise<unknown>;
  };
  internals.canFork = true;
  internals.selectedSessionId = "chat-1";
  internals.request = (method, params) => {
    sent.push({ method, params });
    return method === FORK_OP
      ? new Promise((resolve, reject) => answers.push({ resolve, reject }))
      : Promise.resolve(undefined);
  };
  return { client, shown, answers, sent };
}

// Fork Conversation (to a new workspace, a split, a tab): the pane shows its pending line from the
// click until acpmux answers, so a slow fork never looks like nothing happened (NIGHTLY
// 2026-10-29), and the line is gone once the fork opens. The transcript gets no row for it (Leo,
// 2026-11-06: "forking text is weird").
test("a Fork Conversation shows the pending line, not a transcript row, until the fork answers", async () => {
  const { client, shown, answers } = await forkingClient();
  try {
    const forked = client.fork("live", undefined, true);
    await Promise.resolve();
    expect(shown.forkPending?.since).toBeNumber();
    expect(shown.rows.some((row) => row.kind === "notice")).toBe(false);
    answers[0]!.resolve({ sessionId: "fork-1" });
    expect(await forked).toBe("fork-1");
    expect(shown.forkPending).toBeUndefined();
  } finally {
    client.close();
  }
});

// The line and its Cancel belong to the chat being forked: another chat opened meanwhile shows
// neither, and going back shows them again (review of #36979).
test("a pending fork's line shows only in the chat it forks", async () => {
  const { client, shown, answers } = await forkingClient();
  const internals = client as unknown as { selectedSessionId?: string; emit(): void };
  try {
    const forked = client.fork("live", undefined, true);
    await Promise.resolve();
    expect(shown.forkPending).toBeDefined();
    internals.selectedSessionId = "chat-2";
    internals.emit();
    expect(shown.forkPending).toBeUndefined();
    internals.selectedSessionId = "chat-1";
    internals.emit();
    expect(shown.forkPending).toBeDefined();
    answers[0]!.resolve({ sessionId: "fork-1" });
    await forked;
  } finally {
    client.close();
  }
});

// "i shuold be able to cancel a fork probably" (Leo, 2026-11-06): Cancel hides the line at once,
// the fork's answer opens nothing, and the fork acpmux made is taken back whole.
test("Cancel on a pending fork opens nothing and takes the fork back", async () => {
  const { client, shown, answers, sent } = await forkingClient();
  try {
    const forked = client.fork("live", undefined, true);
    await Promise.resolve();
    const token = sent[0]!.params.cancelToken;
    expect(token).toBeString();
    client.cancelFork();
    expect(shown.forkPending).toBeUndefined();
    // Sent at once, while acpmux still makes the fork: it stops there (review of #36979).
    const stop = sent.filter((call) => call.method === "_acpmux/kill");
    expect(stop.map((call) => call.params)).toEqual([{ sessionId: "chat-1", cancelFork: true, cancelToken: token }]);
    answers[0]!.resolve({ sessionId: "fork-1" });
    expect(await forked).toBeUndefined();
    // A fork it answered with all the same is taken back.
    const kill = sent.filter((call) => call.method === "_acpmux/kill").at(-1);
    expect(kill?.params).toEqual({ sessionId: "fork-1", purge: true, cancelFork: true });
    // The next fork is a fork again.
    const again = client.fork("live", undefined, true);
    await Promise.resolve();
    expect(shown.forkPending).toBeDefined();
    answers[1]!.resolve({ sessionId: "fork-2" });
    expect(await again).toBe("fork-2");
  } finally {
    client.close();
  }
});

// A fork that fails after its Cancel says nothing: the person already took it back.
test("a cancelled fork that fails adds no failure notice", async () => {
  const { client, shown, answers } = await forkingClient();
  try {
    const forked = client.fork("live", undefined, true);
    await Promise.resolve();
    client.cancelFork();
    answers[0]!.reject(new Error("boom"));
    expect(await forked).toBeUndefined();
    expect(shown.rows.some((row) => row.kind === "notice")).toBe(false);
  } finally {
    client.close();
  }
});

// "where did the forked chat even go??? what does it even have???" (Leo, 2026-11-06): the fork's
// transcript says where the chat's history ends and its own begins, and which chat that was.
test("a fork's transcript names the chat its history above came from", async () => {
  const { client, shown } = await forkingClient();
  const internals = client as unknown as {
    sessions: Record<string, unknown>[];
    reduce(event: Record<string, unknown>): void;
    snapshot(): void;
  };
  try {
    internals.sessions = [{ sessionId: "chat-0", name: "release-fix", title: "Release asset step" }];
    const forked = (parentId: string, seq: number) => ({
      seq,
      at: seq,
      dir: "mux",
      kind: "forked",
      msg: { parentId, forkSeq: seq - 1 },
    });
    internals.reduce(forked("chat-0", 40));
    internals.reduce(forked("gone", 41));
    internals.snapshot();
    const lines = shown.rows.filter((row) => row.id.startsWith("forked-from-")).map((row) => row.text);
    expect(lines).toEqual([
      "Forked from release-fix. Everything above is from that chat.",
      "Forked from another chat. Everything above is from that chat.",
    ]);
  } finally {
    client.close();
  }
});

// The model menu's switch onto another harness read "Forked from <chat>. This fork starts from the
// chat's transcript." The person's switch (acpmux marks it `switch`) is one Switched models line with
// each side's harness and model; an agent's fork onto another harness keeps Forked from.
test("the person's model switch reads as one switched-models line, an agent's fork as forked from", async () => {
  const { client, shown } = await forkingClient();
  const internals = client as unknown as {
    sessions: Record<string, unknown>[];
    reduce(event: Record<string, unknown>): void;
    snapshot(): void;
  };
  try {
    internals.sessions = [{ sessionId: "chat-0", name: "release-fix", title: "Release asset step", harness: "claude" }];
    const onto = (seq: number, extra: Record<string, unknown>) => ({
      seq,
      at: seq,
      dir: "mux",
      kind: "forked",
      msg: {
        parentId: "chat-0",
        forkSeq: seq - 1,
        from: "transcript",
        fromHarness: "claude",
        harness: "codex",
        ...extra,
      },
    });
    internals.reduce(onto(50, { switch: true, fromModel: "claude-opus-5-5" }));
    internals.reduce(onto(51, {}));
    internals.snapshot();
    const switched = shown.rows.find((row) => row.id === "forked-from-50");
    expect(switched?.modelSwitch).toEqual({
      from: { harness: "claude", model: "claude-opus-5-5" },
      to: { harness: "codex" },
    });
    expect(shown.rows.find((row) => row.id === "forked-from-51")?.modelSwitch).toBeUndefined();
    expect(shown.rows.find((row) => row.id === "forked-from-51")?.text).toBe(
      "Forked from release-fix. Everything above is from that chat.",
    );
  } finally {
    client.close();
  }
});

// A fork acpmux refuses is feedback on the click: a toast in the pane (toastSink), never a
// transcript row (review of #37629, F1).
test("a failed fork says so in a toast, not a transcript row", async () => {
  const { client, shown, answers } = await forkingClient();
  const toasts: [string, string | undefined][] = [];
  client.toastSink = (text, kind) => toasts.push([text, kind]);
  const warn = console.warn;
  console.warn = () => undefined;
  try {
    const forked = client.fork("live", undefined, true);
    await Promise.resolve();
    answers[0]!.reject(new Error("the chat has no finished turn"));
    expect(await forked).toBeUndefined();
    expect(shown.rows.some((row) => row.kind === "notice")).toBe(false);
    // Plain words, drawn as an error; acpmux's own text goes to the log (audit 2026-11-12).
    const { translate } = await import("../i18n");
    expect(toasts).toEqual([[translate("notice.forkFailed"), "error"]]);
  } finally {
    console.warn = warn;
    client.close();
  }
});

// A model switch in a started chat (Leo 2026-11-11: "if i switch to a different model in a chat, it
// should just be able to seamlesly within the same pane do stuff and stop asking so much
// nonsense"): the client forks the whole chat onto the picked harness and model, shows the pending
// line while acpmux starts the target harness, and opens the fork in this pane; a refusal or Cancel
// rejects, so the composer keeps the message.
test("forkTo forks the chat live onto the picked harness and model, shows pending, and opens it here", async () => {
  const { client, shown, answers, sent } = await forkingClient();
  const opened: string[] = [];
  (client as unknown as { select(id: string): Promise<string> }).select = async (id) => {
    opened.push(id);
    (client as unknown as { selectedSessionId: string }).selectedSessionId = id;
    return id;
  };
  try {
    const forked = client.forkTo({ harness: "codex", model: "gpt-6" });
    await Promise.resolve();
    expect(shown.forkPending?.since).toBeNumber();
    expect(sent[0]).toEqual({
      method: "acp.session.fork",
      params: { sessionId: "chat-1", live: true, harness: "codex", model: "gpt-6", cancelToken: expect.any(String) },
    });
    answers[0]!.resolve({ sessionId: "fork-1" });
    expect(await forked).toBe("fork-1");
    expect(shown.forkPending).toBeUndefined();
    expect(opened).toEqual(["fork-1"]);

    const refused = client.forkTo({ harness: "claude" });
    await Promise.resolve();
    expect(shown.forkPending?.since).toBeNumber();
    answers[1]!.reject(new Error("no ACP harness runs claude here"));
    await expect(refused).rejects.toThrow("no ACP harness runs claude here");
    expect(shown.forkPending).toBeUndefined();
  } finally {
    client.close();
  }
});

test("Cancel on a pending model-switch fork rejects and takes the fork back", async () => {
  const { client, shown, answers, sent } = await forkingClient();
  try {
    const forked = client.forkTo({ harness: "codex", model: "gpt-6" });
    await Promise.resolve();
    expect(shown.forkPending?.since).toBeNumber();
    const token = sent[0]!.params.cancelToken;
    expect(token).toBeString();
    client.cancelFork();
    expect(shown.forkPending).toBeUndefined();
    const stop = sent.filter((call) => call.method === "_acpmux/kill");
    expect(stop.map((call) => call.params)).toEqual([{ sessionId: "chat-1", cancelFork: true, cancelToken: token }]);
    answers[0]!.resolve({ sessionId: "fork-1" });
    await expect(forked).rejects.toThrow("fork cancelled");
    const kill = sent.filter((call) => call.method === "_acpmux/kill").at(-1);
    expect(kill?.params).toEqual({ sessionId: "fork-1", purge: true, cancelFork: true });
  } finally {
    client.close();
  }
});

test("forkTo hands the fork's history tail to this page before selecting it", async () => {
  const { client, answers } = await forkingClient();
  const { keptTail } = await import("../tailCache");
  const internals = client as unknown as {
    events: { seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> }[];
    historyExhausted: boolean;
    attachedGeneration: number;
    selectionGeneration: number;
    selectedSessionId?: string;
    select(id: string): Promise<string>;
  };
  internals.events = [
    { seq: 1, at: 1000, dir: "in", kind: "user_message", msg: { text: "hello" } },
    { seq: 2, at: 1001, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
  ];
  internals.historyExhausted = true;
  internals.attachedGeneration = internals.selectionGeneration;
  let tailAtSelect: ReturnType<typeof keptTail>;
  internals.select = async (id) => {
    tailAtSelect = keptTail(id);
    internals.selectedSessionId = id;
    return id;
  };
  try {
    const forked = client.forkTo({ harness: "codex", model: "gpt-6" });
    await Promise.resolve();
    answers[0]!.resolve({
      sessionId: "fork-tail-1",
      _meta: { acpmux: { forkSeq: 2, lastSeq: 3, createdAt: 2000, harness: "codex", model: "gpt-6" } },
    });
    expect(await forked).toBe("fork-tail-1");
    expect(tailAtSelect?.events.map((e) => e.seq)).toEqual([1, 2]);
    expect(tailAtSelect?.forkedThrough).toBe(2);
    expect(tailAtSelect?.summary?.harness).toBe("codex");
  } finally {
    client.close();
  }
});

// A fork acpmux made is never dropped (fork-hammer, air-blue NIGHTLY 2026-11-22: Fork Conversation
// to New Tab made `fh-claude-gui-img-fork` and opened no tab): a fork for its own tab opens even when
// the page reselected meanwhile, and one that would open in this pane after another chat was opened
// is taken back, never left as a chat nobody sees.
test("a fork answered after the page reselected opens its own tab, or is taken back", async () => {
  const { client, answers, sent } = await forkingClient();
  const internals = client as unknown as { selectionGeneration: number };
  try {
    const own = client.fork("live", undefined, true);
    await Promise.resolve();
    internals.selectionGeneration += 1;
    answers[0]!.resolve({ sessionId: "fork-1" });
    expect(await own).toBe("fork-1");
    expect(sent.some((call) => call.method === "_acpmux/kill")).toBe(false);

    const here = client.fork(7);
    await Promise.resolve();
    internals.selectionGeneration += 1;
    answers[1]!.resolve({ sessionId: "fork-2" });
    expect(await here).toBeUndefined();
    const kill = sent.filter((call) => call.method === "_acpmux/kill").at(-1);
    expect(kill?.params).toEqual({ sessionId: "fork-2", purge: true, cancelFork: true });
  } finally {
    client.close();
  }
});

// An account with its own home continues in a fork: the chat left behind stops its turn only once the
// fork exists, so a refused fork never leaves a dead turn on the account the person is still on.
test("a confirmed switch into a fork stops the old turn after the fork is made, never when it is refused", async () => {
  const { client, answers } = await forkingClient();
  const order: string[] = [];
  const internals = client as unknown as {
    turnRunning(): boolean;
    cancel(): Promise<void>;
    select(id: string): Promise<string>;
    selectedSessionId?: string;
  };
  internals.turnRunning = () => true;
  internals.cancel = async () => void order.push(`stop ${internals.selectedSessionId}`);
  internals.select = async (id) => {
    order.push(`open ${id}`);
    internals.selectedSessionId = id;
    return id;
  };
  try {
    const refused = client.forkToAccount("chat-1", "work", true).catch((error: Error) => error.message);
    await Promise.resolve();
    answers[0]!.reject(new Error("refused"));
    expect(await refused).toBe("refused");
    expect(order).toEqual([]);

    const forked = client.forkToAccount("chat-1", "work", true);
    await Promise.resolve();
    answers[1]!.resolve({ sessionId: "fork-1" });
    expect(await forked).toBe("fork-1");
    expect(order).toEqual(["stop chat-1", "open fork-1"]);
  } finally {
    client.close();
  }
});

test("a confirmed account switch stops the turn and the work below; an idle one waits for both", async () => {
  const { client, sent } = await forkingClient();
  try {
    await client.setChatRoute("chat-1", "work");
    await client.setChatRoute("chat-1", null, true);
    expect(sent).toEqual([
      {
        method: "_acpmux/chat/route.set",
        params: { sessionId: "chat-1", routeId: "work", when: "after-turn" },
      },
      {
        method: "_acpmux/chat/route.set",
        params: { sessionId: "chat-1", routeId: null, when: "now", stopWork: true },
      },
    ]);
  } finally {
    client.close();
  }
});

test("forkToAccount forks live onto an isolated routeId (or null for built-in login) and opens it here", async () => {
  const { client, shown, answers, sent } = await forkingClient();
  const opened: string[] = [];
  (client as unknown as { select(id: string): Promise<string> }).select = async (id) => {
    opened.push(id);
    (client as unknown as { selectedSessionId: string }).selectedSessionId = id;
    return id;
  };
  try {
    const toIsolated = client.forkToAccount("chat-1", "agy-b");
    await Promise.resolve();
    expect(shown.forkPending?.since).toBeNumber();
    expect((shown.forkPending as { since: number; switching?: true } | undefined)?.switching).toBe(true);
    expect(sent[0]).toEqual({
      method: "acp.session.fork",
      params: { sessionId: "chat-1", live: true, routeId: "agy-b", cancelToken: expect.any(String) },
    });
    answers[0]!.resolve({ sessionId: "fork-agy-b" });
    expect(await toIsolated).toBe("fork-agy-b");
    expect(shown.forkPending).toBeUndefined();
    expect(opened).toEqual(["fork-agy-b"]);

    // Switching back to built-in CLI login sends explicit routeId: null.
    const toBuiltin = client.forkToAccount("fork-agy-b", null);
    await Promise.resolve();
    expect(sent[1]).toEqual({
      method: "acp.session.fork",
      params: { sessionId: "fork-agy-b", live: true, routeId: null, cancelToken: expect.any(String) },
    });
    answers[1]!.resolve({ sessionId: "fork-builtin" });
    expect(await toBuiltin).toBe("fork-builtin");
    expect(opened).toEqual(["fork-agy-b", "fork-builtin"]);

    // Every param key emitted by forkToAccount must be allowlisted in both the Rust/Swift
    // host relay policy and the webviews method contract so the relay never strips `routeId`.
    const repoRoot = join(import.meta.dir, "../../../../..");
    const policy = JSON.parse(
      readFileSync(join(repoRoot, "cmux-tui/crates/cmux-agent-pane-policy/policy.json"), "utf8"),
    ) as { known_params: Record<string, { params: string[] }> };
    const contract = JSON.parse(readFileSync(join(repoRoot, "schemas/agent-pane/methods.json"), "utf8")) as {
      methods: Record<string, { params: string[] }>;
    };
    const policyKeys = new Set(policy.known_params["acp.session.fork"]?.params ?? []);
    const contractKeys = new Set(contract.methods["acp.session.fork"]?.params ?? []);
    for (const call of sent.slice(0, 2)) {
      for (const key of Object.keys(call.params as Record<string, unknown>)) {
        expect(policyKeys.has(key)).toBe(true);
        expect(contractKeys.has(key)).toBe(true);
      }
    }
  } finally {
    client.close();
  }
});
