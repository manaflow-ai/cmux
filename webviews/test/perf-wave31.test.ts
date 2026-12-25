import { describe, expect, test } from "bun:test";
import { manifestCases, experimentCases } from "../scripts/gallery/manifest";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { AgentProgressStore } from "../src/agent-session/acpmux/subagents/agentProgressSource";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import { pullRequestRowKey, transcriptPullRequests } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import type { GalleryEntry } from "../src/gallery/format";

describe("transcriptPullRequests streaming incremental parity (wave 31)", () => {
  test("streaming pullRequestRowKey matches fresh uncached parsing at every single-character and chunk boundary", () => {
    const corpus = [
      "## Summary\n\nChecked PR #12 and #123a and manaflow-ai/cmux#5678.\n",
      "See https://github.com/manaflow-ai/cmux/pull/42 and https://github.com/manaflow-ai/cmux/issues/99.\n",
      "```ts\nconst ignored = '#777';\n// PR #888 inside fence\n```\n",
      "After fence: cmux#9001, bare #321, and trailing prose without refs.",
    ].join("");

    // Test every 1-char step (worst-case boundary stress across #, /, `, digits, word boundaries, fences)
    let prev: AcpmuxRow | undefined;
    for (let len = 1; len <= corpus.length; len += 1) {
      const text = corpus.slice(0, len);
      const streamed: AcpmuxRow = { id: "a-1", version: len, at: len, kind: "assistant", streaming: true, text };
      const fresh: AcpmuxRow = { id: "a-1", version: len, at: len, kind: "assistant", streaming: true, text };
      const streamedKey = pullRequestRowKey(streamed, true, prev);
      const freshKey = pullRequestRowKey(fresh, true);
      expect(streamedKey).toBe(freshKey);
      prev = streamed;
    }

    // Settling identical text flips the streaming flag in the key without losing findings
    const settled: AcpmuxRow = {
      id: "a-1",
      version: corpus.length + 1,
      at: corpus.length + 1,
      kind: "assistant",
      streaming: false,
      text: corpus,
    };
    const freshSettled: AcpmuxRow = { ...settled };
    expect(pullRequestRowKey(settled, true, prev)).toBe(pullRequestRowKey(freshSettled, true));
    expect(pullRequestRowKey(settled, true, prev)).not.toBe(pullRequestRowKey(prev, true));

    const prs = transcriptPullRequests([settled], { folder: "manaflow-ai/cmux", replies: true });
    expect(prs.map((p) => `${p.repo}#${p.number}:${p.kind ?? "any"}`)).toEqual([
      "manaflow-ai/cmux#42:pullRequest",
      "manaflow-ai/cmux#99:issue",
      "manaflow-ai/cmux#5678:any",
      "manaflow-ai/cmux#12:pullRequest",
      "manaflow-ai/cmux#9001:any",
      "manaflow-ai/cmux#321:any",
    ]);
  });

  test("unclosed code fence followed by plain prose and then closing fence + PR ref matches fresh parsing", () => {
    const steps = [
      "Intro prose.\n```\n#111\n",
      "Intro prose.\n```\n#111\nstill inside fence without backticks",
      "Intro prose.\n```\n#111\nstill inside fence without backticks\n```\n",
      "Intro prose.\n```\n#111\nstill inside fence without backticks\n```\nnow #222",
      "Intro prose.\n```\n#111\nstill inside fence without backticks\n```\nnow #222 and done.",
    ];
    let prev: AcpmuxRow | undefined;
    for (let i = 0; i < steps.length; i += 1) {
      const row: AcpmuxRow = { id: "a-2", version: i + 1, at: i, kind: "assistant", streaming: true, text: steps[i]! };
      const fresh: AcpmuxRow = { ...row };
      expect(pullRequestRowKey(row, true, prev)).toBe(pullRequestRowKey(fresh, true));
      prev = row;
    }
  });
});

describe("AgentProgressStore zero-allocation structure diffing (wave 31)", () => {
  const baseAgent = (): Subagent =>
    ({
      id: "sub-1",
      name: "worker-1",
      parent: "root",
      kind: "agent",
      state: "running",
      action: "Read",
      actionShell: undefined,
      actionKind: "read",
      endedAt: undefined,
      agentId: "ag-1",
      harness: "claude",
      task: "Audit",
      startedAt: 1000,
      background: false,
      command: undefined,
      lastMessage: "Working",
      quietSince: undefined,
      tokens: 10,
      toolUses: 1,
    }) as Subagent;

  test("preserves structureVersion on steady-state progress updates and distinguishes undefined vs negative quietSince", () => {
    const store = new AgentProgressStore();
    store.updateAgent(baseAgent());
    expect(store.structureVersion).toBe(1);

    // Token/toolUse updates alone must not bump structureVersion
    store.updateAgent({ ...baseAgent(), tokens: 200, toolUses: 9 });
    expect(store.structureVersion).toBe(1);

    // undefined -> negative quietSince (-1 -> bucket -1) must bump structureVersion
    store.updateAgent({ ...baseAgent(), quietSince: -1 });
    expect(store.structureVersion).toBe(2);

    // Same 30s bucket stays steady
    store.updateAgent({ ...baseAgent(), quietSince: -100 });
    expect(store.structureVersion).toBe(2);

    // Crossing into bucket 0 (quietSince = 0) bumps structureVersion
    store.updateAgent({ ...baseAgent(), quietSince: 0 });
    expect(store.structureVersion).toBe(3);

    // Same bucket 0 stays steady
    store.updateAgent({ ...baseAgent(), quietSince: 29_999 });
    expect(store.structureVersion).toBe(3);

    // Crossing into bucket 1 (30_000) bumps structureVersion
    store.updateAgent({ ...baseAgent(), quietSince: 30_000 });
    expect(store.structureVersion).toBe(4);

    // Back to undefined bumps structureVersion
    store.updateAgent({ ...baseAgent(), quietSince: undefined });
    expect(store.structureVersion).toBe(5);
  });
});

describe("gallery manifest hoisted metrics & limit parity (wave 31)", () => {
  const mkEntry = (id: string, variants: string[], withExp = false): GalleryEntry =>
    ({
      id,
      title: id,
      area: "Test",
      host: "component",
      variants: Object.fromEntries(variants.map((v) => [v, { label: v }])),
      ...(withExp
        ? {
            experiment: {
              definition: { id: `exp-${id}`, arms: { a: {}, b: {} } },
              script: [{ label: "step1" }],
            },
          }
        : {}),
    }) as unknown as GalleryEntry;

  test("honors integer, fractional, and zero limits and deduplicates experiment entries first-wins", () => {
    const entries = [
      mkEntry("first", ["v1", "v2"], true),
      mkEntry("first", ["v1"], false),
      mkEntry("second", ["v1", "v2"], false),
    ];

    const allWindow = manifestCases(entries, { frame: "window" });
    expect(allWindow.length).toBe(10); // (2 + 1 + 2) variants * 2 default themes
    expect(manifestCases(entries, { frame: "window", limit: 3 })).toEqual(allWindow.slice(0, 3));
    expect(manifestCases(entries, { frame: "window", limit: 2.7 })).toEqual(allWindow.slice(0, 2));
    expect(manifestCases(entries, { frame: "window", limit: 0 })).toEqual(allWindow);
    expect(manifestCases(entries, { frame: "window", limit: 0.5 })).toEqual([]);

    const exp = experimentCases(entries, {});
    expect(exp.length).toBeGreaterThan(0);
    // Every emitted experiment case comes from the first entry with id "first" (which has experiment)
    expect(exp.every((c) => c.params.entry === "first")).toBe(true);
  });
});
