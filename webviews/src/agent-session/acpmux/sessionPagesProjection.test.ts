import { describe, expect, it } from "bun:test";
import { SESSION_LIST_FIELDS, SESSION_PAGE, SessionPager } from "./sessionPages";
import { sessionEntry } from "./sessionList";

describe("SessionPager field projection", () => {
  it("sends SESSION_LIST_FIELDS on _acpmux/watch, follow-up _acpmux/sessions pages, and usageStats on fallback usage pages", async () => {
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const pager = new SessionPager<{ sessionId: string; updatedAt?: number }>(async (method, params) => {
      calls.push({ method, params });
      if (method === "_acpmux/watch") {
        return { sessions: [{ sessionId: "s1", updatedAt: 2 }], nextCursor: "c1", listSeq: 1, listEpoch: "e1" };
      }
      if (method === "_acpmux/sessions" && params.usage === true) {
        return { sessions: [{ sessionId: "s1", usageStats: { contextTokens: 1000, updatedAt: 2 } }] };
      }
      return { sessions: [{ sessionId: "s2", updatedAt: 1 }] };
    });

    const first = await pager.first();
    expect(first?.sessions.map((s) => s.sessionId)).toEqual(["s1"]);
    const added: Array<{ sessionId: string }> = [];
    await pager.later(
      () => first?.sessions ?? [],
      (rows) => added.push(...rows),
    );
    expect(added.map((s) => s.sessionId)).toEqual(["s2"]);
    const usage = await pager.usage();
    expect(usage.has("s1")).toBe(true);

    expect(calls[0]).toEqual({
      method: "_acpmux/watch",
      params: { enabled: true, limit: SESSION_PAGE, fields: SESSION_LIST_FIELDS },
    });
    expect(calls[1]).toEqual({
      method: "_acpmux/sessions",
      params: { limit: SESSION_PAGE, cursor: "c1", fields: SESSION_LIST_FIELDS },
    });
    expect(calls[2]).toEqual({
      method: "_acpmux/sessions",
      params: { usage: true, limit: SESSION_PAGE, fields: ["usageStats"] },
    });
  });

  it("falls back cleanly without fields when an older relay refuses fields (transport.intent_invalid)", async () => {
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const pager = new SessionPager<{ sessionId: string }>(async (method, params) => {
      calls.push({ method, params });
      if ("fields" in params) {
        throw Object.assign(new Error("unlisted param"), { code: "transport.intent_invalid" });
      }
      return { sessions: [{ sessionId: "s1" }] };
    });

    const first = await pager.first();
    expect(first?.sessions.map((s) => s.sessionId)).toEqual(["s1"]);
    expect(calls).toHaveLength(2);
    expect("fields" in calls[0]!.params).toBe(true);
    expect("fields" in calls[1]!.params).toBe(false);

    // Subsequent reads remember the refusal and do not retry fields.
    await pager.first();
    expect(calls).toHaveLength(3);
    expect("fields" in calls[2]!.params).toBe(false);
  });

  it("shrinks realistic session summary rows while preserving sessionEntry() output identically", () => {
    const full: Record<string, any> = {
      sessionId: "019c1234-5678-7000-8000-000000000001",
      qualifiedSessionId: "local/019c1234-5678-7000-8000-000000000001",
      name: "claude-sr2-14",
      harness: "claude-code",
      family: "claude",
      cwd: "/Users/cmux/worktrees/cmux",
      status: "running",
      indicator: "working",
      unread: false,
      updatedAt: 1760000001000,
      createdAt: 1760000000000,
      lastSeq: 420,
      model: "claude-opus-4-6",
      title: "Crush session scans",
      titleSource: "generated",
      lane: { state: "working", since: 1760000000000, title: "Crush session scans", step: "Running tests" },
      turn: { startedAt: 1760000000500, prompt: "Check scans", activity: "Running tests" },
      tags: { pinned: "1" },
      // Heavy unused blobs dropped by SESSION_LIST_FIELDS:
      mcpServers: Array.from({ length: 12 }, (_, i) => ({
        name: `mcp-${i}`,
        status: "connected",
        tools: ["read", "write", "search", "exec", "status"],
      })),
      tools: Array.from({ length: 24 }, (_, i) => ({ name: `tool_${i}`, description: "Tool description ".repeat(6) })),
      enforcement: { mode: "strict", rules: ["allow:read", "ask:write"], detail: "e".repeat(600) },
      sessionReceipt: { hostId: "local", muxSessionId: "019c1234", generation: 1, agentSessionId: "a1" },
      models: Array.from({ length: 12 }, (_, i) => ({ id: `model-${i}`, name: `Model ${i}`, contextWindow: 200000 })),
      modes: [
        { id: "plan", name: "Plan", description: "Plan mode ".repeat(10) },
        { id: "code", name: "Code", description: "Code mode ".repeat(10) },
      ],
      configOptions: Array.from({ length: 8 }, (_, i) => ({
        id: `opt-${i}`,
        value: "default",
        options: ["a", "b", "c"],
      })),
      timeBreakdown: { modelMs: 120000, toolsMs: 45000, samples: Array.from({ length: 120 }, () => 123) },
      contextBreakdown: { system: 40000, tools: 30000, messages: 50000, detail: "c".repeat(600) },
      usageLimits: { windows: [{ id: "5h", usedPercent: 42, resetsAt: 1760010000000 }] },
      heldMessages: [{ from: "coord", text: "m".repeat(400) }],
      recentSubagents: Array.from({ length: 8 }, (_, i) => ({ id: `sub-${i}`, title: "Subagent task", state: "done" })),
    };
    const kept = new Set(SESSION_LIST_FIELDS);
    const projected = Object.fromEntries(Object.entries(full).filter(([k]) => kept.has(k))) as Record<string, any> & {
      sessionId: string;
    };

    const fullBytes = JSON.stringify(full).length;
    const projectedBytes = JSON.stringify(projected).length;
    expect(projectedBytes * 5).toBeLessThan(fullBytes);
    expect(sessionEntry(projected)).toEqual(sessionEntry(full as Record<string, any> & { sessionId: string }));
  });
});
