// l10n-allow-file: test fixture prompts and snapshots, not shipped UI.
// Initial model prefill / reasoning routinely spends 15–28 s before emitting a first chunk, and
// hibernated sessions may spend 5–23 s resuming locally before `session/prompt` is sent. Keep
// initial prefill calm "Thinking" until FIRST_REPLY_SILENT_MS (30 s), keep mid-turn silence
// responsive at SILENT_MS (10 s), and surface a truthful agent-resume wait while acpmux wakes the
// local agent process before `turn_started`.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { Thinking } from "./Thinking";
import { FIRST_REPLY_SILENT_MS, SILENT_MS, silentThresholdMs } from "./thinkingModel";
import { liveClock, turnView } from "./turns";
import { ThinkingVerbsContext } from "./thinkingVerbs";
import { settleReact } from "../../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element"]) saved.set(key, scope[key]);

beforeAll(() => {
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
  });
});

afterEach(() => {
  delete globalThis.cmuxExperiments;
});

afterAll(async () => {
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  dom.window.close();
});

const T0 = 1_800_000_000_000;
const words = (html: string) =>
  html
    .replace(/<[^>]+>/g, " ")
    .replace(/&#x27;/g, "'")
    .replace(/\s+/g, " ")
    .trim();

const draw = (line: AcpmuxRow, at: number) =>
  words(
    renderToStaticMarkup(
      <ThinkingVerbsContext.Provider value={["Thinking"]}>
        <Thinking
          since={line.untimed ? undefined : line.at}
          untimed={line.untimed}
          turnTotal={line.turnTotal}
          phaseAt={line.phaseAt}
          heardAt={line.heardAt}
          heardKey={line.heardKey}
          liveWait={line.liveWait}
          now={() => at}
        />
      </ThinkingVerbsContext.Provider>,
    ),
  );

test("silentThresholdMs gives first-reply waits 30s and keeps mid-turn and resume waits at 10s", () => {
  expect(FIRST_REPLY_SILENT_MS).toBe(30_000);
  expect(SILENT_MS).toBe(10_000);
  expect(silentThresholdMs({ kind: "prompt" })).toBe(FIRST_REPLY_SILENT_MS);
  expect(silentThresholdMs({ kind: "message", from: "worker" })).toBe(FIRST_REPLY_SILENT_MS);
  expect(silentThresholdMs({ kind: "resuming" })).toBe(SILENT_MS);
  expect(silentThresholdMs({ kind: "step", step: "Read App.tsx" })).toBe(SILENT_MS);
  expect(silentThresholdMs({ kind: "queued" })).toBe(SILENT_MS);
  expect(silentThresholdMs({ kind: "next" })).toBe(SILENT_MS);
  expect(silentThresholdMs(undefined)).toBe(SILENT_MS);
});

test("initial prefill stays calm Thinking through 28s, then flips to Waiting on the model's first reply at 30s", () => {
  const user: AcpmuxRow = { id: "u1", kind: "user", version: 1, at: T0, text: "Inspect the logs" };
  const line = turnView([user], new Set(), { now: T0, working: true, turnStartedAtMs: T0 }).at(-1)!;
  expect(line.liveWait).toEqual({ kind: "prompt" });
  expect(draw(line, T0 + 12_000)).toBe("Thinking");
  expect(draw(line, T0 + 24_000)).toBe("Thinking");
  expect(draw(line, T0 + 28_000)).toBe("Thinking");
  expect(draw(line, T0 + 30_000)).toBe("Waiting on the model's first reply 30s");
});

test("waking a hibernated agent stays Thinking for fast wakes, then names agent resume instead of blaming the model", () => {
  const user: AcpmuxRow = { id: "u1", kind: "user", version: 1, at: T0, text: "Continue" };
  const waking = turnView([user], new Set(), { now: T0, working: true, wakingAgent: true }).at(-1)!;
  expect(waking.liveWait).toEqual({ kind: "resuming" });
  // Fast wake (<10 s): calm Thinking, no start-label flicker.
  expect(draw(waking, T0 + 4_000)).toBe("Thinking");
  // Slow local resume (>=10 s): truthful agent-resume wait, never "Waiting on the model's first reply".
  expect(draw(waking, T0 + 15_000)).toBe("Waiting for the agent to resume 15s");
  expect(draw(waking, T0 + 15_000)).not.toContain("model");

  // Once `turn_started` arrives at T0 + 23s, wakingAgent clears and the first-reply clock starts from turnStartedAtMs.
  const startedAt = T0 + 23_000;
  const started = turnView([user], new Set(), {
    now: startedAt,
    working: true,
    turnStartedAtMs: startedAt,
    wakingAgent: false,
  }).at(-1)!;
  expect(started.liveWait).toEqual({ kind: "prompt" });
  expect(started.heardAt).toBe(startedAt);
  expect(started.heardKey).not.toBe(waking.heardKey);
  expect(draw(started, startedAt + 24_000)).toBe("Thinking");
  expect(draw(started, startedAt + 30_000)).toBe("Waiting on the model's first reply 30s");
});

test("liveClock keeps the initial thinking stretch unbroken when the first thought arrives within FIRST_REPLY_SILENT_MS", () => {
  const user: AcpmuxRow = { id: "u1", kind: "user", version: 1, at: T0, text: "Analyze" };
  const firstThought: AcpmuxRow = {
    id: "t1",
    kind: "activity",
    version: 1,
    at: T0 + 27_800,
    items: [{ kind: "thought", text: "Checking context", startedAt: T0 + 27_800, endedAt: T0 + 28_000 }],
  };
  expect(liveClock([user, firstThought], T0).phaseAt).toBe(T0);
  const lateThought: AcpmuxRow = {
    id: "t2",
    kind: "activity",
    version: 1,
    at: T0 + 35_000,
    items: [{ kind: "thought", text: "Late thought", startedAt: T0 + 35_000, endedAt: T0 + 35_500 }],
  };
  expect(liveClock([user, lateThought], T0).phaseAt).toBe(T0 + 35_000);
});

test("AcpmuxDirectClient sets wakingAgent between host_started and turn_started, then clears it on turn_started", async () => {
  const { AcpmuxDirectClient } = await import("../direct");
  const { MockAcpmuxSocket, mockHost } = await import("../mock");
  type Daemon = {
    emit: (target: string, step: unknown, at?: number) => void;
    changeSession: (target: string, fields: Record<string, unknown>) => void;
  };
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;

  let snap: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => {
      snap = next;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  try {
    while (!snap?.chatAttached) await new Promise<void>((resolve) => wakes.push(resolve));
    const base = Date.now();
    daemon.emit(mockHost.sessionId!, { mux: "user_message", msg: { text: "Check status" } }, base);
    daemon.emit(mockHost.sessionId!, { mux: "host_started", msg: { incarnation: "inc-2" } }, base + 200);
    while (!snap.isWorking || !snap.wakingAgent) await new Promise<void>((resolve) => wakes.push(resolve));
    expect(snap.isWorking).toBe(true);
    expect(snap.turnStartedAtMs).toBeUndefined();
    expect(snap.wakingAgent).toBe(true);

    daemon.emit(mockHost.sessionId!, { mux: "resumed", msg: { level: "exact", wake: true } }, base + 22_500);
    daemon.emit(mockHost.sessionId!, { mux: "turn_started", msg: { turnId: "t-wake" } }, base + 23_000);
    while (snap.turnStartedAtMs !== base + 23_000) await new Promise<void>((resolve) => wakes.push(resolve));
    expect(snap.wakingAgent).toBeUndefined();
    expect(snap.turnStartedAtMs).toBe(base + 23_000);
  } finally {
    client.close?.();
  }
});
