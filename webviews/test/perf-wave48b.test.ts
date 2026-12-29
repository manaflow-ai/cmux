import { afterEach, describe, expect, test } from "bun:test";
import {
  allMcpIds,
  BUILTIN_MCP_ID,
  MCP_SERVERS_ENV,
  mcpOn,
  mcpServersFromReply,
  mcpSessionEnv,
  toggleMcp,
} from "../src/agent-session/acpmux/cloudOptions/mcpServers";
import {
  addCloudPreviewPort,
  cloudPreviewContextsKept,
  cloudPreviewPorts,
  dropCloudPreviewPorts,
  resetCloudPreviewPorts,
  seedCloudPreviewPorts,
  setCloudPreviewContext,
  subscribeCloudPreviewPorts,
} from "../src/agent-session/acpmux/cloudPreviewPorts";
import { AGENT_PAIR_ROW, reduceAgentPair } from "../src/agent-session/acpmux/conversation/agentPairs";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import {
  machineHarnessVerdict,
  readMachineHarnesses,
  withMachineHarnesses,
} from "../src/agent-session/acpmux/machineHarnesses";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { nextAsk, pillAsks, pillOrder } from "../src/agent-session/acpmux/needsYou/jumpPillModel";
import type { NeedsYouItem, WatchedAsk } from "../src/agent-session/acpmux/needsYou/model";
import {
  orderedCountParts,
  orderedCountWords,
  subagentCountParts,
  subagentCounts,
} from "../src/agent-session/acpmux/session-info/subagentsSectionModel";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { StartedSession } from "../src/agent-session/acpmux/started/startedSessions";
import {
  islandAnswers,
  islandExpanded,
  islandState,
  islandToggle,
} from "../src/agent-session/acpmux/statusIsland/model";
import {
  crownBadgeAgents,
  crownGroups,
  crownHeadStatus,
  formatCrownBadge,
  subagentWordsClick,
} from "../src/agent-session/acpmux/subagents/crownModel";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import type { TrayCard } from "../src/agent-session/acpmux/subagents/trayAttention";

const fakeTranslate: Translate = ((key: string, params?: Record<string, string | number>) =>
  params
    ? `${key}(${Object.entries(params)
        .map(([k, v]) => `${k}=${v}`)
        .join(",")})`
    : key) as Translate;

function makeNeedsYouItem(overrides: Partial<NeedsYouItem> & { id: string; sessionId: string }): NeedsYouItem {
  return {
    kind: "approval",
    ask: `Ask ${overrides.id}`,
    who: { name: `Chat ${overrides.sessionId}`, chief: false },
    answers: [],
    ...overrides,
  };
}

describe("Wave 48B: subagentsSectionModel", () => {
  test("tallies all 7 statuses in a single pass across agents and started sessions", () => {
    const agents: Subagent[] = [
      { id: "a1", state: "running", startedAt: 1000 } as unknown as Subagent,
      { id: "a2", state: "running", startedAt: 1000 } as unknown as Subagent,
      { id: "a-idle", state: "running", startedAt: 1000, quietSince: 1000 } as unknown as Subagent,
      { id: "a3", state: "failed", startedAt: 1000, endedAt: 2000 } as unknown as Subagent,
      { id: "a4", state: "completed", startedAt: 1000, endedAt: 2000 } as unknown as Subagent,
      { id: "a5", state: "cancelled", startedAt: 1000, endedAt: 2000 } as unknown as Subagent,
    ];
    const sessions: StartedSession[] = [
      { sessionId: "c1", state: "running", waitsForSlot: true } as StartedSession,
      { sessionId: "c2", state: "waiting" } as StartedSession,
      { sessionId: "c3", state: "failed" } as StartedSession,
      { sessionId: "c4", state: "running" } as StartedSession,
      { sessionId: "c5", state: "idle" } as StartedSession,
      { sessionId: "c6", state: "idle", stoppedAt: 2500 } as StartedSession,
    ];
    const waiting = new Set(["a1"]);
    const now = 1_000_000;
    const parts = subagentCountParts(fakeTranslate, agents, waiting, sessions, now);
    expect(parts).toEqual([
      "summary.subagents.waiting(n=2)",
      "summary.subagents.failed(n=2)",
      { live: 2, label: "summary.subagents.running(n=2)" },
      "sessionInfo.subagents.limit.queued(n=1)",
      "summary.subagents.idle(n=1)",
      "summary.subagents.stopped(n=2)",
      "summary.subagents.done(n=2)",
    ]);
    expect(subagentCounts(fakeTranslate, agents, waiting, sessions, now)).toBe(
      "summary.subagents.waiting(n=2) · summary.subagents.failed(n=2) · summary.subagents.running(n=2) · sessionInfo.subagents.limit.queued(n=1) · summary.subagents.idle(n=1) · summary.subagents.stopped(n=2) · summary.subagents.done(n=2)",
    );
  });

  test("orderedCountParts and orderedCountWords handle empty counts, custom words, and after filters", () => {
    expect(orderedCountParts({}, fakeTranslate)).toEqual([]);
    expect(orderedCountWords({}, fakeTranslate)).toEqual([]);
    const counts = { waiting: 1, running: 3, done: 2, failed: 0 };
    const options = {
      words: {
        waiting: () => false as const,
        running: (n: number) => `Working ${n}`,
        done: () => undefined,
      },
      after: {
        running: ["2 commands", false as const, undefined, "extra"],
        failed: ["after-zero"],
      },
    };
    expect(orderedCountParts(counts, fakeTranslate, options)).toEqual([
      "after-zero",
      "Working 3",
      "2 commands",
      "extra",
    ]);
    expect(orderedCountWords(counts, fakeTranslate, options)).toEqual([
      "after-zero",
      "Working 3",
      "2 commands",
      "extra",
    ]);
    expect(orderedCountWords({ running: 4, idle: 1 }, fakeTranslate)).toEqual([
      "summary.subagents.running(n=4)",
      "summary.subagents.idle(n=1)",
    ]);
  });
});

describe("Wave 48B: conversation/agentPairs", () => {
  test("fast-rejects non-pair events without mutating rows or requiring msg", () => {
    const rows = new Map<string, AcpmuxRow>();
    expect(reduceAgentPair(rows, { seq: 1, at: 100, kind: "assistant_delta", msg: undefined as never })).toBe(false);
    expect(rows.size).toBe(0);
  });

  test("fuses newest/holding lookups across pause, re-pause, held dedupe, resume, release, and drop", () => {
    const rows = new Map<string, AcpmuxRow>();
    for (let i = 0; i < 40; i += 1) {
      rows.set(`u-${i}`, { id: `u-${i}`, version: 1, at: i, kind: "assistant", text: "ok" } as AcpmuxRow);
    }
    expect(
      reduceAgentPair(rows, {
        seq: 10,
        at: 1000,
        kind: "agent_pair_paused",
        msg: { peer: "p1", peerName: "Peer One", reason: "cap", count: 4, windowSecs: 30, error: "old err" },
      }),
    ).toBe(true);
    expect(
      reduceAgentPair(rows, {
        seq: 11,
        at: 1001,
        kind: "agent_pair_paused",
        msg: { peer: "p1", peerName: "Peer One", reason: "bogus", count: 5 },
      }),
    ).toBe(true);
    const first = rows.get("agent-pair-10")!;
    expect(first.kind).toBe(AGENT_PAIR_ROW);
    expect(first.version).toBe(2);
    expect(first.agentPair?.reason).toBe("alternating");
    expect(first.agentPair?.windowSecs).toBeUndefined();
    expect(first.agentPair?.error).toBeUndefined();

    // Hold two messages and ignore resend + missing fields
    reduceAgentPair(rows, {
      seq: 12,
      at: 1002,
      kind: "agent_pair_held",
      msg: { from: "p1", promptId: "m1", text: "hi" },
    });
    reduceAgentPair(rows, {
      seq: 13,
      at: 1003,
      kind: "agent_pair_held",
      msg: { from: "p1", promptId: "m1", text: "dup" },
    });
    reduceAgentPair(rows, {
      seq: 14,
      at: 1004,
      kind: "agent_pair_held",
      msg: { from: "p1", promptId: "m2", text: "yo" },
    });
    reduceAgentPair(rows, { seq: 15, at: 1005, kind: "agent_pair_held", msg: { from: "p1" } });
    expect(rows.get("agent-pair-10")!.agentPair?.held).toEqual([
      { promptId: "m1", text: "hi" },
      { promptId: "m2", text: "yo" },
    ]);

    // Resume then re-pause carries remaining held messages to new row
    reduceAgentPair(rows, { seq: 16, at: 1006, kind: "agent_pair_resumed", msg: { peer: "p1" } });
    reduceAgentPair(rows, { seq: 17, at: 1007, kind: "agent_pair_resumed", msg: { peer: "p1" } });
    expect(rows.get("agent-pair-10")!.agentPair?.resumed).toBe(true);
    reduceAgentPair(rows, {
      seq: 18,
      at: 1008,
      kind: "agent_pair_paused",
      msg: { peer: "p1", peerName: "Peer One", reason: "release_failed", error: "boom" },
    });
    expect(rows.get("agent-pair-10")!.agentPair?.held).toEqual([]);
    expect(rows.get("agent-pair-18")!.agentPair?.held).toEqual([
      { promptId: "m1", text: "hi" },
      { promptId: "m2", text: "yo" },
    ]);

    // Release one held message, drop one unheld message
    reduceAgentPair(rows, { seq: 19, at: 1009, kind: "agent_pair_released", msg: { peer: "p1", promptId: "m1" } });
    reduceAgentPair(rows, { seq: 20, at: 1010, kind: "agent_pair_dropped", msg: { peer: "p1", promptId: "m-other" } });
    const latest = rows.get("agent-pair-18")!.agentPair!;
    expect(latest.held).toEqual([{ promptId: "m2", text: "yo" }]);
    expect(latest.released).toBe(1);
    expect(latest.dropped).toBe(1);
  });
});

describe("Wave 48B: statusIsland/model", () => {
  test("picks actionable attention item over held/empty items without sorting, and binds permission", () => {
    const sessions: AcpmuxSessionEntry[] = [
      { sessionId: "s1", indicator: "working" } as AcpmuxSessionEntry,
      { sessionId: "s2", indicator: "working", archived: true } as AcpmuxSessionEntry,
      { sessionId: "s3", indicator: "working", side: true } as AcpmuxSessionEntry,
      { sessionId: "s4", indicator: "failed", activityAt: 5000 } as AcpmuxSessionEntry,
    ];
    const items: NeedsYouItem[] = [
      makeNeedsYouItem({
        id: "held-1",
        sessionId: "s1",
        kind: "held",
        answers: [{ id: "r", label: "Resume", tone: "allow" }],
      }),
      makeNeedsYouItem({ id: "input-1", sessionId: "s1", kind: "input", answers: [] }),
      makeNeedsYouItem({
        id: "perm-1",
        sessionId: "s1",
        kind: "approval",
        permissionId: "p-42",
        answers: [
          { id: "d", label: "Deny", tone: "deny" },
          { id: "a", label: "Allow", tone: "allow" },
        ],
      }),
    ];
    const asks: WatchedAsk[] = [
      {
        sessionId: "s1",
        at: 100,
        permission: { permissionId: "p-42", options: [] } as unknown as WatchedAsk["permission"],
      },
    ];
    const state = islandState({ sessions, items, asks });
    expect(state.running).toBe(1);
    expect(state.waiting).toBe(3);
    expect(state.tone).toBe("attention");
    expect(state.attention?.id).toBe("perm-1");
    expect(state.permission?.permissionId).toBe("p-42");
    expect(state.focus).toBe("ask:perm-1");
    expect(islandExpanded(state)).toBe(true);
    expect(islandExpanded(state, { focus: "ask:perm-1", open: false })).toBe(false);
    expect(islandToggle({ focus: "ask:perm-1", open: false }, "ask:perm-2")).toBeUndefined();
  });

  test("falls back to items[0] when all asks are held/empty, and ranks newest failure by activityTime", () => {
    const heldOnly = [
      makeNeedsYouItem({
        id: "h1",
        sessionId: "s1",
        kind: "held",
        answers: [{ id: "r", label: "Resume", tone: "allow" }],
      }),
    ];
    const stHeld = islandState({ sessions: [], items: heldOnly });
    expect(stHeld.attention?.id).toBe("h1");

    const sessions: AcpmuxSessionEntry[] = [
      { sessionId: "f1", indicator: "failed", name: "Older", activityAt: 100, updatedAt: 9999 } as AcpmuxSessionEntry,
      {
        sessionId: "f2",
        indicator: "lost",
        displayTitle: "Newer",
        activityAt: 200,
        harness: "claude",
        laneError: "err",
      } as AcpmuxSessionEntry,
      { sessionId: "f3", indicator: "failed", name: "Archived", archived: true, activityAt: 900 } as AcpmuxSessionEntry,
    ];
    const stErr = islandState({ sessions, items: [] });
    expect(stErr.tone).toBe("error");
    expect(stErr.failure).toEqual({ sessionId: "f2", name: "Newer", harness: "claude", error: "err" });
    expect(stErr.focus).toBe("failed:f2:200");

    const stUndef = islandState({
      sessions: [{ sessionId: "fu", indicator: "failed", name: "NoTime" } as AcpmuxSessionEntry],
      items: [],
    });
    expect(stUndef.focus).toBe("failed:fu:");
    expect(islandState({ sessions: [], items: [] })).toEqual({ running: 0, waiting: 0, tone: "idle" });
  });

  test("islandAnswers preserves stable rank ordering across 0, 1, 2, and 3+ answers", () => {
    expect(
      islandAnswers(
        makeNeedsYouItem({ id: "h", sessionId: "s", kind: "held", answers: [{ id: "a", label: "A", tone: "allow" }] }),
      ),
    ).toEqual([]);
    expect(islandAnswers(makeNeedsYouItem({ id: "e", sessionId: "s", answers: [] }))).toEqual([]);
    expect(
      islandAnswers(makeNeedsYouItem({ id: "o", sessionId: "s", answers: [{ id: "c", label: "C", tone: "choice" }] })),
    ).toEqual([{ id: "c", label: "C", tone: "choice" }]);
    expect(
      islandAnswers(
        makeNeedsYouItem({
          id: "two",
          sessionId: "s",
          answers: [
            { id: "d", label: "Deny", tone: "deny" },
            { id: "a", label: "Allow", tone: "allow" },
          ],
        }),
      ).map((x) => x.id),
    ).toEqual(["a", "d"]);
    const alreadySorted = makeNeedsYouItem({
      id: "sorted",
      sessionId: "s",
      answers: [
        { id: "a1", label: "A1", tone: "allow" },
        { id: "c1", label: "C1", tone: "choice" },
        { id: "d1", label: "D1", tone: "deny" },
      ],
    });
    const resSorted = islandAnswers(alreadySorted);
    expect(resSorted).toEqual(alreadySorted.answers);
    expect(resSorted).not.toBe(alreadySorted.answers);

    const mixed = makeNeedsYouItem({
      id: "mix",
      sessionId: "s",
      answers: [
        { id: "d1", label: "D1", tone: "deny" },
        { id: "c1", label: "C1", tone: "choice" },
        { id: "a1", label: "A1", tone: "allow" },
        { id: "c2", label: "C2", tone: "choice" },
        { id: "a2", label: "A2", tone: "allow" },
        { id: "d2", label: "D2", tone: "deny" },
      ],
    });
    expect(islandAnswers(mixed).map((x) => x.id)).toEqual(["a1", "a2", "c1", "c2", "d1", "d2"]);
  });
});

describe("Wave 48B: needsYou/jumpPillModel", () => {
  test("pillAsks handles deep chains (>12 hops), cycles, self-links, and direct matches", () => {
    const sessions: AcpmuxSessionEntry[] = [{ sessionId: "root" } as AcpmuxSessionEntry];
    for (let i = 1; i <= 18; i += 1) {
      sessions.push({
        sessionId: `d-${i}`,
        ...(i % 2 === 0
          ? { startedBy: i === 1 ? "root" : `d-${i - 1}` }
          : { spawnedBy: i === 1 ? "root" : `d-${i - 1}` }),
      } as AcpmuxSessionEntry);
    }
    for (let i = 0; i < 16; i += 1) {
      sessions.push({ sessionId: `cyc-${i}`, startedBy: `cyc-${(i + 1) % 16}` } as AcpmuxSessionEntry);
    }
    sessions.push({ sessionId: "self-loop", startedBy: "self-loop" } as AcpmuxSessionEntry);
    sessions.push({ sessionId: "other-root" } as AcpmuxSessionEntry);

    const items = [
      makeNeedsYouItem({ id: "i-root", sessionId: "root" }),
      makeNeedsYouItem({ id: "i-d1", sessionId: "d-1" }),
      makeNeedsYouItem({ id: "i-d18", sessionId: "d-18" }),
      makeNeedsYouItem({ id: "i-d15", sessionId: "d-15" }),
      makeNeedsYouItem({ id: "i-cyc", sessionId: "cyc-0" }),
      makeNeedsYouItem({ id: "i-self", sessionId: "self-loop" }),
      makeNeedsYouItem({ id: "i-other", sessionId: "other-root" }),
      makeNeedsYouItem({ id: "i-missing", sessionId: "unlisted" }),
    ];

    expect(pillAsks(items, sessions, undefined)).toEqual([]);
    expect(pillAsks([], sessions, "root")).toEqual([]);
    expect(pillAsks(items, sessions, "root").map((x) => x.id)).toEqual(["i-root", "i-d1", "i-d18", "i-d15"]);
  });

  test("pillOrder and nextAsk preserve ordering, behind guard, and wrap-around semantics", () => {
    const items = [
      makeNeedsYouItem({ id: "a1", sessionId: "away-1" }),
      makeNeedsYouItem({ id: "h1", sessionId: "me" }),
      makeNeedsYouItem({ id: "a2", sessionId: "away-2" }),
      makeNeedsYouItem({ id: "h2", sessionId: "me" }),
      makeNeedsYouItem({ id: "a3", sessionId: "away-3" }),
    ];
    expect(pillOrder([], "me")).toEqual([]);
    expect(pillOrder(items, "me").map((x) => x.id)).toEqual(["h1", "h2", "a1", "a2", "a3"]);
    expect(pillOrder([items[0]!, items[2]!], "me").map((x) => x.id)).toEqual(["a1", "a2"]);
    expect(pillOrder([items[1]!, items[3]!], "me").map((x) => x.id)).toEqual(["h1", "h2"]);

    // behind=true returns undefined when ANY item belongs to sessionId (even if after last)
    expect(nextAsk(items, "me", true, "a1")).toBeUndefined();
    expect(nextAsk([items[0]!, items[2]!, items[1]!], "me", true, "a1")).toBeUndefined();
    expect(nextAsk([items[0]!, items[2]!], "me", true, "a1")?.id).toBe("a2");

    // behind=false cycles through away asks and wraps around
    expect(nextAsk(items, "me", false, undefined)?.id).toBe("a1");
    expect(nextAsk(items, "me", false, "a1")?.id).toBe("a2");
    expect(nextAsk(items, "me", false, "a2")?.id).toBe("a3");
    expect(nextAsk(items, "me", false, "a3")?.id).toBe("a1");
    expect(nextAsk([items[1]!, items[3]!], "me", false, undefined)).toBeUndefined();
  });
});

describe("Wave 48B: cloudOptions/mcpServers", () => {
  test("parses replies, filters malformed/duplicate/builtin entries, and toggles in O(N)", () => {
    expect(mcpServersFromReply(null)).toEqual({ available: false, servers: [] });
    const parsed = mcpServersFromReply({
      available: true,
      servers: [
        null,
        { id: BUILTIN_MCP_ID, name: "builtin" },
        { id: "s1", name: "alpha", title: "Alpha", owner: "me", tools: 4 },
        { id: "s1", name: "dup" },
        { id: "s2", name: "beta", title: "", owner: "invalid", tools: -1 },
        { id: "s3", name: "gamma", owner: "team", tools: 0 },
        { id: "", name: "empty" },
        { id: "s4", name: "" },
      ],
    });
    expect(parsed).toEqual({
      available: true,
      servers: [
        { id: "s1", name: "alpha", title: "Alpha", owner: "me", tools: 4 },
        { id: "s2", name: "beta", title: "beta" },
        { id: "s3", name: "gamma", title: "gamma", owner: "team", tools: 0 },
      ],
    });
    expect(allMcpIds(parsed)).toEqual([BUILTIN_MCP_ID, "s1", "s2", "s3"]);
    expect(mcpOn(undefined, "s1")).toBe(true);
    expect(mcpOn(["s1"], "s2")).toBe(false);

    expect(toggleMcp(undefined, parsed, "s1", true)).toBeUndefined();
    expect(toggleMcp(undefined, parsed, "unknown", false)).toBeUndefined();
    expect(toggleMcp(undefined, parsed, "s2", false)).toEqual([BUILTIN_MCP_ID, "s1", "s3"]);
    expect(toggleMcp([BUILTIN_MCP_ID, "s1", "s3"], parsed, "s2", true)).toBeUndefined();
    expect(toggleMcp(["s3", "stale", "s1"], parsed, BUILTIN_MCP_ID, false)).toEqual(["s1", "s3"]);
    expect(mcpSessionEnv(undefined)).toEqual({});
    expect(mcpSessionEnv(["s1", "s3"])).toEqual({ [MCP_SERVERS_ENV]: "s1,s3" });
  });
});

describe("Wave 48B: machineHarnesses", () => {
  test("reads both object and array replies, computes verdicts, and preserves catalog identity when complete", () => {
    expect(readMachineHarnesses(null)).toBeUndefined();
    expect(readMachineHarnesses({ harnesses: "bad" })).toBeUndefined();

    const fromMap = readMachineHarnesses({
      defaultHarness: "claude",
      harnesses: {
        claude: { kind: "agent" },
        codex: { kind: "agent", unavailable: "not installed" },
        term: { kind: "terminal" },
        hidden: { kind: "agent", pickerHidden: true },
        gemini: { kind: "agent" },
      },
    });
    expect(fromMap).toEqual({ ids: new Set(["claude", "gemini"]), defaultHarness: "claude" });

    const fromArray = readMachineHarnesses({
      defaultHarness: "missing",
      harnesses: [
        { id: "claude", kind: "agent" },
        { id: "", kind: "agent" },
        { id: "codex", kind: "agent", unavailable: "no" },
      ],
    });
    expect(fromArray).toEqual({ ids: new Set(["claude"]) });

    expect(machineHarnessVerdict("claude", fromArray)).toEqual({ kind: "ok" });
    expect(machineHarnessVerdict("codex", fromArray)).toEqual({ kind: "switch", to: "claude" });
    expect(machineHarnessVerdict("codex", { ids: new Set(["claude", "gemini"]) })).toEqual({ kind: "missing" });
    expect(machineHarnessVerdict("codex", { ids: new Set(["claude", "gemini"]), defaultHarness: "gemini" })).toEqual({
      kind: "switch",
      to: "gemini",
    });

    const catalog = [
      { id: "claude", name: "Claude", models: [{ id: "m1", name: "M1" }] },
      { id: "codex", name: "Codex", models: [{ id: "m2", name: "M2" }] },
      { id: "folder-item", name: "Folder", folder: true, models: [] },
      { id: "unpickable", name: "Hidden", pickable: false, models: [] },
    ] as unknown as AcpmuxSnapshot["catalog"];
    expect(withMachineHarnesses(catalog, { ids: new Set(["claude", "codex"]) }, "Missing")).toBe(catalog);
    const updated = withMachineHarnesses(catalog, fromArray, "Not on studio");
    expect(updated).not.toBe(catalog);
    expect(updated[0]).toBe(catalog[0]);
    expect(updated[1]!.unavailable).toBe("Not on studio");
    expect(updated[1]!.probeFailed).toBe(true);
    expect(updated[1]!.models[0]!.unavailable).toBe("Not on studio");
    expect(updated[2]).toBe(catalog[2]);
    expect(updated[3]).toBe(catalog[3]);
  });
});

describe("Wave 48B: cloudPreviewPorts", () => {
  afterEach(() => resetCloudPreviewPorts());

  test("handles field aliases, pending queue, open/close wake semantics, and flat per-turn memory", () => {
    const wakes: number[] = [];
    const off = subscribeCloudPreviewPorts(() => wakes.push(cloudPreviewPorts("v1").length), "v1");
    try {
      expect(
        addCloudPreviewPort(
          { data: { port: 4000, process: "  vite  ", machine: "m1", session: "s1", turn: "t1" } },
          "v1",
        ),
      ).toBe(false);
      expect(addCloudPreviewPort({ port: 0 }, "v1")).toBe(false);
      expect(addCloudPreviewPort({ port: 70000 }, "v1")).toBe(false);
      expect(addCloudPreviewPort({ port: 3000.5 }, "v1")).toBe(false);

      setCloudPreviewContext({ machineID: "m1", sessionId: "s1", turnId: "t1", active: true }, "v1");
      expect(cloudPreviewPorts("v1")).toEqual([{ port: 4000, process: "vite" }]);
      expect(wakes).toEqual([1]);

      // Closing a port not shown as a card does not wake spuriously
      expect(addCloudPreviewPort({ port: 9999, state: "down", machineId: "m1" }, "v1")).toBe(false);
      expect(wakes).toEqual([1]);

      // Closing the shown port removes it and wakes
      expect(addCloudPreviewPort({ port: 4000, state: "closed", sessionID: "s1" }, "v1")).toBe(false);
      expect(cloudPreviewPorts("v1")).toEqual([]);
      expect(wakes).toEqual([1, 0]);

      seedCloudPreviewPorts([{ port: 5173 }], "v1");
      expect(addCloudPreviewPort({ port: 5173 }, "v1")).toBe(false);
      for (let i = 0; i < 200; i += 1) {
        setCloudPreviewContext({ machineID: "m2", sessionId: "s2", turnId: `t-${i}`, active: true }, "v2");
      }
      expect(cloudPreviewContextsKept("v2")).toBe(0);
      dropCloudPreviewPorts("v1");
      expect(cloudPreviewPorts("v1")).toEqual([]);
    } finally {
      off();
    }
  });
});

describe("Wave 48B: subagents/crownModel", () => {
  test("single-pass grouping selects longest-running active lead and preserves flatList & badge semantics", () => {
    const aNew = {
      id: "a-new",
      finished: false,
      item: { kind: "agent", id: "a-new", agent: { id: "a-new", startedAt: 3000 } },
    } as unknown as TrayCard;
    const aOld = {
      id: "a-old",
      finished: false,
      item: { kind: "agent", id: "a-old", agent: { id: "a-old", startedAt: 1000 } },
    } as unknown as TrayCard;
    const aFin = {
      id: "a-fin",
      finished: true,
      item: { kind: "agent", id: "a-fin", agent: { id: "a-fin", startedAt: 500 } },
    } as unknown as TrayCard;
    const cNew = {
      id: "c-new",
      finished: false,
      item: { kind: "command", id: "c-new", command: { id: "c-new", startedAt: 2500 } },
    } as unknown as TrayCard;
    const cOld = {
      id: "c-old",
      finished: false,
      item: { kind: "command", id: "c-old", command: { id: "c-old", startedAt: 1500 } },
    } as unknown as TrayCard;
    const tFin = {
      id: "t-fin",
      finished: true,
      item: { kind: "turn", id: "t-fin", turn: { id: "t-fin", startedAt: 100 } },
    } as unknown as TrayCard;

    const mixed = crownGroups([aNew, aOld, aFin, cNew, cOld, tFin]);
    expect(mixed.agents).toEqual([aNew, aOld, aFin]);
    expect(mixed.commands).toEqual([cNew, cOld]);
    expect(mixed.agentsRunning).toBe(2);
    expect(mixed.commandsRunning).toBe(2);
    expect(mixed.leadAgent).toBe(aOld);
    expect(mixed.leadCommand).toBe(cOld);
    expect(mixed.lead).toBe(aOld);
    expect(mixed.flatList).toEqual([aNew, aOld, aFin, cNew, cOld]);
    expect(mixed.anyRunning).toBe(true);
    expect(mixed.isSingle).toBe(false);
    expect(mixed.hasVisibleWork).toBe(true);
    expect(crownBadgeAgents(mixed)).toEqual([aNew.item, aOld.item]);

    const allDone = crownGroups([aFin, tFin]);
    expect(allDone.isSingle).toBe(true);
    expect(allDone.lead).toBe(aFin);
    expect(allDone.flatList).toEqual([aFin]);
    expect(crownBadgeAgents(allDone)).toEqual([aFin.item]);

    const empty = crownGroups([tFin]);
    expect(empty.hasVisibleWork).toBe(false);
    expect(crownBadgeAgents(empty)).toEqual([]);

    expect(formatCrownBadge(9)).toBe("9");
    expect(formatCrownBadge(10)).toBe("9+");
    expect(subagentWordsClick([aOld.item])).toEqual({ kind: "open", item: aOld.item });
    expect(subagentWordsClick([cOld.item])).toEqual({ kind: "list" });

    expect(crownHeadStatus(["done", "waiting", "failed"], true, true)).toBe("waiting");
    expect(crownHeadStatus(["done", "failed"], true, true)).toBe("running");
    expect(crownHeadStatus(["done", "failed"], false, true)).toBe("failed");
    expect(crownHeadStatus(["stopped", "stopped"], false, true)).toBe("running");
    expect(crownHeadStatus(["stopped", "stopped"], false, false)).toBe("stopped");
    expect(crownHeadStatus(["stopped", "done"], false, false)).toBe("done");
    expect(crownHeadStatus([], false, false)).toBe("stopped");
  });
});
