// l10n-allow-file: pure TS parity & edge-case tests with synthetic fixture labels.
import { describe, expect, test } from "bun:test";
import {
  bandMask,
  besideMask,
  type BandHole,
  type DockBand,
  type StackBand,
  type StackSurface,
} from "../src/agent-session/acpmux/conversation/besideStack";
import {
  formatCost,
  formatCount,
  formatDuration,
  groupLabel,
  LEDGER_GROUPS,
  ledgerCsv,
  ledgerFileName,
  ledgerJson,
  ledgerLines,
  ledgerParams,
  readLedger,
} from "../src/agent-session/acpmux/ledger/ledgerModel";
import { PromptHeads, REPLY_HEAD_CHARS, type PromptHead } from "../src/agent-session/acpmux/promptHeads";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import {
  reconcileNativeWorkflowPhases,
  tasksSection,
  type TasksSectionInput,
} from "../src/agent-session/acpmux/session-info/native/tasks";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import {
  createWorkflowAdapter,
  modelName,
  phaseAgents,
  phaseState,
  tally,
  workflowSignals,
} from "../src/agent-session/acpmux/summary/foldWorkflows";
import type { WorkflowAgent, WorkflowSummary } from "../src/agent-session/acpmux/summary/workflow";
import {
  agentLine,
  cardCount,
  cardLine,
  looksLikeCommand,
  runningPhases,
  sharedModel,
  splitAgents,
  workflowModel,
} from "../src/agent-session/acpmux/summary/workflowView";
import {
  deliveryOf,
  readersOf,
  receiptTargets,
  RowCache,
  transcriptRows,
  type Delivery,
  type TranscriptData,
} from "../src/pages/home-channels/transcript/rows";
import type { HomeConversation, HomeMessage, HomeParticipant } from "../src/pages/home-channels/types";
import {
  isActive,
  layoutProject,
  moreLabel,
  NEEDS_YOU_CAP,
  needsYou,
  PAGE_SIZE,
  RECENT_CAP,
  type CapChat,
  type CapProject,
} from "../src/sidebar/projectCapsModel";

function makeRng(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s / 0x1_0000_0000;
  };
}

describe("Wave 38A: besideStack.ts parity & edge cases", () => {
  const px = (value: number) => `${Math.round(value * 2) / 2}px`;

  function referenceBandMask(band: StackBand, width: number) {
    if (band.bottom - band.top <= 0.25 || width <= 0.25) return undefined;
    const holes = band.holes
      .map((hole) => ({
        left: Math.max(0, hole.left),
        right: Math.min(width, hole.right),
        top: Math.max(band.top, hole.top),
        bottom: Math.min(band.bottom, hole.bottom),
        radius: hole.radius,
      }))
      .filter((hole) => hole.right - hole.left > 0.25 && hole.bottom - hole.top > 0.25);
    const images: string[] = [];
    const sizes: string[] = [];
    const positions: string[] = [];
    const add = (image: string, x: number, y: number, w: number, h: number) => {
      if (w <= 0.25 || h <= 0.25) return;
      images.push(image);
      sizes.push(`${px(w)} ${px(h)}`);
      positions.push(`${px(x)} ${px(y)}`);
    };
    const solid = "linear-gradient(#000, #000)";
    const edges = [...new Set([band.top, band.bottom, ...holes.flatMap((hole) => [hole.top, hole.bottom])])].sort(
      (a, b) => a - b,
    );
    for (let at = 0; at + 1 < edges.length; at += 1) {
      const top = edges[at]!;
      const bottom = edges[at + 1]!;
      const crossing = holes.filter((hole) => hole.top < bottom && hole.bottom > top).sort((a, b) => a.left - b.left);
      let x = 0;
      for (const hole of crossing) {
        add(solid, x, top, hole.left - x, bottom - top);
        x = Math.max(x, hole.right);
      }
      add(solid, x, top, width - x, bottom - top);
    }
    for (const hole of holes) {
      const r = Math.min(hole.radius, (hole.right - hole.left) / 2, (hole.bottom - hole.top) / 2);
      if (r <= 0.5) continue;
      const corner = (cx: number, cy: number) =>
        `radial-gradient(circle ${px(r)} at ${px(cx)} ${px(cy)}, transparent ${px(r - 0.5)}, #000 ${px(r + 0.5)})`;
      add(corner(r, r), hole.left, hole.top, r, r);
      add(corner(0, r), hole.right - r, hole.top, r, r);
      add(corner(r, 0), hole.left, hole.bottom - r, r, r);
      add(corner(0, 0), hole.right - r, hole.bottom - r, r, r);
    }
    if (!images.length) return undefined;
    return { images: images.join(", "), sizes: sizes.join(", "), positions: positions.join(", ") };
  }

  test("besideMask handles empty, 1, 2, multi-surface reverse/tied tops, tucked gutters, and all dock arms", () => {
    expect(besideMask([], 800)).toBeUndefined();
    expect(
      besideMask([{ left: 10, right: 10, top: 0, bottom: 50, radiusLeft: 8, radiusRight: 8 }], 800),
    ).toBeUndefined();

    const s1: StackSurface = {
      left: 60,
      right: 740,
      top: 600,
      bottom: 700,
      radiusLeft: 16,
      radiusRight: 12,
      card: true,
    };
    const s2: StackSurface = { left: 100, right: 700, top: 550, bottom: 610, radiusLeft: 10, radiusRight: 10 };
    const s3: StackSurface = { left: 80, right: 720, top: 550, bottom: 580, radiusLeft: 0, radiusRight: 8 };

    // 2 surfaces out-of-order matches sorted order
    expect(besideMask([s1, s2], 800)).toEqual(besideMask([s2, s1], 800));
    // 3 surfaces with tied `top` preserves stable input order
    const tied = besideMask([s1, s2, s3], 800);
    expect(tied).toBeDefined();
    expect(tied!.sizes.split(", ").length).toBe(tied!.positions.split(", ").length);
    expect(tied).toEqual(besideMask([s2, s3, s1], 800));

    // Dock arms
    const arms: DockBand[] = [
      { arm: "shipped", height: 800 },
      { arm: "frost-ramp", height: 800 },
      { arm: "frost-through", height: 800 },
    ];
    const shipped = besideMask([s1], 800, arms[0])!;
    const ramp = besideMask([s1], 800, arms[1])!;
    const through = besideMask([s1], 800, arms[2])!;
    expect(ramp.images).toContain("linear-gradient(#000, transparent)");
    expect(ramp.sizes).toContain("800px 16px");
    expect(through.sizes).toContain("800px 100px");
    expect(shipped.images).not.toContain("linear-gradient(#000, transparent)");
  });

  test("bandMask matches reference oracle across randomized bands, empty holes, and NaN holes", () => {
    const rng = makeRng(0x38a1);
    for (let t = 0; t < 50; t += 1) {
      const width = 400 + Math.floor(rng() * 500);
      const top = Math.floor(rng() * 300);
      const bottom = top + Math.floor(rng() * 400);
      const count = t < 5 ? 0 : Math.floor(rng() * 8);
      const holes: BandHole[] = Array.from({ length: count }, () => {
        const left = -20 + rng() * (width + 40);
        const right = left + rng() * 300;
        const hTop = top - 20 + rng() * (bottom - top + 40);
        const hBot = hTop + rng() * 140;
        return { left, right, top: hTop, bottom: hBot, radius: rng() * 20 };
      });
      if (t === 10) {
        holes.push({ left: Number.NaN, right: 200, top: top + 10, bottom: top + 50, radius: 8 });
        holes.push({ left: 10, right: 100, top: Number.NaN, bottom: top + 50, radius: 8 });
      }
      const band: StackBand = { top, bottom, holes };
      expect(bandMask(band, width)).toEqual(referenceBandMask(band, width));
    }
  });
});

describe("Wave 38A: ledgerModel.ts parity & edge cases", () => {
  test("ledgerParams returns a defensive copy of rollup groups", () => {
    const p1 = ledgerParams("7d", 100, 1_760_000_000_000);
    const p2 = ledgerParams("7d", 100, 1_760_000_000_000);
    const g1 = p1.groupBy as string[];
    const g2 = p2.groupBy as string[];
    expect(g1).toEqual(LEDGER_GROUPS.filter((g) => g !== "session"));
    g1.push("day");
    expect(g2).toHaveLength(LEDGER_GROUPS.length - 1);
  });

  test("readLedger, ledgerLines, ledgerCsv, ledgerJson, formatters, and ledgerFileName cover edge cases", () => {
    const reply = readLedger({
      priceTable: { version: "v1" },
      range: { since: 1_760_000_000_000, until: 1_760_600_000_000 },
      totals: { costUsd: 12.5, harnessCostUsd: 12.5, inputTokens: 0, turns: 5, sessions: 10 },
      rows: [
        null,
        { sessionId: "" },
        {
          sessionId: "s1",
          title: '=SUM(A1)\t"quoted",row\nnext',
          costUsd: 5.5,
          harnessCostUsd: 5.5,
          turns: 3,
          sessions: 1,
          models: ["claude-opus-4-6", "", 42],
          pullRequests: ["#1", ""],
          harness: "claude",
          repo: "org/repo",
          branch: "main",
          lastAt: 1_760_500_000_000,
        },
        {
          sessionId: "s2",
          title: "+formula",
          costUsd: 5.5,
          tableCostUsd: 5.5,
          turns: 3,
          sessions: 1,
          models: [],
          pullRequests: [],
          repo: "org/only-repo",
        },
        {
          sessionId: "s3",
          title: "-neg",
          costUsd: Number.NaN,
          turns: Number.POSITIVE_INFINITY,
          sessions: 1,
          branch: "only-branch",
        },
        {
          sessionId: "s4",
          title: "@mention",
          costUsd: 0.002,
          turns: 1,
          sessions: 1,
        },
      ],
      rollups: {
        day: [
          { key: "2026-11-05", costUsd: 0, turns: 2, sessions: 1 },
          { key: "invalid-day", label: "Custom", costUsd: 0, turns: 1, sessions: 1 },
          { key: 123 },
        ],
      },
    });

    expect(reply.priceTable).toEqual({ version: "v1", currency: "USD" });
    expect(reply.rows).toHaveLength(4);
    expect(reply.rows[0]!.models).toEqual(["claude-opus-4-6"]);
    expect(reply.rows[0]!.pullRequests).toEqual(["#1"]);
    expect("vendor" in reply.rows[0]!).toBe(false);
    expect(reply.rows[2]!.costUsd).toBe(0);
    expect(reply.rows[2]!.turns).toBe(0);

    const sessionLines = ledgerLines(reply, "session");
    expect(sessionLines.map((l) => l.key)).toEqual(["s2", "s1", "s4", "s3"]);
    expect(sessionLines[0]!.detail).toBe("org/only-repo");
    expect(sessionLines[1]!.detail).toBe("org/repo · main · claude-opus-4-6");
    expect(sessionLines[2]!.detail).toBeUndefined();
    expect(sessionLines[3]!.detail).toBe("only-branch");
    expect(sessionLines[0]!.share).toBe(1);

    // Zero-cost rollup keeps share === 0
    const dayLines = ledgerLines(reply, "day");
    expect(dayLines.every((l) => l.share === 0)).toBe(true);
    expect(ledgerLines(reply, "account")).toEqual([]);

    // CSV formula escaping, flattening, and quoting
    const csv = ledgerCsv(reply, "session");
    expect(csv).toContain("'+formula");
    expect(csv).toContain(`"'=SUM(A1) ""quoted"",row next"`);
    expect(csv).toContain("'-neg");
    expect(csv).toContain("'@mention");
    expect(ledgerCsv(reply, "day").startsWith("day,label,costUsd,")).toBe(true);

    // JSON output matches expected keys & truncation metadata
    const jsonSession = JSON.parse(ledgerJson(reply, "7d", "session"));
    expect(jsonSession.truncated).toBe(true);
    expect(jsonSession.sessionsTotal).toBe(10);
    expect(jsonSession.totals.cacheShare).toBeUndefined();
    expect(jsonSession.rows[1].models).toBe("claude-opus-4-6");
    expect(jsonSession.rows[0].models).toBeUndefined();
    const jsonDay = JSON.parse(ledgerJson(reply, "7d", "day"));
    expect("truncated" in jsonDay).toBe(false);

    // Formatters & file name
    expect(formatCost(0.002, "en-US")).toBe("<$0.01");
    expect(formatCost(1.5, "en-US")).toBe("$1.50");
    expect(formatCount(1500, "en-US")).toContain("1.5");
    expect(formatDuration(45 * 60_000, "en-US")).toContain("45");
    expect(formatDuration(120 * 60_000, "en-US")).toContain("2");
    expect(formatDuration(150 * 60_000, "en-US")).toContain("30");
    expect(groupLabel("day", dayLines[0]!, "en-US")).toContain("Nov");
    expect(groupLabel("day", dayLines[1]!, "en-US")).toBe("Custom");
    expect(ledgerFileName(reply, "7d", "session")).toBe("cmux-costs-7d-by-session-2025-10-16");
    expect(ledgerFileName(readLedger({}), "all", "day")).toBe("cmux-costs-all-by-day");
  });
});

describe("Wave 38A: promptHeads.ts parity & edge cases", () => {
  function toList(heads: PromptHeads): PromptHead[] {
    return [...PromptHeads.heads(heads)];
  }

  function refMerged(
    heads: PromptHeads,
    extra: readonly PromptHead[],
    from = -Infinity,
    before = Infinity,
  ): PromptHead[] {
    const kept = toList(heads).filter((h) => h.seq >= from && h.seq < before);
    const bySeq = new Map<number, PromptHead>(kept.map((h) => [h.seq, { ...h }]));
    const extraBySeq = new Map<number, PromptHead>();
    for (const h of extra) {
      if (h.seq < from || h.seq >= before) continue;
      const existing = bySeq.get(h.seq);
      if (!existing) extraBySeq.set(h.seq, h);
      else if (h.reply && !existing.reply) existing.reply = h.reply.slice(0, REPLY_HEAD_CHARS);
    }
    const merged = [...bySeq.values(), ...extraBySeq.values()].sort((a, b) => a.seq - b.seq);
    const seen = new Set<string>();
    return merged.map((h) => {
      const out: PromptHead = { seq: h.seq, at: h.at, text: h.text };
      if (h.promptId && !seen.has(h.promptId)) {
        seen.add(h.promptId);
        out.promptId = h.promptId;
      }
      if (h.others) out.others = true;
      if (h.reply) out.reply = h.reply.slice(0, REPLY_HEAD_CHARS);
      return out;
    });
  }

  test("of, persons (including sliced and all-others), and merged match reference across 30 randomized trials", () => {
    const rng = makeRng(0x38a2);
    const longReply = "r".repeat(REPLY_HEAD_CHARS + 25);

    // Sparse optional columns starting mid-array
    const sparse = PromptHeads.of([
      { seq: 1, at: 10, text: "a" },
      { seq: 2, at: 20, text: "b", promptId: "p1", reply: longReply },
      { seq: 3, at: 30, text: "c", promptId: "p1", others: true },
      { seq: 4, at: 40, text: "d" },
    ]);
    expect(PromptHeads.promptId(sparse, 0)).toBeUndefined();
    expect(PromptHeads.promptId(sparse, 1)).toBe("p1");
    expect(PromptHeads.promptId(sparse, 2)).toBeUndefined();
    expect(PromptHeads.reply(sparse, 1)).toHaveLength(REPLY_HEAD_CHARS);

    // All others -> empty persons; only-others ids/replies omitted
    const allOthers = PromptHeads.of([
      { seq: 1, at: 10, text: "x", promptId: "px", others: true, reply: "rx" },
      { seq: 2, at: 20, text: "y", promptId: "py", others: true, reply: "ry" },
    ]);
    const emptyPersons = PromptHeads.persons(allOthers);
    expect(emptyPersons.length).toBe(0);
    expect(emptyPersons.promptIds).toBeUndefined();
    expect(emptyPersons.replies).toBeUndefined();

    // Sliced via `before()` preserves persons parity
    const sliced = PromptHeads.before(sparse, 4);
    expect(toList(PromptHeads.persons(sliced))).toEqual([
      { seq: 1, at: 10, text: "a" },
      { seq: 2, at: 20, text: "b", promptId: "p1", reply: longReply.slice(0, REPLY_HEAD_CHARS) },
    ]);

    for (let trial = 0; trial < 30; trial += 1) {
      const baseLen = Math.floor(rng() * 40);
      const baseList: PromptHead[] = [];
      let seq = 10;
      for (let i = 0; i < baseLen; i += 1) {
        seq += 5 + Math.floor(rng() * 10);
        baseList.push({
          seq,
          at: seq * 100,
          text: rng() < 0.15 ? "" : `t${i}_${trial}`,
          ...(rng() < 0.5 ? { promptId: `id_${Math.floor(rng() * 25)}` } : {}),
          ...(rng() < 0.3 ? { others: true as const } : {}),
          ...(rng() < 0.4 ? { reply: rng() < 0.2 ? longReply : `rep_${i}` } : {}),
        });
      }
      const heads = PromptHeads.of(baseList);
      expect(PromptHeads.persons(heads)).toBe(PromptHeads.persons(heads)); // WeakMap hit
      expect(toList(PromptHeads.persons(heads))).toEqual(toList(heads).filter((h) => !h.others));

      const extraLen = Math.floor(rng() * 25);
      const tailOnly = trial % 3 === 0;
      const extra: PromptHead[] = [];
      for (let i = 0; i < extraLen; i += 1) {
        const eSeq = tailOnly
          ? seq + 10 + i * 5
          : rng() < 0.3 && baseList.length > 0
            ? baseList[Math.floor(rng() * baseList.length)]!.seq
            : Math.floor(rng() * (seq + 50));
        extra.push({
          seq: eSeq,
          at: eSeq * 100,
          text: `e${i}`,
          ...(rng() < 0.5 ? { promptId: `id_${Math.floor(rng() * 30)}` } : {}),
          ...(rng() < 0.3 ? { others: true as const } : {}),
          ...(rng() < 0.5 ? { reply: rng() < 0.2 ? longReply : `erep_${i}` } : {}),
        });
      }
      const from = trial % 5 === 0 ? 40 : -Infinity;
      const before = trial % 4 === 0 ? seq - 15 : Infinity;
      const merged = PromptHeads.merged(heads, extra, from, before);
      expect(toList(merged)).toEqual(refMerged(heads, extra, from, before));
    }
  });
});

describe("Wave 38A: foldWorkflows.ts & workflowView.ts parity", () => {
  function mkAgent(id: string, overrides: Partial<WorkflowAgent> = {}): WorkflowAgent {
    return {
      id,
      name: `Agent ${id}`,
      state: "running",
      ...overrides,
    };
  }

  test("phaseAgents handles in-order, out-of-order, duplicate phaseIds, missing ids, and duplicate workflow agents", () => {
    const a1 = mkAgent("a1");
    const a2 = mkAgent("a2");
    const a3 = mkAgent("a3");
    const wf: WorkflowSummary = {
      id: "wf1",
      title: "WF",
      state: "running",
      agents: [a1, a2, a3],
      phases: [
        { id: "0", name: "InOrder", state: "running", agentIds: ["a1", "a3"] },
        { id: "1", name: "OutOfOrder", state: "running", agentIds: ["a3", "missing", "a1", "a3"] },
        { id: "2", name: "Empty", state: "pending", agentIds: [] },
      ],
    };
    expect(phaseAgents(wf, wf.phases[0]!)).toEqual([a1, a3]);
    expect(phaseAgents(wf, wf.phases[1]!)).toEqual([a1, a3]);
    expect(phaseAgents(wf, wf.phases[2]!)).toEqual([]);

    // Duplicate agent.id in workflow.agents falls back cleanly
    const dupA1 = mkAgent("a1", { name: "Dup" });
    const dupWf: WorkflowSummary = { ...wf, agents: [a1, a2, dupA1] };
    expect(phaseAgents(dupWf, wf.phases[0]!)).toEqual([a1, dupA1]);
    expect(phaseState(phaseAgents(wf, wf.phases[2]!))).toBe("pending");
    expect(tally(wf.agents).running).toBe(3);
    expect(modelName("claude-opus-4-6-20260101")).toBe("Opus 4.6");
  });

  test("createWorkflowAdapter preserves refs on steady ticks, invalidates on field edits, evicts removed nodes, and tracks resumedFrom", () => {
    const adapt = createWorkflowAdapter();
    const baseNode: Subagent = {
      id: "w1",
      kind: "workflow",
      name: "Build",
      state: "running",
      runId: "run-1",
      phases: [{ index: 0, title: "Init" }],
      workflowAgents: {},
      agents: { done: 0, started: 1, failed: 0, queued: 0 },
      progressVersion: 1,
    } as Subagent;
    const node2: Subagent = { ...baseNode, id: "w2", name: "Resume" } as Subagent;

    const r1 = adapt([baseNode, node2], "s1");
    expect(r1).toHaveLength(2);
    expect(r1[0]!.resumedFrom).toBeUndefined();
    expect(r1[1]!.resumedFrom).toBe("w1");

    // Cloned nodes with identical field values keep exact array reference
    const r2 = adapt([{ ...baseNode }, { ...node2 }], "s1");
    expect(r2).toBe(r1);

    // Changing any tracked field rebuilds that workflow
    const r3 = adapt([{ ...baseNode, progressVersion: 2 }, { ...node2 }], "s1");
    expect(r3).not.toBe(r1);
    expect(r3[0]).not.toBe(r1[0]);
    expect(r3[1]).toBe(r1[1]);

    // Removing w1 clears resumedFrom on w2 and evicts w1 from cache
    const r4 = adapt([{ ...node2 }], "s1");
    expect(r4).toHaveLength(1);
    expect(r4[0]!.resumedFrom).toBeUndefined();
  });

  test("workflowSignals detects capacity only for >=2 distinct matching agents within 120s window", () => {
    const now = 500_000;
    const wf: WorkflowSummary = {
      id: "w1",
      title: "WF",
      state: "running",
      agents: [
        mkAgent("a1", { state: "running", lastProgressAt: now - 120_000 }),
        mkAgent("a2", { state: "running", lastProgressAt: now - 119_999 }),
      ],
      phases: [],
    };
    const sameAgentTwice = workflowSignals([wf], now, {
      daemonId: "d1",
      errors: [
        { daemonId: "d1", agentId: "a1", at: now - 10_000, reason: "HTTP 503" },
        { daemonId: "d1", agentId: "a1", at: now - 5_000, reason: "429" },
        { daemonId: "d2", agentId: "a2", at: now - 5_000, reason: "exhausted" },
        { daemonId: "d1", agentId: "a3", at: now - 120_001, reason: "503" },
      ],
    });
    expect(sameAgentTwice.capacity).toBe(false);
    expect([...sameAgentTwice.idle]).toEqual(["a1"]);

    const twoDistinct = workflowSignals([wf], now, {
      daemonId: "d1",
      errors: [
        { daemonId: "d1", agentId: "a1", at: now - 10_000, reason: "HTTP 503" },
        { daemonId: "d1", agentId: "a2", at: now - 5_000, reason: "capacity exhausted" },
      ],
    });
    expect(twoDistinct.capacity).toBe(true);
  });

  test("workflowView sharedModel, cardCount, runningPhases, looksLikeCommand, agentLine, cardLine, splitAgents", () => {
    // Homogeneous fast path
    const homo = [
      mkAgent("a1", { model: "claude-opus-4-6", effort: "high" }),
      mkAgent("a2", { model: "claude-opus-4-6", effort: "high" }),
    ];
    expect(workflowModel(homo)).toBe("claude-opus-4-6");
    expect(sharedModel(homo)).toEqual({ model: "claude-opus-4-6", effort: "high" });

    // Mixed with tie breaks in insertion order
    const mixed = [mkAgent("a1", { model: "mA", effort: "low" }), mkAgent("a2", { model: "mB", effort: "high" })];
    expect(sharedModel(mixed)).toEqual({ model: "mA", effort: "low" });

    // looksLikeCommand ASCII + unicode whitespace & non-ASCII text
    expect(looksLikeCommand("git status")).toBe(true);
    expect(looksLikeCommand("git\u00a0status")).toBe(true);
    expect(looksLikeCommand("FOO=bar\tbaz")).toBe(true);
    expect(looksLikeCommand("./run.sh")).toBe(true);
    expect(looksLikeCommand("— Investigating unicode prose")).toBe(false);
    expect(looksLikeCommand("Plain status message")).toBe(false);

    // cardLine live single vs multiple & finished tie-breaking by locale id
    const finA = mkAgent("b_agent", { state: "completed", lastProgressAt: 1000, result: "Output B" });
    const finB = mkAgent("a_agent", { state: "completed", lastProgressAt: 1000, result: "Output A" });
    const finWf: WorkflowSummary = {
      id: "wf_done",
      title: "Done",
      state: "completed",
      agents: [finA, finB],
      phases: [{ id: "0", name: "P", state: "completed", agentIds: ["b_agent", "a_agent"] }],
    };
    expect(splitAgents(finWf.agents).finished.map((a) => a.id)).toEqual(["a_agent", "b_agent"]);
    expect(cardLine(finWf)).toEqual({ agent: "Agent a_agent", line: "Output A" });
    expect(runningPhases(finWf)).toEqual([]);
    expect(cardCount(finWf)).toEqual({ kind: "total", done: 2, total: 2 });

    const singleLive: WorkflowSummary = {
      id: "wf_live",
      title: "Live",
      state: "running",
      agents: [mkAgent("live1", { state: "running", lastMessage: "git diff", doing: "Reviewing diff" })],
      phases: [{ id: "0", name: "P", state: "running", agentIds: ["live1"] }],
    };
    expect(agentLine(singleLive.agents[0]!)).toBe("Reviewing diff");
    expect(cardLine(singleLive)).toEqual({ agent: "Agent live1", line: "Reviewing diff" });
    expect(runningPhases(singleLive)).toHaveLength(1);
    expect(cardCount(singleLive).kind).toBe("progress");
  });
});

describe("Wave 38A: session-info/native/tasks.ts parity & edge cases", () => {
  const t = (key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key);

  test("tasksSection handles empty, running/finished workflows, servers, commands, scheduled, and closed vs open finished", () => {
    const emptyInput: TasksSectionInput = {
      open: true,
      local: true,
      processes: [],
      transcriptTasks: [],
      listed: true,
      workflows: [],
      scheduled: [],
      now: 100_000,
    };
    expect(tasksSection(emptyInput, new NativeInfoActions(), t as never)).toBeUndefined();

    const wfRun: WorkflowSummary = {
      id: "w1",
      title: "RunWF",
      state: "running",
      startedAt: 50_000,
      tokens: 12_000,
      agents: [
        { id: "a1", name: "Alpha", state: "running", model: "claude-opus-4-6", effort: "high", startedAt: 60_000 },
        {
          id: "a2",
          name: "Beta",
          state: "completed",
          model: "claude-sonnet-4-6",
          effort: "low",
          elapsedMs: 5000,
          result: "Done",
        },
      ],
      phases: [{ id: "0", name: "Phase 0", state: "running", agentIds: ["a1", "a2"] }],
    };
    const wfDone: WorkflowSummary = {
      id: "w2",
      title: "DoneWF",
      state: "completed",
      elapsedMs: 10_000,
      agents: [{ id: "a3", name: "Gamma", state: "completed" }],
      phases: [{ id: "0", name: "Phase 0", state: "completed", agentIds: ["a3"] }],
    };

    const baseInput: TasksSectionInput = {
      open: true,
      local: true,
      listed: true,
      now: 100_000,
      workflows: [wfRun, wfDone],
      processes: [
        {
          id: "srv1",
          command: "vite --port 5173 --port 5174",
          state: "running",
          startedAt: 80_000,
          preview: { url: "http://localhost:5173/", port: 5173 },
        },
        { id: "cmd1", command: "bun test", state: "exited", startedAt: 10_000, endedAt: 20_000 },
        { id: "cmd2", command: "bun build", state: "exited", startedAt: 30_000, endedAt: 40_000 },
      ],
      transcriptTasks: [],
      scheduled: [
        { id: "sc1", kind: "cron", cron: "*/5 * * * *", text: "Every 5m", startedAt: 90_000 },
        { id: "sc2", kind: "wakeup", text: "Past", startedAt: 10_000, dueAt: 35_000 },
      ],
      finishedOpen: false,
      onFinishedOpen: () => {},
      onPhase: () => {},
      onOpenWorkflowAgent: () => {},
      onStopWorkflow: async () => {},
      onStopProcess: async () => {},
    };

    const closed = tasksSection(baseInput, new NativeInfoActions(), t as never)!;
    expect(closed.rows.some((r) => r.id === "workflows.finished")).toBe(true);
    expect(closed.rows.some((r) => r.id === "server:srv1" && r.trailing === ":5173 :5174")).toBe(true);
    expect(closed.rows.some((r) => r.id === "finished")).toBe(true);
    expect(closed.rows.some((r) => r.id === "scheduled:sc2")).toBe(false);

    const open = tasksSection({ ...baseInput, finishedOpen: true }, new NativeInfoActions(), t as never)!;
    const finishedStart = open.rows.findIndex((r) => r.id === "finished");
    const endedIds = open.rows.slice(finishedStart + 1).map((r) => r.id);
    // Latest first: cmd2 (40_000) > sc2 (35_000) > cmd1 (20_000)
    expect(endedIds).toEqual(["command:cmd2", "scheduled:sc2", "command:cmd1"]);

    // reconcileNativeWorkflowPhases preserves reference on steady state & updates on removal
    const p1 = reconcileNativeWorkflowPhases([wfRun, wfDone], {});
    expect(p1["w1/0"]).toEqual({ started: true, open: true });
    expect(p1["w2/0"]).toEqual({ started: true, open: false });
    expect(reconcileNativeWorkflowPhases([wfRun, wfDone], p1)).toBe(p1);
    const p2 = reconcileNativeWorkflowPhases([wfRun], p1);
    expect(p2).not.toBe(p1);
    expect(Object.keys(p2)).toEqual(["w1/0"]);
  });
});

describe("Wave 38A: home-channels/transcript/rows.ts parity & edge cases", () => {
  test("monotone reader envelope, NaN seq safety, out-of-order seqs, and RowCache parity", () => {
    const rng = makeRng(0x38a3);
    const participants: HomeParticipant[] = [
      { id: "me", kind: "human", name: "Me", chief: false },
      { id: "a", kind: "human", name: "Alice", chief: false },
      { id: "b", kind: "agent", name: "Bot", chief: false },
      { id: "c", kind: "human", name: "Cara", chief: false },
      { id: "d", kind: "human", name: "Dan", chief: false },
    ];
    const conv: HomeConversation = {
      id: "c1",
      owner: "local",
      title: "Group",
      kind: "group",
      participants,
      lastSeq: 100,
      rev: 1,
      updatedAt: 1_760_000_000_000,
      unread: 0,
      mentions: 0,
      muted: false,
      pinned: false,
    };

    const readCursors = {
      me: { seq: 100, at: 999 },
      d: { seq: 50, at: 500 },
      a: { seq: 30, at: 100 },
      b: { seq: 20, at: 200 },
      c: { seq: Number.NaN, at: 300 },
    };
    const readers = readersOf(readCursors, "me");
    expect(readers.map((r) => r.id)).toEqual(["a", "b", "c", "d"]);

    // Include ascending, out-of-order, and NaN seqs + single-part out-of-range reaction + multi-part attachments
    const messages: HomeMessage[] = [
      {
        id: "m1",
        conversation: "c1",
        seq: 10,
        author: "me",
        createdAt: 1_760_000_000_000,
        retracted: false,
        parts: [{ type: "text", text: "hi", mentions: [] }],
        reactions: [
          { partIndex: 0, value: "👍", author: "a" },
          { partIndex: 2, value: "🔥", author: "b" },
        ],
      },
      {
        id: "m2",
        conversation: "c1",
        seq: Number.NaN,
        author: "me",
        createdAt: 1_760_000_010_000,
        retracted: false,
        parts: [{ type: "text", text: "nan seq", mentions: [] }],
        reactions: [],
      },
      {
        id: "m3",
        conversation: "c1",
        seq: 40,
        author: "me",
        createdAt: 1_760_000_020_000,
        retracted: false,
        parts: [{ type: "text", text: "after nan", mentions: [] }],
        reactions: [],
      },
      {
        id: "m4",
        conversation: "c1",
        seq: 25, // out-of-order rewind
        author: "me",
        createdAt: 1_760_000_030_000,
        retracted: false,
        parts: [{ type: "text", text: "rewind", mentions: [] }],
        reactions: [],
      },
      {
        id: "m5",
        conversation: "c1",
        seq: 60,
        author: "me",
        createdAt: 1_760_000_040_000,
        retracted: false,
        parts: [{ type: "text", text: "delivered", mentions: [] }],
        reactions: [],
      },
    ];

    const data: TranscriptData = { me: "me", conversation: conv, messages, readCursors };
    const rows = transcriptRows(data, 1_760_000_100_000);
    const bubbles = rows.filter((r): r is Extract<(typeof rows)[number], { kind: "bubble" }> => r.kind === "bubble");

    // Verify exact parity with direct deliveryOf() + receiptTargets()
    const failed = new Set<string>();
    const expectedDeliveries = new Map<string, Delivery>();
    for (const m of messages) {
      const d = deliveryOf(m, "me", failed, readers);
      if (d) expectedDeliveries.set(m.id, d);
    }
    for (const b of bubbles) {
      expect(b.delivery).toEqual(expectedDeliveries.get(b.message.id));
    }
    // Single-part reaction filtering dropped partIndex: 2
    expect(bubbles[0]!.reactions).toHaveLength(1);
    expect(bubbles[0]!.reactions[0]!.value).toBe("👍");

    const expectedReceipts = receiptTargets(messages, expectedDeliveries);
    const actualReceipts = rows.filter(
      (r): r is Extract<(typeof rows)[number], { kind: "receipt" }> => r.kind === "receipt",
    );
    expect(actualReceipts.map((r) => [r.key.slice("receipt:".length), r.receipt, r.at])).toEqual(
      [...expectedReceipts.entries()].map(([id, rec]) => [id, rec.receipt, rec.at]),
    );

    // RowCache keeps rows on same conversation, and resets when participant name changes
    const cache = new RowCache();
    const r1 = transcriptRows(data, 1_760_000_100_000, cache);
    const r2 = transcriptRows(data, 1_760_000_100_000, cache);
    expect(r2).toEqual(r1);
    for (let i = 0; i < r1.length; i += 1) expect(r2[i]).toBe(r1[i]);

    const renamedConv: HomeConversation = {
      ...conv,
      participants: participants.map((p) => (p.id === "a" ? { ...p, name: "Alicia" } : p)),
    };
    const r3 = transcriptRows({ ...data, conversation: renamedConv }, 1_760_000_100_000, cache);
    expect(r3[0]).not.toBe(r1[0]);

    // Randomized reader envelopes vs direct deliveryOf
    for (let trial = 0; trial < 20; trial += 1) {
      const cursors: Record<string, { seq: number; at: number }> = {};
      for (let r = 0; r < 8; r += 1) {
        cursors[`u${r}`] = { seq: Math.floor(rng() * 50), at: 1000 + r * 10 };
      }
      const rdr = readersOf(cursors, "me");
      const randMsgs: HomeMessage[] = Array.from({ length: 30 }, (_, i) => ({
        id: `rm_${i}`,
        conversation: "c1",
        seq: trial % 2 === 0 ? i * 2 : Math.floor(rng() * 60),
        author: rng() < 0.7 ? "me" : "u1",
        createdAt: 1_760_000_000_000 + i * 5000,
        retracted: false,
        parts: [{ type: "text", text: `m${i}`, mentions: [] }],
        reactions: [],
      }));
      const out = transcriptRows(
        { me: "me", conversation: conv, messages: randMsgs, readCursors: cursors },
        1_760_001_000_000,
      );
      for (const row of out) {
        if (row.kind === "bubble") {
          expect(row.delivery).toEqual(deliveryOf(row.message, "me", failed, rdr));
        }
      }
    }
  });
});

describe("Wave 38A: projectCapsModel.ts parity & edge cases", () => {
  const floatRank = (chat: CapChat) =>
    chat.pinned ? 0 : chat.state === "waiting" ? 1 : chat.state === "unread" ? 2 : 3;

  function referenceLayout(chats: readonly CapChat[]) {
    const floated = chats.filter((chat) => floatRank(chat) < 3).sort((a, b) => floatRank(a) - floatRank(b));
    const quietTotal = chats.filter((chat) => !isActive(chat)).length;
    const pageCounts: number[] = [];
    for (let left = quietTotal - RECENT_CAP; left > 0; left -= PAGE_SIZE) pageCounts.push(Math.min(PAGE_SIZE, left));
    if (pageCounts.length > 0 && pageCounts[pageCounts.length - 1] === 1) {
      pageCounts.pop();
      if (pageCounts.length > 0) pageCounts[pageCounts.length - 1]! += 1;
    }
    const pageOf = (quietIndex: number) => {
      let end = quietTotal - pageCounts.reduce((sum, count) => sum + count, 0);
      if (quietIndex < end) return 0;
      for (let page = 0; page < pageCounts.length; page += 1) {
        end += pageCounts[page]!;
        if (quietIndex < end) return page + 1;
      }
      return pageCounts.length;
    };
    const rows = floated.map((chat) => ({ chat, page: 0 }));
    let quiet = 0;
    for (const chat of chats) {
      if (floatRank(chat) < 3) continue;
      if (isActive(chat)) rows.push({ chat, page: 0 });
      else rows.push({ chat, page: pageOf(quiet++) });
    }
    return { rows, pages: pageCounts.length, pageCounts };
  }

  const mkChat = (
    id: string,
    state: CapChat["state"],
    extra: Partial<Pick<CapChat, "pinned" | "selected">> = {},
  ): CapChat => ({
    id,
    title: id,
    harness: "claude",
    age: "1m",
    state,
    ...extra,
  });

  test("layoutProject and moreLabel match reference across every quietTotal 0..80 including fold boundaries", () => {
    for (let quietCount = 0; quietCount <= 80; quietCount += 1) {
      const chats: CapChat[] = [
        mkChat("u1", "unread"),
        mkChat("w1", "waiting"),
        mkChat("p1", "idle", { pinned: true }),
        mkChat("r1", "running"),
        mkChat("s1", "idle", { selected: true }),
        ...Array.from({ length: quietCount }, (_, i): CapChat => mkChat(`q_${i}`, "idle")),
        mkChat("p2", "waiting", { pinned: true }),
      ];
      const actual = layoutProject(chats);
      const expected = referenceLayout(chats);
      expect(actual).toEqual(expected);

      for (let open = -2; open <= actual.pages + 1; open += 1) {
        const expectedLabel =
          actual.pages === 0
            ? null
            : open >= actual.pages
              ? { kind: "less" as const }
              : {
                  kind: "more" as const,
                  count: Math.min(
                    PAGE_SIZE,
                    actual.pageCounts.slice(open).reduce((a, b) => a + b, 0),
                  ),
                };
        expect(moreLabel(actual, open)).toEqual(expectedLabel);
      }
    }
  });

  test("needsYou orders waiting before unread across projects and caps at NEEDS_YOU_CAP", () => {
    const projects: CapProject[] = [
      {
        id: "p1",
        name: "Project 1",
        chats: [mkChat("a", "unread"), mkChat("b", "waiting"), mkChat("c", "idle")],
      },
      {
        id: "p2",
        name: "Project 2",
        chats: [mkChat("d", "waiting"), mkChat("e", "unread"), mkChat("f", "waiting"), mkChat("g", "waiting")],
      },
    ];
    const res = needsYou(projects);
    expect(res.shown).toHaveLength(NEEDS_YOU_CAP);
    expect(res.shown.map((c) => c.id)).toEqual(["b", "d", "f"]);
    expect(res.rest.map((c) => c.id)).toEqual(["g", "a", "e"]);
    expect(res.more).toBe(3);
  });
});
