import { describe, expect, test } from "bun:test";
import {
  anchorSeq,
  heldReaderPlace,
  heldWarmAnchor,
  warmAnchor,
  warmAnchorTop,
} from "../src/agent-session/acpmux/transcript/scrollAnchors";
import {
  CheckpointRpcError,
  checkpointList,
  checkpointRecord,
  mutationEnvelope,
  supportsCheckpointCapability,
} from "../src/agent-session/acpmux/checkpoints/protocol";
import { peerCopyTail } from "../src/agent-session/acpmux/peerCopy";
import { readFullPath, readPath } from "../src/agent-session/acpmux/conversation/readPath";
import {
  subagentChipFacts,
  type SubagentChipInput,
} from "../src/agent-session/acpmux/subagents/subagentForkChipsModel";
import { machineAutoCloud, peerResourcesFromStatus } from "../src/agent-session/acpmux/machineResources";
import { AdaptiveRenderRate } from "../src/agent-session/acpmux/renderPacing";
import {
  CHAT_DETAILS,
  detailParts,
  isGeminiThoughtSession,
  showsHooks,
  showsThoughts,
  type ChatDetail,
  type ThoughtSession,
} from "../src/agent-session/acpmux/chatDetail";
import { layoutGeometry } from "../src/agent-session/acpmux/model";
import { translate } from "../src/agent-session/acpmux/i18n";

describe("wave 62b: transcript/scrollAnchors", () => {
  const shown = Array.from({ length: 40 }, (_, i) => ({ id: i === 0 ? "" : `row-${i}` }));
  const tops = Float64Array.from({ length: 40 }, (_, i) => i * 50);
  const heights = Float64Array.from({ length: 40 }, () => 50);
  const placed = { tops, heights, totalHeight: 2000 };

  function refWarmAnchorTop(anchor: string): number | undefined {
    const [offset, hint, id] = anchor.split("\n");
    if (id === undefined) return undefined;
    const at = Number(hint);
    const index = shown[at]?.id === id ? at : shown.findIndex((row) => row.id === id);
    return index < 0 ? undefined : layoutGeometry(placed).topAt(index) + Number(offset);
  }

  test("differential parity for warmAnchorTop and heldWarmAnchor across hits, misses, floats, negatives, and malformed anchors", () => {
    const anchors = [
      warmAnchor(placed, shown, 512, 8),
      "12\n15\nrow-15",
      "-8\n15\nrow-15",
      "12.5\n15\nrow-15",
      "12\n2\nrow-35",
      "0\n0\n",
      "4\n99\n",
      "12\n2\nrow-10\nextra-line",
      "bad\n15\nrow-15",
      "\n\n",
      "only-one-part",
      "two\nparts",
      "12\n-1\nrow-5",
      "12\nnotanint\nrow-5",
      "12\n15\nmissing-id",
      "",
    ];

    for (const anchor of anchors) {
      const expectedTop = refWarmAnchorTop(anchor);
      const actualTop = warmAnchorTop(placed, shown, anchor);
      if (Number.isNaN(expectedTop)) expect(actualTop).toBeNaN();
      else expect(actualTop).toBe(expectedTop);

      const expectedHeld = anchor === "" || expectedTop !== undefined ? anchor : "";
      expect(heldWarmAnchor(placed, shown, anchor)).toBe(expectedHeld);
    }
  });

  test("heldReaderPlace handles empty rows, empty id, found row, and missing row", () => {
    expect(heldReaderPlace({ rowId: "row-10", offset: 15 }, [], placed)).toBeUndefined();
    expect(heldReaderPlace({ rowId: "", offset: 7 }, shown, placed)).toEqual({ top: 7, found: true });
    expect(heldReaderPlace({ rowId: "row-10", offset: 15 }, shown, placed)).toEqual({ top: 515, found: true });
    expect(heldReaderPlace({ rowId: "missing", offset: 15 }, shown, placed)).toEqual({ top: 0 });
  });

  test("anchorSeq returns empty object for invalid seqs and { seq } for positive safe integers", () => {
    expect(anchorSeq(undefined)).toEqual({});
    expect(anchorSeq(0)).toEqual({});
    expect(anchorSeq(-5)).toEqual({});
    expect(anchorSeq(1.5)).toEqual({});
    expect(anchorSeq("42")).toEqual({});
    expect(anchorSeq(undefined)).toBe(anchorSeq(0));
    expect(anchorSeq(42)).toEqual({ seq: 42 });
  });
});

describe("wave 62b: checkpoints/protocol", () => {
  function rawCheckpoint(overrides: Record<string, unknown> = {}) {
    return {
      checkpoint_id: "cp-1",
      repository_id: "repo-1",
      worktree_id: "wt-1",
      ref: "refs/cmux/cp-1",
      object_id: "deadbeef",
      revision: "12",
      complete: true,
      skipped: [
        { path: "a.bin", code: "too_large", bytes: 4096 },
        { path: "b.tmp", code: "ignored" },
      ],
      skipped_total: 3,
      created_at: "2026-12-29T20:00:00Z",
      expires_at: null,
      base: { head: "abc123", branch: "main", detached: false },
      coverage: { included: 10, omitted: 2, unavailable: 0 },
      included: { tracked: 8, untracked: 2, staged_entries: 1 },
      bytes: { logical: 2048, newly_stored: 512 },
      limits: { max_bytes: 100000, max_files: 100, max_untracked_file_bytes: 50000 },
      pins: [{ pin_id: "p1", reason: "turn-1" }],
      ...overrides,
    };
  }

  test("validates valid checkpoints, checkpoint lists, candidates, and revision edge cases", () => {
    const rec0 = checkpointRecord(rawCheckpoint({ revision: "0" }));
    expect(rec0.revision).toBe("0");
    expect(rec0.skipped).toEqual([
      { path: "a.bin", code: "too_large", bytes: 4096 },
      { path: "b.tmp", code: "ignored" },
    ]);
    expect("bytes" in rec0.skipped[1]!).toBe(false);

    const list = checkpointList({
      repository_id: "repo-1",
      worktree_id: "wt-1",
      checkpoints: [rawCheckpoint({ revision: "9876543210" })],
      next_cursor: null,
      limits: { max_bytes: 1000, max_files: 10, max_untracked_file_bytes: 500 },
      candidates: [
        { path: "src/a.ts", bytes: 120, eligible: true },
        { path: "dist/b.bin", bytes: 99999, eligible: false, reason: "too_large" },
      ],
    });
    expect(list.checkpoints).toHaveLength(1);
    expect(list.candidates).toHaveLength(2);
    expect("reason" in list.candidates![0]!).toBe(false);
    expect(list.candidates![1]!.reason).toBe("too_large");

    expect(mutationEnvelope({ result: { ok: true }, revision: "0", replayed: false })).toEqual({
      result: { ok: true },
      revision: "0",
      replayed: false,
    });
    expect(supportsCheckpointCapability({ checkpoints: true })).toBe(true);
    expect(supportsCheckpointCapability({ checkpoints: false })).toBe(false);
  });

  test("rejects invalid revisions and malformed fields identically to regex validator", () => {
    const badRevisions = ["", "00", "01", "-1", "+1", "1a", " 1", "1 ", "1.0", "1\n"];
    for (const rev of badRevisions) {
      expect(() => checkpointRecord(rawCheckpoint({ revision: rev }))).toThrow();
      expect(() => mutationEnvelope({ result: null, revision: rev, replayed: false })).toThrow();
    }
    expect(() => checkpointRecord(rawCheckpoint({ skipped_total: 1 }))).toThrow();
    expect(() => checkpointRecord(rawCheckpoint({ pins: "not-an-array" }))).toThrow();
  });

  test("CheckpointRpcError preserves fields for both string code and reply object forms", () => {
    const fromCode = new CheckpointRpcError("revision.conflict", "Stale revision", "mismatch");
    expect(fromCode.code).toBe("revision.conflict");
    expect(fromCode.message).toBe("Stale revision");
    expect(fromCode.reason).toBe("mismatch");
    expect(fromCode.uncertain).toBe(true);

    const fromObj = new CheckpointRpcError({
      code: "native.timed_out",
      userMessage: "Timed out",
      details: { reason: "bridge_slow" },
      retryable: true,
      origin: "native",
    });
    expect(fromObj.code).toBe("native.timed_out");
    expect(fromObj.message).toBe("Timed out");
    expect(fromObj.reason).toBe("bridge_slow");
    expect(fromObj.retryable).toBe(true);
    expect(fromObj.origin).toBe("native");
    expect(fromObj.uncertain).toBe(true);
  });
});

describe("wave 62b: peerCopy", () => {
  test("single-pass peerCopyTail filters events, tracks lastSeq without stack spread, and rejects empty/missing peers", () => {
    expect(peerCopyTail(null, "s1")).toBeUndefined();
    expect(peerCopyTail({ peer: "", events: [{ seq: 1, kind: "x" }] }, "s1")).toBeUndefined();
    expect(peerCopyTail({ peer: "remote-box", events: [] }, "s1")).toBeUndefined();
    expect(peerCopyTail({ peer: "remote-box", events: [null, { seq: "bad", kind: "x" }] }, "s1")).toBeUndefined();

    // Large event list (20,000 events) computes lastSeq cleanly in one pass
    const events = Array.from({ length: 20_000 }, (_, i) => ({
      seq: i + 1,
      dir: "in",
      kind: "agent_message_chunk",
    }));
    const res = peerCopyTail(
      {
        peer: "remote-box",
        hasMore: false,
        lastSeq: 5,
        generation: 100,
        capturedAt: 200,
        events,
      },
      "sess-1",
    );
    expect(res).toBeDefined();
    expect(res!.copy.lastSeq).toBe(20_000);
    expect(res!.tail.historyExhausted).toBe(true);
    expect(res!.tail.usageFromSeq).toBe(0);

    // Mixed invalid entries mark historyExhausted false and preserve NaN max semantics
    const withNaN = peerCopyTail(
      {
        peer: "remote-box",
        hasMore: false,
        lastSeq: 10,
        events: [{ seq: 5, kind: "a" }, "garbage", { seq: Number.NaN, kind: "b" }, { seq: 20, kind: "c" }],
      },
      "sess-2",
    );
    expect(withNaN).toBeDefined();
    expect(withNaN!.tail.historyExhausted).toBe(false);
    expect(withNaN!.tail.events).toHaveLength(3);
    expect(withNaN!.copy.lastSeq).toBeNaN();
  });
});

describe("wave 62b: conversation/readPath", () => {
  const refReadFullPath = (path: string, command: string | undefined, cwd?: string): string => {
    if (path.startsWith("/") || path.startsWith("~") || !cwd) return path;
    if (command && /(?:^|[;&|(]\s*)cd(?:\s|$)/.test(command)) return path;
    return `${cwd.replace(/\/+$/, "")}/${path.replace(/^\.\//, "")}`;
  };

  test("differential parity for readFullPath across trailing slashes, ./, hidden files, absolute paths, and cd commands", () => {
    const cases: Array<[string, string | undefined, string | undefined]> = [
      ["src/a.ts", undefined, "/Users/dev/repo"],
      ["./src/a.ts", undefined, "/Users/dev/repo/"],
      ["./src/a.ts", undefined, "/Users/dev/repo///"],
      ["src/a.ts", undefined, "/"],
      ["./", undefined, "/Users/dev/repo"],
      [".gitignore", undefined, "/Users/dev/repo"],
      ["", undefined, "/Users/dev/repo"],
      ["/abs/path.ts", undefined, "/Users/dev/repo"],
      ["~/notes.md", undefined, "/Users/dev/repo"],
      ["src/a.ts", undefined, undefined],
      ["src/a.ts", "sed -n 1,10p src/a.ts", "/Users/dev/repo"],
      ["src/a.ts", "cd sub && cat src/a.ts", "/Users/dev/repo"],
      ["src/a.ts", "echo abcd && cat src/a.ts", "/Users/dev/repo"],
      ["src/a.ts", "(cd ..; cat src/a.ts)", "/Users/dev/repo"],
    ];

    for (const [p, cmd, cwd] of cases) {
      const tool = { id: "t", title: "Read", kind: "execute", command: cmd, status: "completed" } as never;
      expect(readFullPath(p, tool, cwd)).toBe(refReadFullPath(p, cmd, cwd));
    }
  });

  test("readPath caches both defined and undefined results with single WeakMap lookup", () => {
    const failedTool = { id: "f1", title: "Read", kind: "execute", command: "cat a.ts", status: "failed" } as never;
    expect(readPath(failedTool)).toBeUndefined();
    expect(readPath(failedTool)).toBeUndefined();

    const okTool = {
      id: "ok1",
      title: "Read",
      kind: "execute",
      command: "cat src/index.ts",
      status: "completed",
    } as never;
    expect(readPath(okTool)).toBe("src/index.ts");
    expect(readPath(okTool)).toBe("src/index.ts");
  });
});

describe("wave 62b: subagents/subagentForkChipsModel", () => {
  test("single-pass subagentChipFacts matches alias capitalization, plan exclusion, and fork lists", () => {
    const base: SubagentChipInput = {
      family: "claude",
      harness: "claude",
      chat: "Main",
      chatModel: "claude-sonnet-4-6",
      modeId: "acceptEdits",
      modes: [
        { id: "default", name: "Ask" },
        { id: "acceptEdits", name: "Accept edits" },
        { id: "plan", name: "Plan" },
      ],
      models: [
        { id: "claude-opus-4-6", name: "Opus 4.6" },
        { id: "claude-sonnet-4-6", name: "Sonnet 4.6" },
      ],
      subagentModel: "haiku",
      canFork: true,
    };
    const withFork = subagentChipFacts(base, translate);
    expect(withFork.model).toBe("Haiku");
    expect(withFork.mode).toEqual({ id: "acceptEdits", name: "Accept edits" });
    expect(withFork.follows).toBe(true);
    expect(withFork.forkModels).toEqual([
      { id: "claude-opus-4-6", name: "Opus 4.6" },
      { id: "claude-sonnet-4-6", name: "Sonnet 4.6" },
    ]);
    expect(withFork.forkModes.some((m) => m.id === "plan")).toBe(false);

    const noForkNoMode = subagentChipFacts(
      { ...base, modeId: undefined, subagentModel: "claude-opus-4-6", canFork: false },
      translate,
    );
    expect(noForkNoMode.model).toBe("Opus 4.6");
    expect("mode" in noForkNoMode).toBe(false);
    expect(noForkNoMode.forkModels).toEqual([]);
    expect(noForkNoMode.forkModes).toEqual([]);
  });
});

describe("wave 62b: machineResources", () => {
  test("peerResourcesFromStatus and machineAutoCloud filter caps and detect lowMemory without intermediate arrays", () => {
    expect(machineAutoCloud(undefined)).toBeUndefined();
    expect(machineAutoCloud({ autoCloud: { enrolled: false, caps: ["macos"] } })).toBeUndefined();
    expect(
      machineAutoCloud({ autoCloud: { enrolled: true, accepting: true, caps: ["macos", 42, null, "xcode"] } }),
    ).toEqual({
      accepting: true,
      caps: ["macos", "xcode"],
    });

    const parsed = peerResourcesFromStatus({
      peers: [
        null,
        { name: "", health: {} },
        {
          name: "unsupported-box",
          health: { unsupported: true, ram: { freeBytes: 1e9 }, pressure: { cores: 4 }, load: [1] },
        },
        {
          name: "peer-alpha",
          health: {
            ram: { freeBytes: 3.46e9 },
            load: [8.4],
            cpus: 8,
            pressure: { cores: 8, load_limit: 8, over: [123, "load high", "available RAM below 4 GB"] },
            autoCloud: { enrolled: true, accepting: false, caps: ["macos", 99] },
          },
        },
        {
          name: "peer-beta",
          health: {
            ram: { freeBytes: 16e9 },
            load: [1.2],
            pressure: { cores: 10, over: ["load ok"] },
          },
        },
      ],
    });
    expect(Object.keys(parsed)).toEqual(["peer-alpha", "peer-beta"]);
    expect(parsed["peer-alpha"]).toEqual({
      ramFreeGB: 3.5,
      load1: 8.4,
      coresBusy: 8,
      cores: 8,
      busy: true,
      lowMemory: true,
      autoCloud: { accepting: false, caps: ["macos"] },
    });
    expect(parsed["peer-beta"]).toEqual({
      ramFreeGB: 16,
      load1: 1.2,
      coresBusy: 1,
      cores: 10,
      busy: false,
      lowMemory: false,
    });
  });
});

describe("wave 62b: renderPacing", () => {
  test("AdaptiveRenderRate matches drop, send-window protection, backoff doubling, and recovery parity", () => {
    const rate = new AdaptiveRenderRate();
    const display = 1000 / 120;
    // Too few frames
    expect(rate.record(Array(29).fill(20), display, 1000)).toBeUndefined();
    // 60Hz display has no cap
    expect(rate.record(Array(40).fill(30), 1000 / 60, 1000)).toBeUndefined();

    // Send window protects against drop
    rate.sent(2000);
    expect(rate.record(Array(40).fill(18), display, 2500)).toBeUndefined();
    expect(rate.isFullRate).toBe(true);

    // Overloaded scroll outside send window drops to capped rate
    expect(rate.record(Array(40).fill(18), display, 10_000)).toBe(false);
    expect(rate.isFullRate).toBe(false);

    // Too soon to recover
    expect(rate.record(Array(40).fill(8.33), display, 15_000)).toBeUndefined();

    // After backoff with >5% late frames stays capped
    const noisy = Array.from({ length: 40 }, (_, i) => (i < 3 ? 30 : 8.33));
    expect(rate.record(noisy, display, 25_000)).toBeUndefined();
    expect(rate.isFullRate).toBe(false);

    // Smooth scroll (<=5% late frames) recovers to full rate
    const smooth = Array.from({ length: 40 }, (_, i) => (i === 0 ? 30 : 8.33));
    expect(rate.record(smooth, display, 26_000)).toBe(true);
    expect(rate.isFullRate).toBe(true);
  });
});

describe("wave 62b: chatDetail", () => {
  test("detailParts returns frozen stable objects and matches showsHooks / showsThoughts across all levels", () => {
    for (const detail of CHAT_DETAILS) {
      const a = detailParts(detail);
      const b = detailParts(detail);
      expect(a).toBe(b);
      expect(Object.isFrozen(a)).toBe(true);
      expect(showsHooks(detail)).toBe(a.hooks);
      expect(showsThoughts(detail)).toBe(a.thoughts);
    }
    // Coerced unknown detail falls back to normal semantics
    expect(detailParts("unknown" as ChatDetail)).toEqual({
      tools: true,
      thoughts: false,
      thoughtsOpen: false,
      toolsOpen: false,
      hooks: false,
    });
  });

  test("isGeminiThoughtSession and bounded cache handle >128 distinct models and brands cleanly", () => {
    const cases: Array<[ThoughtSession | undefined, boolean]> = [
      [undefined, false],
      [{ model: "gemini-2.5-pro", family: "claude" }, true],
      [{ model: "claude-opus-4-6", family: "gemini" }, false],
      [{ family: "gemini", harness: "gemini" }, true],
      [{ family: "antigravity", harness: "antigravity" }, true],
      [{ family: "claude", harness: "claude" }, false],
      [{ family: "", harness: "antigravity" }, true],
      [{ model: "", family: "codex", harness: "codex" }, false],
    ];
    for (const [session, expected] of cases) {
      expect(isGeminiThoughtSession(session)).toBe(expected);
      expect(showsThoughts("normal", session)).toBe(expected);
      expect(showsThoughts("messages", session)).toBe(false);
      expect(showsThoughts("thinking", session)).toBe(true);
    }

    // Exercise bounded cache eviction (>128 distinct entries)
    for (let i = 0; i < 160; i += 1) {
      expect(isGeminiThoughtSession({ model: `gemini-custom-${i}` })).toBe(true);
      expect(isGeminiThoughtSession({ model: `claude-custom-${i}` })).toBe(false);
      expect(isGeminiThoughtSession({ family: `custom-family-${i}`, harness: `custom-harness-${i}` })).toBe(false);
    }
    expect(isGeminiThoughtSession({ model: "gemini-2.5-flash" })).toBe(true);
  });
});
