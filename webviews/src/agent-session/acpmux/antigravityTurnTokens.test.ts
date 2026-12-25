// Antigravity live turn token counter (`turnTokens` / `turnTokenSplit`) from `_meta.antigravity.turnUsage`
// and fallback `_meta.antigravity.usage`, using cumulative `Math.max` so repeated updates never double-count.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "./model";
import { antigravityOutputTokens, antigravityTokenSplit, antigravityTurnUsage, maxSplit } from "./tokenSplit";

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

type Daemon = {
  emit: (target: string, step: unknown, at?: number) => void;
  touch: (target: string, fields: Record<string, unknown>, moved?: boolean) => void;
};

test("antigravityTurnUsage reads _meta.antigravity.turnUsage and falls back to _meta.antigravity.usage", () => {
  expect(
    antigravityTurnUsage({
      _meta: { antigravity: { turnUsage: { outputTokens: 120 }, usage: { outputTokens: 90 } } },
    }),
  ).toEqual({ outputTokens: 120 });
  expect(
    antigravityTurnUsage({
      _meta: { antigravity: { usage: { outputTokens: 90 } } },
    }),
  ).toEqual({ outputTokens: 90 });
  expect(antigravityTurnUsage({ _meta: { antigravity: { turnUsage: null, usage: { outputTokens: 55 } } } })).toEqual({
    outputTokens: 55,
  });
  expect(antigravityTurnUsage({ _meta: { antigravity: {} } })).toBeUndefined();
});

test("antigravityOutputTokens and antigravityTokenSplit match hub/turn_usage.rs field conventions", () => {
  const ag = {
    inputTokens: 48_000,
    outputTokens: 2_500,
    cachedReadTokens: 40_000,
    contextTokens: 62_000,
    modelCalls: 3,
  };
  const output = antigravityOutputTokens(ag);
  expect(output).toBe(2_500);
  expect(antigravityTokenSplit({ used: 50_000 }, ag, output)).toEqual({
    output: 2_500,
    input: 8_000,
    cacheRead: 40_000,
    cacheWrite: 0,
    context: 62_000,
    calls: 3,
  });

  // Fallback output from totalTokens - inputTokens, and fresh input when totalTokens covers cached too.
  const freshAg = {
    input_tokens: 5_000,
    total_tokens: 26_000,
    cache_read_input_tokens: 20_000,
    thoughtTokens: 500,
  };
  expect(antigravityOutputTokens(freshAg)).toBe(21_000);
  expect(
    antigravityTokenSplit(
      { used: 25_000 },
      { inputTokens: 5_000, outputTokens: 1_000, cachedReadTokens: 20_000, totalTokens: 26_000 },
      1_000,
    ),
  ).toEqual({
    output: 1_000,
    input: 5_000,
    cacheRead: 20_000,
    cacheWrite: 0,
    context: 25_000,
  });

  // maxSplit keeps cumulative counters monotonic while taking the newest context occupancy.
  expect(
    maxSplit(
      { output: 2_500, input: 8_000, cacheRead: 40_000, cacheWrite: 0, context: 820_000, calls: 3 },
      { output: 2_500, input: 8_000, cacheRead: 40_000, cacheWrite: 0, context: 62_000, calls: 3 },
    ),
  ).toEqual({
    output: 2_500,
    input: 8_000,
    cacheRead: 40_000,
    cacheWrite: 0,
    context: 62_000,
    calls: 3,
  });
});

test("AcpmuxDirectClient shows live Antigravity turnTokens and turnTokenSplit without double-counting", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  let shown: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const until = async (check: () => boolean) => {
    while (!check()) await new Promise<void>((resolve) => wakes.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  const id = mockHost.sessionId!;
  let marker = 0;
  const flush = async () => {
    const text = `ag-tokens-barrier-${++marker}`;
    daemon.emit(id, { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } });
    await until(() => Boolean(shown?.rows.some((row) => row.text?.includes(text))));
  };
  try {
    await until(() => shown?.summary !== undefined);
    daemon.touch(id, { status: "running", harness: "antigravity", family: "antigravity", turn: { turnId: "ag-1" } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId: "ag-1" } });
    await flush();
    expect(shown!.turnTokens).toBeUndefined();

    // First Antigravity usage_update with _meta.antigravity.turnUsage populates live turn tokens.
    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 12_000,
        size: 1_000_000,
        _meta: {
          antigravity: {
            turnUsage: { inputTokens: 12_000, outputTokens: 250, cachedReadTokens: 8_000 },
          },
        },
      },
    });
    await until(() => shown!.turnTokens === 250);
    expect(shown!.turnTokenSplit).toEqual({
      output: 250,
      input: 4_000,
      cacheRead: 8_000,
      cacheWrite: 0,
      context: 12_000,
    });

    // Repeated identical turnUsage must NOT double-count.
    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 12_000,
        size: 1_000_000,
        _meta: {
          antigravity: {
            turnUsage: { inputTokens: 12_000, outputTokens: 250, cachedReadTokens: 8_000 },
          },
        },
      },
    });
    await flush();
    expect(shown!.turnTokens).toBe(250);
    expect(shown!.turnTokenSplit).toEqual({
      output: 250,
      input: 4_000,
      cacheRead: 8_000,
      cacheWrite: 0,
      context: 12_000,
    });

    // Cumulative step 2 grows output/input/cacheRead and updates context (even if context shrinks after compaction).
    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 9_000,
        size: 1_000_000,
        _meta: {
          antigravity: {
            turnUsage: {
              inputTokens: 48_000,
              outputTokens: 2_500,
              cachedReadTokens: 40_000,
              contextTokens: 9_000,
              modelCalls: 3,
            },
          },
        },
      },
    });
    await until(() => shown!.turnTokens === 2_500);
    expect(shown!.turnTokenSplit).toEqual({
      output: 2_500,
      input: 8_000,
      cacheRead: 40_000,
      cacheWrite: 0,
      context: 9_000,
      calls: 3,
    });

    // Turn end resets live turnTokens and post-turn usage_update does not resurrect them.
    daemon.emit(id, { mux: "turn_end", msg: { turnId: "ag-1", stopReason: "end_turn" } });
    daemon.emit(id, { mux: "turn_result", msg: { turnId: "ag-1", status: "completed" } });
    daemon.touch(id, { status: "ready", turn: null });
    await until(() => !shown!.isWorking);
    expect(shown!.turnTokens).toBeUndefined();
    expect(shown!.turnTokenSplit).toBeUndefined();
    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 9_000,
        size: 1_000_000,
        _meta: { antigravity: { turnUsage: { inputTokens: 48_000, outputTokens: 2_500 } } },
      },
    });
    await flush();
    expect(shown!.turnTokens).toBeUndefined();

    // Next turn using _meta.antigravity.usage fallback starts fresh and reports live tokens.
    daemon.touch(id, { status: "running", turn: { turnId: "ag-2" } });
    daemon.emit(id, { mux: "turn_started", msg: { turnId: "ag-2" } });
    await flush();
    expect(shown!.turnTokens).toBeUndefined();

    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 15_000,
        size: 1_000_000,
        _meta: { antigravity: { usage: { inputTokens: 15_000, outputTokens: 410 } } },
      },
    });
    await until(() => shown!.turnTokens === 410);
    expect(shown!.turnTokenSplit).toEqual({
      output: 410,
      input: 15_000,
      cacheRead: 0,
      cacheWrite: 0,
      context: 15_000,
    });

    // Output-only update still raises turnTokens and clears split; a later complete update recovers split.
    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 16_000,
        size: 1_000_000,
        _meta: { antigravity: { turnUsage: { outputTokens: 600 } } },
      },
    });
    await until(() => shown!.turnTokens === 600);
    expect(shown!.turnTokenSplit).toBeUndefined();

    daemon.emit(id, {
      update: {
        sessionUpdate: "usage_update",
        used: 17_000,
        size: 1_000_000,
        _meta: { antigravity: { turnUsage: { inputTokens: 17_000, outputTokens: 750 } } },
      },
    });
    await until(() => shown!.turnTokens === 750);
    expect(shown!.turnTokenSplit).toEqual({
      output: 750,
      input: 17_000,
      cacheRead: 0,
      cacheWrite: 0,
      context: 17_000,
    });
  } finally {
    client.close();
  }
});
