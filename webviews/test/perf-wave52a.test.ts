// l10n-allow-file: pure TS performance differential & edge-case tests; no shipped UI strings.
import { describe, expect, test } from "bun:test";
import {
  agentDisplayName,
  agentName,
  chatAgentName,
  knownAgentName,
  modelChipFallback,
} from "../src/agent-session/acpmux/agents";
import {
  CLOUD_SIZES,
  cloudPlanFromReply,
  cloudPlansNamed,
  cloudSizeLocked,
  isCloudPlanId,
  isCloudSize,
  primaryCloudPlan,
  sizeFits,
} from "../src/agent-session/acpmux/cloudPlans";
import {
  cloudV2Agent,
  cloudV2Machine,
  cloudV2Model,
  cloudV2ModelId,
  cloudV2ModelUnnamed,
  cloudV2On,
  cloudV2OwnModels,
  cloudV2PickerCatalog,
  cloudV2PickerEntries,
  cloudV2RepositoryWords,
  cloudV2Sessions,
  cloudV2Summary,
  cloudV2TerminalName,
  cloudV2ToolCommand,
} from "../src/agent-session/acpmux/cloudV2";
import { chatProject, internalFolder } from "../src/agent-session/acpmux/session-info/chatFolders";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { ChiefTranscript } from "../src/chief-web/transcript";
import { DraftBook } from "../src/pages/home-channels/drafts";
import type { HomeDraftItem, HomeMessage } from "../src/pages/home-channels/types";
import { quoteLines, type QuoteSourceMap } from "../src/pages/markdown/selectionQuote";
import {
  checkEnvelope,
  decodeBinaryFrame,
  decodeEnvelope,
  encodeBinaryFrame,
  encodeEnvelope,
  EnvelopeError,
  exceedsMessageLimit,
  MAX_U32,
  utf8ByteLength,
} from "../src/protocol/envelope";

describe("Wave 52A: cloudV2", () => {
  test("cloudV2On, cloudV2Model, cloudV2Agent, cloudV2ModelId, cloudV2ModelUnnamed", () => {
    expect(cloudV2On(undefined)).toBe(false);
    expect(cloudV2On([{ id: "claude" }, { id: "codex" }])).toBe(false);
    expect(cloudV2On([{ id: "claude" }, { id: "cloud-v2" }])).toBe(true);

    expect(cloudV2Model("claude-sr", "claude", "opus")).toBe("claude/opus");
    expect(cloudV2Model("codex", undefined, "")).toBe("codex/default");
    expect(cloudV2Model("gemini", "gemini", "pro")).toBeUndefined();

    expect(cloudV2Agent(undefined)).toBeUndefined();
    expect(cloudV2Agent("claude")).toBeUndefined();
    expect(cloudV2Agent("/claude")).toBeUndefined();
    expect(cloudV2Agent("gemini/pro")).toBeUndefined();
    expect(cloudV2Agent("claude/opus")).toBe("claude");
    expect(cloudV2Agent("codex/gpt-5")).toBe("codex");

    expect(cloudV2ModelId("claude/opus")).toBe("opus");
    expect(cloudV2ModelId("bare-model")).toBe("bare-model");
    expect(cloudV2ModelUnnamed(undefined)).toBe(true);
    expect(cloudV2ModelUnnamed("claude/default")).toBe(true);
    expect(cloudV2ModelUnnamed("claude/opus")).toBe(false);
  });

  test("cloudV2OwnModels preserves reference when all match and filters other listed agents", () => {
    const allClaude = [
      { id: "claude/opus" },
      { id: "claude/sonnet" },
      { id: "bare-custom" },
      { id: "unknown-provider/foo" },
      { id: "/leading-slash" },
    ];
    expect(cloudV2OwnModels(allClaude, "claude")).toBe(allClaude);
    expect(cloudV2OwnModels(allClaude, undefined)).toBe(allClaude);

    const mixed = [
      { id: "claude/opus" },
      { id: "codex/gpt-5" },
      { id: "gemini/pro" },
      { id: "claude/sonnet" },
      { id: "custom/x" },
    ];
    expect(cloudV2OwnModels(mixed, "claude").map((m) => m.id)).toEqual(["claude/opus", "claude/sonnet", "custom/x"]);
  });

  test("cloudV2Sessions and cloudV2Summary preserve object identities when unchanged", () => {
    type SessionRow = {
      harness?: string;
      hostKind?: "local" | "cloud";
      host?: string;
      model?: string;
      family?: string;
    };
    const localOnly: SessionRow[] = [
      { harness: "claude", hostKind: "local", model: "opus" },
      { harness: "codex", hostKind: "local", model: "gpt-5" },
    ];
    expect(cloudV2Sessions(localOnly, "Cloud")).toBe(localOnly);

    const v2Entry: SessionRow = { harness: "cloud-v2", hostKind: "local", model: "claude/opus" };
    const mixed: SessionRow[] = [localOnly[0]!, v2Entry];
    const first = cloudV2Sessions(mixed, "Cloud");
    const second = cloudV2Sessions(mixed, "Cloud");
    expect(first[0]).toBe(localOnly[0]);
    expect(first[1]).toEqual({
      harness: "cloud-v2",
      hostKind: "cloud",
      host: "Cloud",
      model: "claude/opus",
      family: "claude",
    });
    expect(second[1]).toBe(first[1]);

    const relabeled = cloudV2Sessions(mixed, "Cloud EU");
    expect(relabeled[1]?.host).toBe("Cloud EU");
    expect(cloudV2Summary(first[1], "Cloud")).toBe(first[1]);
  });

  test("cloudV2PickerCatalog matches reference dedupe, kin priority, and metadata inheritance", () => {
    type TestCatalogModel = {
      id: string;
      release?: string;
      name: string;
      shortName: string;
      efforts: string[];
      defaultEffort?: string;
      family?: string;
      searchText: string;
    };
    const claudeModels: TestCatalogModel[] = [
      {
        id: "opus",
        release: "claude-opus-5-5",
        name: "Opus 5.5",
        shortName: "Opus",
        efforts: ["low", "high"],
        defaultEffort: "high",
        family: "claude",
        searchText: "opus",
      },
      {
        id: "claude-opus-5-5",
        release: "other",
        name: "Duplicate Release",
        shortName: "Dup",
        efforts: [],
        searchText: "dup",
      },
      {
        id: "sonnet",
        release: "claude-sonnet-5",
        name: "Sonnet 5",
        shortName: "Sonnet",
        efforts: ["medium"],
        defaultEffort: "medium",
        family: "claude",
        searchText: "sonnet",
      },
    ];
    const catalog: {
      harnesses: { id: string; family?: string; acpmuxHarness: string | null; models: TestCatalogModel[] }[];
    } = {
      harnesses: [
        { id: "claude-sr", family: "claude", acpmuxHarness: "claude-sr", models: claudeModels },
        {
          id: "cloud-v2",
          family: "cloud-v2",
          acpmuxHarness: "cloud-v2",
          models: [
            {
              id: "claude/opus",
              name: "claude/opus",
              shortName: "claude/opus",
              efforts: [],
              searchText: "claude/opus",
            },
            {
              id: "claude/claude-opus-5-5",
              name: "claude/claude-opus-5-5",
              shortName: "claude/claude-opus-5-5",
              efforts: [],
              searchText: "claude/claude-opus-5-5",
            },
            {
              id: "claude/sonnet",
              name: "claude/sonnet",
              shortName: "claude/sonnet",
              efforts: [],
              searchText: "claude/sonnet",
            },
            {
              id: "codex/gpt-5",
              name: "codex/gpt-5",
              shortName: "codex/gpt-5",
              efforts: [],
              searchText: "codex/gpt-5",
            },
          ],
        },
      ],
    };

    const result = cloudV2PickerCatalog(catalog, (b) => b, "claude", "claude/claude-opus-5-5");
    const outModels = result.harnesses[1]!.models;
    expect(outModels.map((m) => m.id)).toEqual(["claude/claude-opus-5-5", "claude/sonnet"]);
    // First matching kin model for release "claude-opus-5-5" is `opus` (Opus 5.5), not the later id match!
    expect(outModels[0]!.name).toBe("Opus 5.5");
    expect(outModels[0]!.efforts).toEqual(["low", "high"]);
    expect(outModels[0]!.defaultEffort).toBe("high");
    expect(outModels[0]!.family).toBe("claude");
    expect(outModels[0]!.searchText).toBe("claude/claude-opus-5-5 opus 5.5");

    const noBridge = { harnesses: [catalog.harnesses[0]!] };
    expect(cloudV2PickerCatalog(noBridge, (b) => b, "claude")).toBe(noBridge);
  });

  test("cloudV2PickerEntries, cloudV2RepositoryWords, cloudV2TerminalName, cloudV2ToolCommand, cloudV2Machine", () => {
    const entries = [
      { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "opus" }] },
      { id: "cloud-v2", name: "Cloud V2", family: "cloud-v2", models: [{ id: "claude/opus" }, { id: "codex/gpt-5" }] },
    ];
    expect(cloudV2PickerEntries(entries, { harness: "claude" }, () => "Cloud").map((e) => e.id)).toEqual(["claude"]);
    const v2Entries = cloudV2PickerEntries(entries, { harness: "cloud-v2", model: "claude/opus" }, (a) =>
      a ? "Claude Code" : "Cloud",
    );
    expect(v2Entries).toHaveLength(1);
    expect(v2Entries[0]!.name).toBe("Claude Code");
    expect((v2Entries[0] as { models: { id: string }[] }).models.map((m) => m.id)).toEqual(["claude/opus"]);

    expect(cloudV2RepositoryWords("plain failure without url")).toBe("plain failure without url");
    expect(cloudV2RepositoryWords("fatal: http://127.0.0.1:8080/manaflow-ai/cmux.git not found")).toBe(
      "fatal: github.com/manaflow-ai/cmux not found",
    );
    expect(cloudV2RepositoryWords("fatal: https://[::1]:9000/org/repo/ failed")).toBe(
      "fatal: github.com/org/repo failed",
    );

    expect(cloudV2TerminalName("  /Users/alice/Projects/cmux///  ")).toBe("cmux");
    expect(cloudV2TerminalName("/Users/alice/")).toBeUndefined();
    expect(cloudV2TerminalName("/home/dev/chats/c_123")).toBeUndefined();
    expect(cloudV2TerminalName("///")).toBeUndefined();

    expect(cloudV2ToolCommand("cloudTool:terminal|s1|echo a | grep a")).toEqual({
      tool: "terminal",
      sessionId: "s1",
      run: "echo a | grep a",
    });
    expect(cloudV2ToolCommand("cloudTool:terminal|s1|   ")).toEqual({ tool: "terminal", sessionId: "s1" });
    expect(cloudV2ToolCommand("cloudTool:browser|s1|https://example.com/a|b")).toEqual({
      tool: "browser",
      sessionId: "s1",
      url: "https://example.com/a|b",
    });
    expect(cloudV2ToolCommand("cloudTool:browser|s1|javascript:alert(1)")).toEqual({
      tool: "browser",
      sessionId: "s1",
    });
    expect(cloudV2ToolCommand("other:terminal|s1")).toBeUndefined();

    const machine = cloudV2Machine(
      { harness: "cloud-v2", cloudV2: { machineId: "m1", size: { id: "md", vcpu: 4, memGiB: 8 }, status: "running" } },
      (k) => k,
      "Cloud",
      [{ id: "m1", name: "box-1", stage: "ready" }],
    );
    expect(machine).toEqual({ id: "m1", name: "box-1", stage: "ready", size: { cpu: 4, memoryMb: 8192 } });
  });
});

describe("Wave 52A: agents", () => {
  test("knownAgentName, agentDisplayName, agentName, chatAgentName, modelChipFallback edge cases", () => {
    expect(knownAgentName("")).toBeUndefined();
    expect(knownAgentName("---")).toBeUndefined();
    expect(knownAgentName("claude")).toBe("Claude Code");
    expect(knownAgentName("claude-sr2")).toBe("Claude Code");
    expect(knownAgentName("--CLAUDE_beta")).toBe("Claude Code");
    expect(knownAgentName("gemini\u00a0pro")).toBe("Antigravity");
    expect(knownAgentName("unknown-agent")).toBeUndefined();

    expect(agentDisplayName("cloud-v2")).toBe("Cloud");
    expect(agentDisplayName("my-custom_agent foo")).toBe("My Custom Agent Foo");
    expect(agentDisplayName("a-b-c")).toBe("A B C");
    expect(agentDisplayName("---")).toBe("---");
    expect(agentDisplayName("alpha\u00a0beta")).toBe("Alpha Beta");

    // Exercise bounded cache eviction past 256 entries
    for (let i = 0; i < 320; i += 1) {
      expect(agentDisplayName(`custom-harness-${i}`)).toBe(`Custom Harness ${i}`);
    }
    expect(agentDisplayName("custom-harness-0")).toBe("Custom Harness 0");

    expect(agentName("cloud-v2", "Cloud V2")).toBe("Cloud");
    expect(agentName("cloud-v2", "cloud v2")).toBe("Cloud");
    expect(agentName("cloud-v2", "cmux")).toBe("cmux");
    expect(chatAgentName({ harness: "cloud-v2", model: "claude/opus" })).toBe("Claude Code");
    expect(chatAgentName({ harness: "cloud-v2", model: "/claude" })).toBe("Cloud");
    expect(chatAgentName({ harness: "cloud-v2", model: "bare" })).toBe("Cloud");
    expect(modelChipFallback({ id: "chief", name: "Chief", models: [{ id: "default" }] }, [])).toBe("Chief");
    expect(modelChipFallback({ id: "chief", name: "Chief", models: [] }, [{ id: "real-model" }])).toBeUndefined();
  });
});

describe("Wave 52A: cloudPlans", () => {
  test("sizeFits exhaustive matrix, guards, and cloudPlansNamed order+dedupe", () => {
    for (let i = 0; i < CLOUD_SIZES.length; i += 1) {
      const a = CLOUD_SIZES[i]!;
      expect(isCloudSize(a)).toBe(true);
      expect(sizeFits(a, null)).toBe(true);
      for (let j = 0; j < CLOUD_SIZES.length; j += 1) {
        const b = CLOUD_SIZES[j]!;
        expect(sizeFits(a, b)).toBe(i <= j);
      }
    }
    expect(isCloudSize("3xl")).toBe(false);
    expect(isCloudSize(null)).toBe(false);
    expect(isCloudPlanId("next_pro")).toBe(true);
    expect(isCloudPlanId("enterprise")).toBe(false);

    expect(primaryCloudPlan(["next_plus", "next_pro", "next_max"])).toBe("next_pro");
    expect(primaryCloudPlan(["pro", "max"])).toBe("pro");
    expect(primaryCloudPlan([])).toBeUndefined();

    expect(cloudPlansNamed({ plans: ["max", "invalid", "next_pro", "max", 42, "pro", "next_pro"] })).toEqual([
      "max",
      "next_pro",
      "pro",
    ]);
    expect(cloudPlansNamed({ plans: ["unknown"] })).toBeUndefined();
    expect(cloudPlansNamed(null)).toBeUndefined();
    expect(cloudPlansNamed([])).toBeUndefined();

    expect(cloudPlanFromReply({ plan: { state: "active", id: "next_pro", max_size: "xl" } })).toEqual({
      state: "active",
      id: "next_pro",
      maxSize: "xl",
    });
    expect(cloudSizeLocked({ needed: "xl", allowed: "md", upgrade_plan: "next_max", picked: true })).toEqual({
      needed: "xl",
      allowed: "md",
      upgradePlan: "next_max",
      picked: true,
    });
  });
});

describe("Wave 52A: chatFolders", () => {
  test("internalFolder and chatProject match reference semantics on all edge cases", () => {
    const HOME_OR_ROOT = /^\/(?:(?:Users|home)(?:\/[^/]+)?)?$/;
    const cases: [string, boolean][] = [
      ["/", false],
      ["///", false],
      ["", false],
      ["relative/path", false],
      ["/Users", false],
      ["/Users/", false],
      ["/Users/alice", false],
      ["/Users/alice///", false],
      ["/home", false],
      ["/home/bob", false],
      ["/Users/alice/Projects/cmux", false],
      ["/Users/alice/Projects/cmux/", false],
      ["/Users/alice/.claude/worktrees/a", false],
      ["/Users/alice/.claude/worktrees/a", true],
      ["/Users/alice/scratch.noindex/dir", false],
      ["/Users/alice/scratch.noindex/dir", true],
      ["/Users/alice/foo/.hidden", false],
      ["/Users/alice/foo/.hidden", true],
      ["/Users/alice/not-noindex", false],
      ["/home/dev/repo", false],
    ];
    for (const [path, inGit] of cases) {
      const clean = path.length > 1 ? path.replace(/\/+$/, "") : path;
      const expected =
        !clean.startsWith("/") ||
        HOME_OR_ROOT.test(clean) ||
        (!inGit && clean.split("/").some((s) => s.startsWith(".") || s.endsWith(".noindex")));
      expect(internalFolder(path, inGit)).toBe(expected);
    }

    expect(chatProject({ sessionId: "s1", cwd: "/Users/alice/Projects/cmux/" }, "manaflow-ai/cmux")).toEqual({
      path: "/Users/alice/Projects/cmux",
      name: "cmux",
      worktree: false,
    });
    expect(chatProject({ sessionId: "s1", cwd: "/Users/alice/Projects/cmux" }, "manaflow-ai/")).toEqual({
      path: "/Users/alice/Projects/cmux",
      name: "cmux",
      worktree: false,
    });
    expect(
      chatProject(
        {
          sessionId: "s1",
          cwd: "/Users/alice/.claude/worktrees/w1/sub",
          worktree: "/Users/alice/.claude/worktrees/w1",
          branch: "main",
        },
        "org/app",
      ),
    ).toEqual({
      path: "/Users/alice/.claude/worktrees/w1",
      name: "app",
      worktree: true,
    });
    expect(chatProject({ sessionId: "s1", cwd: "/Users/alice" })).toBeUndefined();
  });
});

describe("Wave 52A: chief-web/transcript", () => {
  const row = (id: string, text: string, streaming = true): AcpmuxRow =>
    ({ id, version: 1, at: 1, kind: "assistant", text, streaming }) as AcpmuxRow;

  test("non-structural updates notify only changed rows after updating all live entries", () => {
    const t = new ChiefTranscript();
    const committed: AcpmuxRow[] = [row("c1", "hi", false)];
    const r1a = row("l1", "a", true);
    const r2a = row("l2", "x", true);
    t.update(committed, [r1a, r2a]);
    const snap0 = t.snapshot();

    let topoCalls = 0;
    let r1Calls = 0;
    let r2Calls = 0;
    let observedR2FromR1 = "";
    t.subscribe(() => {
      topoCalls += 1;
    });
    t.subscribeRow("l1", () => {
      r1Calls += 1;
      observedR2FromR1 = t.row("l2")?.text ?? "";
    });
    t.subscribeRow("l2", () => {
      r2Calls += 1;
    });

    // Both l1 and l2 update simultaneously in a non-structural tick
    const r1b = row("l1", "ab", true);
    const r2b = row("l2", "xy", true);
    t.update(committed, [r1b, r2b]);
    expect(t.snapshot()).toBe(snap0);
    expect(topoCalls).toBe(0);
    expect(r1Calls).toBe(1);
    expect(r2Calls).toBe(1);
    expect(observedR2FromR1).toBe("xy");

    // Only l1 updates
    const r1c = row("l1", "abc", true);
    t.update(committed, [r1c, r2b]);
    expect(r1Calls).toBe(2);
    expect(r2Calls).toBe(1);

    // Structural change: l2 finishes streaming
    const r2Done = row("l2", "xy", false);
    t.update(committed, [r1c, r2Done]);
    expect(topoCalls).toBe(1);
    expect(t.snapshot().working).toBe(true);
    expect(r2Calls).toBe(2);
    expect(r1Calls).toBe(2);
  });

  test("duplicate live row ids match Map last-write-wins semantics", () => {
    const t = new ChiefTranscript();
    const committed: AcpmuxRow[] = [];
    const first = row("dup", "v1", true);
    const second = row("dup", "v2", true);
    t.update(committed, [first, second]);
    let calls = 0;
    t.subscribeRow("dup", () => {
      calls += 1;
    });
    // Replacing only the first duplicate leaves the last-write entry unchanged
    t.update(committed, [row("dup", "v1b", true), second]);
    expect(calls).toBe(0);
    expect(t.row("dup")).toBe(second);
  });
});

describe("Wave 52A: home-channels/drafts", () => {
  test("out-of-order segments, gaps, fresh recovery, turn replacement, and 256-entry FIFO ended ring", () => {
    const book = new DraftBook();
    const item = (overrides: Partial<HomeDraftItem>): HomeDraftItem => ({
      conversation: "c1",
      participant: "chief",
      turn: "t1",
      seq: 1,
      segment: 0,
      talk: true,
      fresh: true,
      done: false,
      text: "hello",
      ...overrides,
    });

    book.apply(item({ seq: 1, segment: 2, fresh: true, text: "second" }));
    expect(book.draft("c1")).toEqual({ participant: "chief", turn: "t1", text: "second" });
    // Out-of-order lower segment forces numeric sort
    book.apply(item({ seq: 2, segment: 0, fresh: false, text: "first" }));
    expect(book.draft("c1")?.text).toBe("first\n\nsecond");
    // Append to existing segment
    book.apply(item({ seq: 3, segment: 0, fresh: false, text: "!" }));
    expect(book.draft("c1")?.text).toBe("first!\n\nsecond");
    // Gap drops tokens until fresh
    book.apply(item({ seq: 5, segment: 0, fresh: false, text: "dropped" }));
    expect(book.draft("c1")?.text).toBe("first!\n\nsecond");
    book.apply(item({ seq: 6, segment: 1, fresh: true, text: "middle" }));
    expect(book.draft("c1")?.text).toBe("first!\n\nmiddle\n\nsecond");

    // Posted ends the turn and blocks late items
    const msg = { conversation: "c1", author: "chief", clientMessageId: "t1" } as HomeMessage;
    book.posted(msg);
    expect(book.draft("c1")).toBeUndefined();
    book.apply(item({ seq: 7, segment: 0, fresh: true, text: "late" }));
    expect(book.draft("c1")).toBeUndefined();

    // Fill ended ring to 256 more turns to verify FIFO eviction of "t1"
    for (let i = 0; i < 256; i += 1) {
      book.apply(item({ turn: `ring-${i}`, seq: 1, segment: 0, fresh: true, text: "x" }));
      book.apply(item({ turn: `ring-${i}`, seq: 2, done: true, talk: false, fresh: false, text: "" }));
    }
    // ring-0 is still in the 256-entry ring, so late arrival is dropped
    book.apply(item({ turn: "ring-0", seq: 3, fresh: true, text: "still-blocked" }));
    expect(book.draft("c1")).toBeUndefined();
    // "t1" was evicted as the 257th oldest turn, so a new turn with id "t1" is accepted again
    book.apply(item({ turn: "t1", seq: 1, fresh: true, text: "evicted-and-reopened" }));
    expect(book.draft("c1")?.text).toBe("evicted-and-reopened");

    book.typingOff("c1", "other");
    expect(book.draft("c1")?.text).toBe("evicted-and-reopened");
    book.typingOff("c1", "chief");
    expect(book.draft("c1")).toBeUndefined();
  });
});

describe("Wave 52A: markdown/selectionQuote", () => {
  function referenceQuoteLines(map: QuoteSourceMap, firstTop: number, lastTop: number, quoted: string) {
    const blockAt = (index: number) => {
      if (index < 0) return undefined;
      let seen = 0;
      for (const block of map.blocks) {
        seen += block.nodes.length;
        if (index < seen) return block;
      }
      return undefined;
    };
    const lineAt = (text: string, offset: number) => {
      let line = 1;
      for (let i = 0; i < offset && i < text.length; i += 1) if (text.charCodeAt(i) === 10) line += 1;
      return line;
    };
    const first = blockAt(firstTop);
    const last = blockAt(lastTop);
    if (!first || !last) return null;
    const lines = quoted
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean);
    const head = lines[0] ? map.text.slice(first.start, first.end).indexOf(lines[0]) : -1;
    const tailText = lines.at(-1);
    const tail = tailText ? map.text.slice(last.start, last.end).lastIndexOf(tailText) : -1;
    const startOffset = head >= 0 ? first.start + head : first.start;
    const endOffset = tail >= 0 ? last.start + tail : Math.max(last.start, last.end - 1);
    const startLine = lineAt(map.text, startOffset);
    return { startLine, endLine: Math.max(startLine, lineAt(map.text, endOffset)) };
  }

  test("differential equivalence across whitespace, unicode, reversed, and out-of-range selections", () => {
    const text = "# Heading\n\nAlpha beta\ngamma delta\n\n- item 1\n- item 2\n- item 1\n\nEnd line\n";
    const mk = (s: string, count = 1) => ({
      start: text.indexOf(s),
      end: text.indexOf(s) + s.length,
      nodes: Array(count).fill(0),
    });
    const map: QuoteSourceMap = {
      text,
      blocks: [mk("# Heading"), mk("Alpha beta\ngamma delta", 2), mk("- item 1\n- item 2\n- item 1"), mk("End line")],
    };
    const samples: [number, number, string][] = [
      [0, 0, "Heading"],
      [1, 2, "  \n  Alpha beta  \n\n  gamma delta \n  "],
      [1, 3, "beta\nitem 2\nitem 1"],
      [3, 3, "\u00a0item 1\u00a0"],
      [3, 3, "   \n  \t  "],
      [3, 1, "item 1\ngamma"],
      [2, 4, "NOT_FOUND_HEAD\nNOT_FOUND_TAIL"],
      [-1, 2, "Alpha"],
      [0, 99, "Alpha"],
    ];
    for (const [firstTop, lastTop, quoted] of samples) {
      expect(quoteLines(map, firstTop, lastTop, quoted)).toEqual(referenceQuoteLines(map, firstTop, lastTop, quoted));
    }
  });
});

describe("Wave 52A: protocol/envelope", () => {
  test("utf8ByteLength matches TextEncoder across all lengths and UTF-16 codepoint classes + lone surrogates", () => {
    const enc = new TextEncoder();
    const pieces = ["a", "bcdef", "é", "€", "😀", "a😀b", "漢字🚀!", "hello world 1234567890"];
    for (const p of pieces) {
      for (let pad = 0; pad <= 7; pad += 1) {
        const s = "x".repeat(pad) + p + "y".repeat(pad);
        expect(utf8ByteLength(s)).toBe(enc.encode(s).byteLength);
      }
    }
    // Lone high and low surrogates at every offset mod 4 (encoded as U+FFFD = 3 bytes each)
    for (let pad = 0; pad <= 6; pad += 1) {
      const loneHigh = "a".repeat(pad) + "\ud800" + "b".repeat(5);
      expect(utf8ByteLength(loneHigh)).toBe(pad + 3 + 5);
      const loneLow = "a".repeat(pad) + "\udc00" + "b".repeat(5);
      expect(utf8ByteLength(loneLow)).toBe(pad + 3 + 5);
      const loneHighAtEnd = "a".repeat(pad) + "\ud800";
      expect(utf8ByteLength(loneHighAtEnd)).toBe(pad + 3);
      const pairAtBoundary = "a".repeat(pad) + "\ud83d\ude00" + "z".repeat(4);
      expect(utf8ByteLength(pairAtBoundary)).toBe(pad + 4 + 4);
    }
    expect(exceedsMessageLimit("short")).toBe(false);
  });

  test("encodeBinaryFrame & decodeBinaryFrame round-trip including u32 boundaries and subarray offsets", () => {
    const backing = new Uint8Array([99, 98, 1, 2, 3, 4, 5]);
    const subPayload = backing.subarray(2, 6);
    const cases = [
      { stream: 1, credit: 0, payload: new Uint8Array(0) },
      { stream: 0x8000_0000, credit: 0x8000_0001, payload: subPayload },
      { stream: MAX_U32, credit: MAX_U32, payload: new Uint8Array([0, 127, 255]) },
    ];
    for (const frame of cases) {
      const encoded = encodeBinaryFrame(frame);
      const decoded = decodeBinaryFrame(encoded);
      expect(decoded.stream).toBe(frame.stream);
      expect(decoded.credit).toBe(frame.credit);
      expect(Array.from(decoded.payload)).toEqual(Array.from(frame.payload));
    }
    expect(() => encodeBinaryFrame({ stream: 0, credit: 0, payload: new Uint8Array(0) })).toThrow(EnvelopeError);
    expect(() => decodeBinaryFrame(new Uint8Array(7))).toThrow(EnvelopeError);
    expect(() => decodeBinaryFrame(new Uint8Array(8))).toThrow("binary frame for stream 0");
  });

  test("decodeEnvelope / checkEnvelope validates all 11 message kinds and opid rules", () => {
    const validMessages = [
      { t: "call", id: 1, op: "fs.read", params: { path: "a" }, cap: "c1", opid: "op_1:a-b.2" },
      { t: "ok", id: 0, value: { ok: true } },
      { t: "err", id: 0, code: "E_BAD", message: "bad", retryable: false, details: { k: 1 } },
      { t: "sub", id: 2, stream: "events", filter: { kind: "x" }, cap: "c2" },
      { t: "ev", sub: 2, seq: 1, data: "d", gap: true, opid: "A".repeat(128) },
      { t: "ev", sub: 2, seq: 2, data: null, gap: false },
      { t: "unsub", sub: 2 },
      { t: "cancel", id: 1 },
      { t: "release", handle: "h1" },
      { t: "open", id: 3, stream: 1, op: "pty", params: { cols: 80 }, cap: "c3" },
      { t: "credit", stream: 1, bytes: 1024 },
      { t: "end", stream: 1, code: "ok", message: "done" },
    ] as const;
    for (const msg of validMessages) {
      const text = encodeEnvelope(msg as Parameters<typeof encodeEnvelope>[0]);
      const parsed = decodeEnvelope(text);
      if (msg.t === "ev" && msg.gap === false) {
        expect(parsed).toEqual({ t: "ev", sub: 2, seq: 2, data: null });
      } else {
        expect(parsed).toEqual(msg as unknown as ReturnType<typeof decodeEnvelope>);
      }
    }
    expect(() => checkEnvelope({ t: "call", id: 1, op: "x", opid: "" })).toThrow("call.opid must be");
    expect(() => checkEnvelope({ t: "call", id: 1, op: "x", opid: "a".repeat(129) })).toThrow("call.opid must be");
    expect(() => checkEnvelope({ t: "call", id: 1, op: "x", opid: "bad/slash" })).toThrow("call.opid must be");
    expect(() => checkEnvelope({ t: "ev", sub: 1, seq: 1, opid: "bad space" })).toThrow("ev.opid must be");
    expect(() => checkEnvelope({ t: "unknown" })).toThrow("unknown message type");
  });
});
