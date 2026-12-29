import { describe, expect, test } from "bun:test";
import { commandKind } from "../src/agent-session/acpmux/subagents/trayCommandKinds";
import {
  trayHead,
  trayHeadForms,
  trayHeadGroups,
  trayHeadLine,
  trayHeadLineParts,
  trayHeadLineSplit,
  trayHeadParts,
} from "../src/agent-session/acpmux/subagents/trayHeadKinds";
import {
  sentPromptFindText,
  sentUIPick,
  sentUIPickSegments,
} from "../src/agent-session/acpmux/conversation/sentUIPickModel";
import { UI_PICK_HEADER } from "../src/agent-session/acpmux/composer/uiPickModel";
import { BROWSER_PICK_HEADER } from "../src/agent-session/acpmux/composer/browserPickModel";
import {
  workedCountParts,
  workedOutcome,
  workedOutcomeParts,
  workedResultParts,
  workedSentence,
} from "../src/agent-session/acpmux/conversation/workedOutcome";
import {
  cloudPickableModes,
  cloudStartAgent,
  cloudStartMode,
  harnessFamilyMenu,
  harnessModeMenu,
  harnessModeName,
  highestMode,
  remoteStartMode,
  shownModes,
  type HarnessModeMenu,
} from "../src/agent-session/acpmux/harnessModes";
import { harnessAccess, harnessModeRows } from "../src/agent-session/acpmux/harnessAccess";
import {
  FOLD_AWAY_RESET_MS,
  WAKE_FOLD_LIMIT,
  foldsAfterTimeAway,
  readWakeFolds,
  wakeFolds,
} from "../src/agent-session/acpmux/conversation/wakeFolds";
import {
  HELD_EFFORT_ID,
  HELD_FAST_ID,
  HELD_FAST_ON,
  ULTRACODE,
  fastValue,
  heldOptionPick,
  isEffortOption,
  isFastModeOption,
} from "../src/agent-session/acpmux/heldOptions";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import type { AcpmuxActivity, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { TrayItem } from "../src/agent-session/acpmux/subagents/runningTray";

const t: Translate = ((key: string, params?: Record<string, unknown>) => {
  if (key === "tray.line.join" && params) return `${String(params.first)}, ${String(params.rest)}`;
  if (!params) return key;
  const entries = Object.entries(params)
    .map(([k, v]) => `${k}=${String(v)}`)
    .join(",");
  return `${key}(${entries})`;
}) as Translate;

describe("Wave 44B: trayCommandKinds", () => {
  test("classifies all 7 command kinds, wrappers, chains, and false positives", () => {
    expect(commandKind("")).toBe("commands");
    expect(commandKind("acpmux send peer-1 hi")).toBe("sends");
    expect(commandKind("lane-gh send lane-2 ok")).toBe("sends");
    expect(commandKind("timeout 600 router-review manaflow-ai/cmux 12")).toBe("reviews");
    expect(commandKind("env FOO=1 codex exec review")).toBe("reviews");
    expect(commandKind("sleep 5 && echo hi")).toBe("waits");
    expect(commandKind("while true; do date; done")).toBe("waits");
    expect(commandKind("while read line; do echo $line; done")).toBe("commands");
    expect(commandKind("tail -n50 -f /tmp/a.log")).toBe("waits");
    expect(commandKind("gh pr checks 99 --watch")).toBe("waits");
    expect(commandKind("lane-gh call main ci_wait 99")).toBe("waits");
    expect(commandKind("cd webviews && bun test test/a.test.ts")).toBe("tests");
    expect(commandKind("nice npx jest src/foo.test.ts")).toBe("tests");
    expect(commandKind("cargo nextest run -p cmux-tui")).toBe("tests");
    expect(commandKind("time cargo clippy --workspace")).toBe("builds");
    expect(commandKind("cmake --build build/")).toBe("builds");
    expect(commandKind("bunx tsc --noEmit")).toBe("builds");
    expect(commandKind("ninja -C out")).toBe("builds");
    expect(commandKind("gradle assemble")).toBe("builds");
    expect(commandKind("grep tsc src/index.ts")).toBe("commands");
    expect(commandKind("echo make sense")).toBe("commands");
    expect(commandKind("bun run dev --port 3000")).toBe("servers");
  });

  test("handles long uncached commands (>512 chars) and cache rollover cleanly", () => {
    const padding = "x".repeat(600);
    expect(commandKind(`bun test ${padding}`)).toBe("tests");
    expect(commandKind(`rg -n foo ${padding}`)).toBe("commands");
    for (let i = 0; i < 600; i += 1) {
      expect(commandKind(`cargo build --bin tool-${i}`)).toBe("builds");
    }
    // Cached repeat after rollover still returns exact kind.
    expect(commandKind("cargo build --bin tool-599")).toBe("builds");
    expect(commandKind("cargo build --bin tool-0")).toBe("builds");
  });
});

describe("Wave 44B: trayHeadKinds", () => {
  const mkAgent = (id: string, state: string, harness?: string): TrayItem =>
    ({
      kind: "agent",
      id,
      depth: 0,
      agent: { id, parent: null, name: id, task: id, state, startedAt: 1_000, harness },
    }) as unknown as TrayItem;
  const mkSession = (id: string, state: string, harness?: string): TrayItem =>
    ({
      kind: "session",
      id,
      session: { sessionId: id, title: id, state, harness, subsession: true },
    }) as unknown as TrayItem;
  const mkCmd = (id: string, command: string, state: string): TrayItem =>
    ({ kind: "command", id, command: { id, command, state, startedAt: 1_000 } }) as unknown as TrayItem;
  const mkTurn = (id: string): TrayItem => ({ kind: "turn", turn: { id } }) as unknown as TrayItem;

  test("trayHead counts kinds, arms, marks cap (max 3 unique families), and doneOthers", () => {
    const items: TrayItem[] = [
      mkAgent("a1", "running", "codex"),
      mkAgent("a2", "running", "codex-acp"),
      mkAgent("a3", "running", "gemini"),
      mkAgent("a4", "running", "opencode"),
      mkAgent("a5", "running", "pi"),
      mkAgent("a6", "running", "claude"),
      mkSession("s1", "waiting", "claude"),
      mkSession("s2", "running", "claude"),
      mkCmd("c1", "bun test", "running"),
      mkCmd("c2", "cargo build", "running"),
      mkCmd("c3", "sleep 10", "running"),
    ];
    const finished: TrayItem[] = [
      mkAgent("f1", "completed", "claude"),
      mkCmd("f2", "ls", "completed"),
      mkCmd("f3", "bun test", "failed"),
      mkAgent("f4", "cancelled", "claude"),
    ];
    const waiting = new Set<string>();

    const kinds = trayHead(t, { items, finished, waiting, working: true, chatHarness: "claude", arm: "kinds" });
    expect(kinds.failed).toBe(1);
    expect(kinds.marks).toEqual(["codex", "gemini", "opencode"]);
    expect(kinds.text).toContain("subagents.count(n=6)");
    expect(kinds.text).toContain("turn.working.sessions(n=1)");
    expect(kinds.text).toContain("summary.subagents.waiting(n=1)");
    expect(kinds.text).toContain("tray.kind.tests(n=1)");
    expect(kinds.text).toContain("tray.kind.builds(n=1)");
    expect(kinds.text).toContain("tray.kind.waits(n=1)");
    expect(kinds.text).toContain("summary.subagents.done(n=2)");
    expect(kinds.text).toContain("summary.subagents.stopped(n=1)");

    const runningArm = trayHead(t, {
      items,
      finished,
      waiting,
      working: true,
      chatHarness: "claude",
      arm: "running",
      separator: " / ",
    });
    expect(runningArm.failed).toBe(0);
    expect(runningArm.marks).toEqual([]);
    expect(runningArm.text).toContain("subagents.count(n=7)");
    expect(runningArm.text).toContain("turn.working.commands(n=3)");
    expect(runningArm.text).not.toContain("tray.kind.tests");

    const allAgentsDone = trayHead(t, {
      items: [],
      finished: [mkAgent("f1", "completed", "claude")],
      waiting,
      working: false,
      chatHarness: "claude",
      arm: "kinds",
    });
    expect(allAgentsDone.text).toBe("subagents.allDone(n=1)");
  });

  test("trayHeadParts, trayHeadForms, trayHeadGroups, and trayHeadLineSplit parity", () => {
    const waiting = new Set<string>(["a-wait"]);
    const singleAgent = [mkAgent("a1", "running", "codex")];
    const tallySingle = trayHeadParts(t, { items: singleAgent, finished: [], waiting }, true, "claude");
    expect(tallySingle).toHaveLength(1);
    expect(tallySingle[0]!.key).toBe("agents:codex");
    expect(tallySingle[0]!.harness).toBe("codex");
    expect(trayHeadForms(t, tallySingle[0]!).count).toBe("1");

    const multiAgents = [
      mkAgent("a1", "running", "codex"),
      mkAgent("a2", "running", "claude"),
      mkCmd("c1", "rg foo", "running"),
      mkAgent("a-wait", "running", "claude"),
    ];
    const finished = [mkCmd("f1", "bun test", "failed"), mkTurn("t1")];
    const groups = trayHeadGroups(t, { items: multiAgents, finished, waiting }, "claude");
    // Tie between codex (1) and claude (1) picks chatHarness family (claude).
    expect(groups.map((g) => g.key)).toEqual(["agents", "background", "waiting", "failed"]);
    expect(groups[0]!.harness).toBe("claude");
    expect(groups[0]!.long).toBe(groups[0]!.text);
    expect(groups[1]!.long).toBe("tray.summary.inBackground(kind=backgroundTasks.tasks.one(n=1))");

    const singleGroup = trayHeadGroups(t, { items: singleAgent, finished: [], waiting }, "claude");
    expect(singleGroup).toHaveLength(1);
    expect(singleGroup[0]!.harness).toBe("codex");

    const split = trayHeadLineSplit(t, { items: multiAgents, finished, waiting });
    expect(split.words).toBe("tray.line.subagents(n=2)");
    expect(split.agents).toHaveLength(2);
    expect(split.before).toBe("");
    expect(split.after).toContain("tray.line.commands(n=1)");

    const noAgentsSplit = trayHeadLineSplit(t, {
      items: [mkCmd("c1", "ls", "running")],
      finished: [mkTurn("t1")],
      waiting,
    });
    expect(noAgentsSplit.words).toBe("");
    expect(noAgentsSplit.agents).toEqual([]);
    expect(noAgentsSplit.before).toBe("tray.line.commands(n=1)");
    expect(trayHeadLine(t, { items: [], finished: [], waiting })).toBe("");
    expect(trayHeadLineParts(t, { items: [mkTurn("t1")], finished: [mkTurn("t2")], waiting })).toEqual([]);
  });
});

describe("Wave 44B: sentUIPickModel", () => {
  test("parses single, multiple, nested-fence, adjacent, and whitespace edge cases", () => {
    expect(sentUIPickSegments("ordinary prompt with no pick")).toBeUndefined();
    expect(sentPromptFindText("ordinary prompt")).toBe("ordinary prompt");

    const single = `UI: button\n\`\`\`\n${UI_PICK_HEADER}\nline 1\nline 2\n\`\`\``;
    const only = sentUIPick(single);
    expect(only).toEqual({ kind: "pick", name: "UI: button", text: `${UI_PICK_HEADER}\nline 1\nline 2` });

    // 4-backtick outer fence containing a 3-backtick inner fence
    const nested = `  lead text  \n\nBrowser: nav\n\`\`\`\`md\n${BROWSER_PICK_HEADER}\n\`\`\`\ninner\n\`\`\`\`\n\n  tail text  `;
    const segs = sentUIPickSegments(nested);
    expect(segs).toEqual([
      { kind: "text", text: "  lead text" },
      { kind: "pick", name: "Browser: nav", text: `${BROWSER_PICK_HEADER}\n\`\`\`\ninner` },
      { kind: "text", text: "tail text  " },
    ]);
    expect(sentPromptFindText(nested)).toBe(`  lead text\n${BROWSER_PICK_HEADER}\n\`\`\`\ninner\ntail text  `);

    // Adjacent blocks separated by a single newline + header-only pick body
    const adjacent = `UI: a\n\`\`\`\n${UI_PICK_HEADER}\n\`\`\`\nBrowser: b\n\`\`\`\n${BROWSER_PICK_HEADER}\nbody\n\`\`\``;
    expect(sentUIPickSegments(adjacent)).toEqual([
      { kind: "pick", name: "UI: a", text: UI_PICK_HEADER },
      { kind: "pick", name: "Browser: b", text: `${BROWSER_PICK_HEADER}\nbody` },
    ]);
    expect(sentUIPick(adjacent)).toBeUndefined();

    // Invalid blocks: unclosed fence, backtick in info string, trailing text on header line, then valid block
    const tricky =
      `Bad1\n\`\`\`\n${UI_PICK_HEADER} extra\n\`\`\`\n` +
      `Bad2\n\`\`\`bad\`info\n${UI_PICK_HEADER}\n\`\`\`\n` +
      `Good\n\`\`\`\n${UI_PICK_HEADER}\nok\n\`\`\``;
    const trickySegs = sentUIPickSegments(tricky);
    expect(trickySegs).toHaveLength(2);
    expect(trickySegs![1]).toEqual({ kind: "pick", name: "Good", text: `${UI_PICK_HEADER}\nok` });

    // Unclosed fence alone returns undefined
    expect(sentUIPickSegments(`UI: x\n\`\`\`\n${UI_PICK_HEADER}\nno close`)).toBeUndefined();
    // Unicode whitespace between blocks is ignored
    const unicodeWs = `UI: a\n\`\`\`\n${UI_PICK_HEADER}\n\`\`\`\n\u00a0\u3000\nBrowser: b\n\`\`\`\n${BROWSER_PICK_HEADER}\n\`\`\``;
    expect(sentUIPickSegments(unicodeWs)).toHaveLength(2);
  });
});

describe("Wave 44B: workedOutcome", () => {
  test("counts edits (single, multi, unnamed), commands, tests, failures, and PR create/merge", () => {
    expect(workedOutcome([])).toEqual({ commands: 0, files: 0, failed: 0 });
    expect(workedOutcomeParts(t, [])).toEqual([]);
    expect(workedSentence(t, [])).toBeUndefined();

    const textOnly = [{ id: "m1", text: "just talking" }] as unknown as AcpmuxActivity[];
    expect(workedOutcomeParts(t, textOnly)).toEqual([]);
    expect(workedSentence(t, textOnly)).toBeUndefined();

    // Single edited file (scalar fast path)
    const singleEdit = [
      { id: "1", tool: { id: "t1", kind: "edit", title: "Edit a.ts", status: "completed", diffs: [{ path: "a.ts" }] } },
      { id: "2", tool: { id: "t2", kind: "edit", title: "Edit a.ts", status: "completed", diffs: [{ path: "a.ts" }] } },
    ] as unknown as AcpmuxActivity[];
    expect(workedOutcome(singleEdit)).toEqual({ commands: 0, files: 1, failed: 0 });

    // Mixed turn: multi-file edits + unnamed edit + failed command + pending test + passing test + gh pr merge
    const mixed = [
      {
        id: "1",
        tool: {
          id: "t1",
          kind: "edit",
          title: "Edit",
          status: "completed",
          diffs: [{ path: "a.ts" }],
          locations: [{ path: "b.ts" }],
        },
      },
      { id: "2", tool: { id: "t2", kind: "edit", title: "Edit", status: "completed" } },
      { id: "3", tool: { id: "t3", kind: "execute", title: "ls", command: "ls /missing", status: "failed" } },
      { id: "4", tool: { id: "t4", kind: "execute", title: "jest", command: "npx jest", status: "in_progress" } },
      { id: "5", tool: { id: "t5", kind: "execute", title: "bun test", command: "bun test", status: "completed" } },
      {
        id: "6",
        tool: {
          id: "t6",
          kind: "execute",
          title: "gh pr merge",
          command: "gh pr merge 123",
          status: "completed",
          output: "Merged https://github.com/manaflow-ai/cmux/pull/123",
        },
      },
      {
        id: "7",
        tool: {
          id: "t7",
          kind: "execute",
          title: "gh pr create",
          command: "gh pr create",
          status: "completed",
          output: "x".repeat(20_000) + "https://github.com/manaflow-ai/cmux/pull/999",
        },
      },
    ] as unknown as AcpmuxActivity[];

    const outcome = workedOutcome(mixed);
    expect(outcome).toEqual({ commands: 5, files: 3, failed: 1, tests: "passed", pr: { n: 123, merged: true } });
    expect(workedCountParts(t, outcome)).toHaveLength(2);
    expect(workedResultParts(t, outcome)).toHaveLength(3);
    const parts = workedOutcomeParts(t, mixed);
    expect(parts).toHaveLength(4);
    const sent = workedSentence(t, mixed);
    expect(sent?.results).toHaveLength(3);
  });
});

describe("Wave 44B: harnessModes & harnessAccess", () => {
  test("harnessModes lookups, shownModes ordering/hidden/large-set, and fresh array copies", () => {
    const claude = harnessFamilyMenu("claude", undefined);
    const codex = harnessFamilyMenu(undefined, "Codex-acp");
    expect(claude).toBeDefined();
    expect(codex).toBeDefined();
    expect(harnessFamilyMenu("gemini", "gemini")).toBeUndefined();

    expect(harnessModeMenu("claude", "claude-sr2", ["plan"])).toBe(claude);
    expect(harnessModeMenu("claude", "claude-sr2", ["unknown"])).toBeUndefined();
    expect(highestMode("claude", undefined)?.id).toBe("bypassPermissions");
    expect(highestMode("codex", undefined)?.id).toBe("agent-full-access");
    expect(remoteStartMode("claude", undefined)).toEqual({ id: "default", name: "Manual" });
    expect(remoteStartMode("codex", undefined)).toEqual({ id: "ask", name: "Ask" });
    expect(cloudStartMode("claude", undefined, undefined)).toEqual({
      id: "bypassPermissions",
      name: "Bypass permissions",
    });
    expect(cloudStartMode("claude", undefined, { modeId: "default" })).toEqual({ id: "default", name: "Manual" });

    // Mutating returned pickable array must not poison cached metadata.
    const pickable = cloudPickableModes("claude", undefined)!;
    expect(pickable).toEqual(["default", "auto", "bypassPermissions"]);
    pickable.push("mutated");
    expect(cloudPickableModes("claude", undefined)).toEqual(["default", "auto", "bypassPermissions"]);

    expect(cloudStartAgent("claude", "claude-sr2")).toEqual({ family: "claude", harness: "claude", named: true });
    expect(cloudStartAgent(undefined, "codex_work")).toEqual({ family: "codex", harness: "codex", named: true });
    expect(cloudStartAgent("unii", "unii")).toEqual({ family: "claude", harness: "claude", named: false });
    expect(cloudStartAgent("amp", "amp")).toEqual({ family: "claude", harness: "claude", named: false });
    expect(harnessModeName("claude", undefined, "acceptEdits")).toBe("Accept edits");
    expect(harnessModeName("unknown", undefined, "bypassPermissions")).toBe("Bypass permissions");

    // Codex hidden modes ("ask", "read-only") appear only when current.
    const codexReported = [
      { id: "agent-full-access", name: "FA" },
      { id: "ask", name: "Ask" },
      { id: "read-only", name: "RO" },
      { id: "agent", name: "Agent" },
    ];
    expect(shownModes(codex, codexReported, "ask").map((m) => m.id)).toEqual(["agent", "agent-full-access", "ask"]);
    expect(shownModes(codex, codexReported, "agent").map((m) => m.id)).toEqual(["agent", "agent-full-access"]);

    // Large reported list (>8) exercises Set path + custom menu WeakMap path.
    const customMenu: HarnessModeMenu = {
      numbered: false,
      rows: [{ id: "m1", name: "Mode 1", description: "One", recommended: true }],
      hidden: ["secret"],
      highest: "m1",
      remoteStart: { id: "m1" },
    };
    const many = Array.from({ length: 12 }, (_, i) => ({ id: i === 5 ? "secret" : `m${i}`, name: `M${i}` }));
    const customShown = shownModes(customMenu, many);
    expect(customShown[0]).toEqual({ id: "m1", name: "Mode 1", description: "One", recommended: true });
    expect(customShown.some((m) => m.id === "secret")).toBe(false);
    expect(customShown).toHaveLength(11);
  });

  test("harnessModeRows & harnessAccess resolve catalog, profiles, Plan stripping, and start mode priority", () => {
    const catalog = [
      { id: "pi", family: "pi", modeless: true },
      {
        id: "claude",
        family: "claude",
        ownStartMode: "default",
        reportedModes: [
          { id: "default", name: "Default" },
          { id: "plan", name: "Plan" },
          { id: "acceptEdits", name: "Accept edits" },
        ],
      },
      { id: "antigravity", family: "antigravity", reportedModes: [{ id: "safe", name: "Safe" }] },
    ] as unknown as AcpmuxSnapshot["catalog"];
    const profiles = { get: () => undefined };

    expect(harnessModeRows(undefined, catalog, profiles).listed).toEqual([]);
    expect(harnessModeRows("pi", catalog, profiles).listed).toEqual([]);
    expect(harnessAccess("pi", catalog, profiles, {})).toBeUndefined();

    const claudeAccess = harnessAccess("claude", catalog, profiles, {
      start: null,
    });
    expect(claudeAccess?.modes.map((m) => m.id)).toEqual(["default", "acceptEdits"]);
    expect(claudeAccess?.current).toBe("default");

    const withRemembered = harnessAccess("claude", catalog, profiles, {
      picked: "nonexistent",
      remembered: "acceptEdits",
      start: { modeId: "default" },
    });
    expect(withRemembered?.current).toBe("acceptEdits");

    const syntheticFull = harnessAccess("antigravity", catalog, profiles, {
      start: { modeId: "full-access", name: "Full access" },
      fullAccessWarning: "All actions auto-approved",
    });
    expect(syntheticFull?.modes[0]).toEqual({
      id: "full-access",
      name: "Full access",
      description: "All actions auto-approved",
    });
    expect(syntheticFull?.current).toBe("full-access");
  });
});

describe("Wave 44B: wakeFolds", () => {
  test("bounds serialization/deserialization to WAKE_FOLD_LIMIT, filters bad types, and handles expiry", () => {
    const now = 1_700_000_000_000;
    const expanded = new Set<string>();
    for (let i = 0; i < WAKE_FOLD_LIMIT + 75; i += 1) expanded.add(`e-${i}`);
    const opened = new Set<string>(["o-1", "o-2"]);
    const viewToggles = new Map<"thinking" | "verbose", ReadonlySet<string>>([
      ["thinking", new Set(["v-1"])],
      ["verbose", new Set()],
    ]);

    expect(wakeFolds(undefined, { expanded, opened, viewToggles }, now)).toBeUndefined();
    expect(wakeFolds("s1", { expanded: new Set(), opened: new Set(), viewToggles: new Map() }, now)).toBeUndefined();

    const serialized = wakeFolds("s1", { expanded, opened, viewToggles }, now)!;
    expect(serialized.expanded).toHaveLength(WAKE_FOLD_LIMIT);
    expect(serialized.expanded![0]).toBe("e-75");
    expect(serialized.expanded![WAKE_FOLD_LIMIT - 1]).toBe(`e-${WAKE_FOLD_LIMIT + 74}`);
    expect(serialized.opened).toEqual(["o-1", "o-2"]);
    expect(serialized.viewToggles).toEqual({ thinking: ["v-1"] });

    // Deserializing mixed valid strings + non-strings > WAKE_FOLD_LIMIT keeps newest WAKE_FOLD_LIMIT valid strings
    const rawExpanded: unknown[] = [];
    for (let i = 0; i < 250; i += 1) {
      rawExpanded.push(`x-${i}`);
      if (i % 10 === 0) rawExpanded.push(42, null);
    }
    const restored = readWakeFolds(
      {
        session: "s1",
        expanded: rawExpanded,
        opened: ["o-1", 99, "o-2"],
        viewToggles: { thinking: ["t-1"], invalidView: ["drop-me"] },
        savedAt: now - 1000,
      },
      "s1",
      now,
    )!;
    expect(restored.expanded.size).toBe(WAKE_FOLD_LIMIT);
    expect(restored.expanded.has("x-49")).toBe(false);
    expect(restored.expanded.has("x-50")).toBe(true);
    expect(restored.expanded.has("x-249")).toBe(true);
    expect(Array.from(restored.opened)).toEqual(["o-1", "o-2"]);
    expect(Array.from(restored.viewToggles.keys())).toEqual(["thinking"]);

    // Expired wake state clears expanded, keeps opened & viewToggles; returns undefined if nothing remains.
    const expired = readWakeFolds(
      { session: "s1", expanded: ["e-1"], opened: ["o-1"], savedAt: now - FOLD_AWAY_RESET_MS },
      "s1",
      now,
    )!;
    expect(expired.expanded.size).toBe(0);
    expect(expired.opened.has("o-1")).toBe(true);
    expect(
      readWakeFolds({ session: "s1", expanded: ["e-1"], savedAt: now - FOLD_AWAY_RESET_MS }, "s1", now),
    ).toBeUndefined();
    expect(readWakeFolds({ session: "other", expanded: ["e-1"] }, "s1", now)).toBeUndefined();

    // foldsAfterTimeAway keeps reference identity when not expired or already empty
    const emptyExpanded = { expanded: new Set<string>(), opened, viewToggles };
    expect(foldsAfterTimeAway(emptyExpanded, now - FOLD_AWAY_RESET_MS, now)).toBe(emptyExpanded);
    expect(foldsAfterTimeAway({ expanded, opened, viewToggles }, Number.NaN, now).expanded).toBe(expanded);
  });
});

describe("Wave 44B: heldOptions", () => {
  test("classifies effort/fast options, resolves fastValue tiers, and maps heldOptionPick", () => {
    expect(isEffortOption({ id: "thinking_level" })).toBe(true);
    expect(isEffortOption({ id: "custom", category: "thought_level" })).toBe(true);
    expect(isEffortOption({ id: "model" })).toBe(false);

    expect(isFastModeOption({ id: "fast-mode" })).toBe(true);
    expect(isFastModeOption({ id: "speed", name: "Fast Mode" })).toBe(true);
    expect(isFastModeOption({ id: "speed", name: "Enable FAST_MODE tier" })).toBe(true);
    expect(isFastModeOption({ id: "speed", name: "fastmode" })).toBe(true);
    expect(isFastModeOption({ id: "speed", name: "Fast" })).toBe(false);

    expect(fastValue("OFF", ["standard", "fast", "ultrafast"])).toBe("standard");
    expect(fastValue("default", ["a", "b"])).toBe("a");
    expect(fastValue("ULTRAFAST", ["standard", "fast", "ultra_fast"])).toBe("ultra_fast");
    expect(fastValue("ultrafast", ["standard", "fast"])).toBeUndefined();
    expect(fastValue(HELD_FAST_ON, ["standard", "enabled", "priority"])).toBe("priority");
    expect(fastValue(HELD_FAST_ON, ["off", "ENABLED"])).toBe("ENABLED");
    expect(fastValue(HELD_FAST_ON, ["standard", "ultrafast"])).toBeUndefined();
    expect(fastValue(HELD_FAST_ON, ["normal", "turbo"])).toBe("turbo");
    expect(fastValue(HELD_FAST_ON, [])).toBeUndefined();

    const offered = [
      { id: "thinking_level", category: "thought_level", options: [{ value: "medium" }, { value: "xhigh" }] },
      { id: "speed", name: "Fast Mode", options: [{ value: "standard" }, { value: "fast" }, { value: "ultrafast" }] },
      { id: ULTRACODE, options: [{ value: "off" }, { value: "on" }] },
      { id: "other", options: [{ value: "a" }] },
    ];
    expect(heldOptionPick(HELD_EFFORT_ID, "xhigh", offered)).toEqual({ configId: "thinking_level", value: "xhigh" });
    expect(heldOptionPick(HELD_EFFORT_ID, "low", offered)).toBeUndefined();
    expect(heldOptionPick(HELD_EFFORT_ID, "low", offered, { anyEffortLevel: true })).toEqual({
      configId: "thinking_level",
      value: "low",
    });
    expect(heldOptionPick(HELD_EFFORT_ID, ULTRACODE, offered)).toEqual({
      configId: "thinking_level",
      value: ULTRACODE,
    });
    expect(heldOptionPick(HELD_EFFORT_ID, ULTRACODE, offered.slice(0, 2))).toBeUndefined();
    expect(heldOptionPick(HELD_FAST_ID, HELD_FAST_ON, offered)).toEqual({ configId: "speed", value: "fast" });
    expect(heldOptionPick(HELD_FAST_ID, "off", offered)).toEqual({ configId: "speed", value: "standard" });
    expect(heldOptionPick("other", "anything", offered)).toEqual({ configId: "other", value: "anything" });
    expect(heldOptionPick("missing", "x", offered)).toBeUndefined();
  });
});
