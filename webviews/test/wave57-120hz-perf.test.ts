import { describe, expect, test } from "bun:test";
import { agentRef } from "../src/agent-session/acpmux/conversation/sessionRefs";
import { exactPretty, inputFields, rawMembers } from "../src/agent-session/acpmux/conversation/toolInputFields";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";
import { sessionRow, wireRow } from "../src/agent-session/acpmux/inspectorModel";
import { createWorkflowAdapter } from "../src/agent-session/acpmux/summary/foldWorkflows";
import { resetToolInputCacheForTests } from "../src/agent-session/acpmux/toolInputCache";
import type { WireEntry } from "../src/agent-session/acpmux/wire";

function spyJson() {
  const realParse = JSON.parse;
  const realStringify = JSON.stringify;
  let parses = 0;
  let stringifies = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    parses += 1;
    return realParse(...args);
  }) as typeof JSON.parse;
  JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
    stringifies += 1;
    return realStringify(...args);
  }) as typeof JSON.stringify;
  return {
    get parses() {
      return parses;
    },
    get stringifies() {
      return stringifies;
    },
    reset() {
      parses = 0;
      stringifies = 0;
    },
    restore() {
      JSON.parse = realParse;
      JSON.stringify = realStringify;
    },
  };
}

describe("Wave 57 — Memoized inspector rows, zero-key-parse toolInputFields, O(A+P) foldWorkflows, and zero-URLSearchParams sessionRefs", () => {
  test("inspectorModel: wireRow and sessionRow WeakMap-memoize repeated renders across 500 entries", () => {
    const entries: WireEntry[] = Array.from({ length: 50 }, (_, i) => ({
      seq: i + 1,
      at: 1000 + i,
      dir: "in",
      kind: "notification",
      method: "session/update",
      text: JSON.stringify({ jsonrpc: "2.0", method: "session/update", params: { i } }),
      size: 64,
    }));
    const events: EventRecord[] = Array.from({ length: 50 }, (_, i) => ({
      seq: i + 1,
      at: 2000 + i,
      dir: "in",
      kind: "event",
      msg: { method: "session/update", params: { update: { sessionUpdate: "chunk" }, i } },
    })) as unknown as EventRecord[];

    const firstWire = entries.map((e) => wireRow(e));
    const firstSession = events.map((e) => sessionRow(e));

    const json = spyJson();
    try {
      for (let pass = 0; pass < 10; pass += 1) {
        const nextWire = entries.map((e) => wireRow(e));
        const nextSession = events.map((e) => sessionRow(e));
        expect(nextWire[0]).toBe(firstWire[0]);
        expect(nextSession[0]).toBe(firstSession[0]);
      }
      expect(json.parses).toBe(0);
      expect(json.stringifies).toBe(0);
    } finally {
      json.restore();
    }
  });

  test("toolInputFields: shares parseToolInputObject LRU and skips JSON.parse on JSON object keys", () => {
    resetToolInputCacheForTests();
    const json = spyJson();
    try {
      const payload = '{"alpha":"hello","beta":"world","gamma":"test","bigId":9007199254740993}';
      // 1 parse shared across inputFields + rawMembers + repeated calls!
      const fields = inputFields(payload);
      expect(fields?.length).toBe(4);
      const afterFirst = json.parses;
      expect(afterFirst).toBe(1);

      json.reset();
      for (let i = 0; i < 20; i += 1) {
        expect(inputFields(payload)?.length).toBe(4);
        expect(rawMembers(payload)?.get("bigId")).toBe("9007199254740993");
      }
      expect(json.parses).toBe(0);

      // exactPretty parses only string values (3), skipping all 4 object keys.
      json.reset();
      const pretty = exactPretty(payload);
      expect(pretty).toContain("9007199254740993");
      expect(json.parses).toBe(3);
    } finally {
      json.restore();
      resetToolInputCacheForTests();
    }
  });

  test("foldWorkflows: single-pass summarize computes phases, unassigned agents, and projected tokens accurately", () => {
    const adapt = createWorkflowAdapter();
    const node = {
      id: "wf-1",
      kind: "workflow" as const,
      name: "Release",
      state: "running",
      startedAt: 1000,
      tokens: 1000,
      agents: { started: 4, done: 2, failed: 0, queued: 0 },
      phases: [
        { index: 0, title: "Build" },
        { index: 1, title: "Verify" },
      ],
      workflowAgents: new Map([
        [0, { index: 0, label: "a0", state: "completed", phaseIndex: 0, tokens: 400 }],
        [1, { index: 1, label: "a1", state: "completed", phaseIndex: 0, tokens: 600 }],
        [2, { index: 2, label: "a2", state: "running", phaseIndex: 1 }],
        [3, { index: 3, label: "a3", state: "pending" }],
      ]),
    } as unknown as Parameters<typeof adapt>[0][number];

    const [summary] = adapt([node], "sess-1");
    expect(summary?.phases.map((p) => [p.id, p.state, p.agentIds.length])).toEqual([
      ["0", "completed", 2],
      ["1", "running", 1],
      ["unassigned", "pending", 1],
    ]);
    // avg sampled = (400 + 600) / 2 = 500; remaining = 4 - 2 = 2 -> 1000 + 500*2 = 2000
    expect(summary?.projectedTokens).toBe(2000);
  });

  test("sessionRefs: fast path parses web agent links identically without allocating URLSearchParams", () => {
    const OrigUSP = globalThis.URLSearchParams;
    let uspCalls = 0;
    globalThis.URLSearchParams = class extends OrigUSP {
      constructor(...args: ConstructorParameters<typeof OrigUSP>) {
        uspCalls += 1;
        super(...args);
      }
    } as typeof URLSearchParams;
    try {
      const full = agentRef("https://cmux.com/deeplink/agent?harness=claude&session=abc-123");
      expect(full).toEqual({
        kind: "link",
        href: "https://cmux.com/deeplink/agent?harness=claude&session=abc-123",
        query: "https://cmux.com/deeplink/agent?harness=claude&session=abc-123",
      });
      const sessionOnly = agentRef("https://cmux.com/deeplink/agent?host=mac&amp;session=sess_99");
      expect(sessionOnly?.query).toBe("sess_99");
      const opaque = agentRef("https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123");
      expect(opaque?.query).toBe("https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123");
      const dupId = agentRef("https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123&id=aid-0123456789abcdef0123");
      expect(dupId?.query).toBeUndefined();
      expect(uspCalls).toBe(0);

      // Percent-encoded links fall back cleanly to URLSearchParams.
      const encoded = agentRef("https://cmux.com/deeplink/agent?harness=claude&session=abc%2D123");
      expect(encoded?.query).toBe("https://cmux.com/deeplink/agent?harness=claude&session=abc%2D123");
      expect(uspCalls).toBe(1);
    } finally {
      globalThis.URLSearchParams = OrigUSP;
    }
  });
});
