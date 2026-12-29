import { describe, expect, test } from "bun:test";
import {
  cssValue,
  markdownBehavior,
  markdownCodeTheme,
  markdownReadingValues,
  markdownStyleVariables,
  markdownWidthPreset,
  parseWidthInput,
} from "../src/pages/markdown/settings";
import { homeOf, isWarmableCwd } from "../src/agent-session/acpmux/warmFolders";
import { heldRanks, inHeldOrder } from "../src/agent-session/acpmux/pickerHeldOrder";
import { applySyncOp, foldBatch, type SyncStreamEvent, type SyncStreamOp } from "../src/motion/syncStreams";
import { AREAS, areaOf, byArea, type AreaKey } from "../src/pages/changelog/areas";
import { holdsDraft, promptBeforeTyped, type CloudStartDraft } from "../src/agent-session/acpmux/cloudStartCarry";
import { longestRunningFirst, runSince } from "../src/agent-session/acpmux/subagents/trayHeadOrder";
import { lastLine } from "../src/agent-session/acpmux/harnesses/hostCommand";
import { cleanShellOutput } from "../src/agent-session/acpmux/shell/shellRuns";
import type { SyncRow } from "../src/motion/syncMotion";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { TrayItem } from "../src/agent-session/acpmux/subagents/runningTray";

describe("wave 55a: pages/markdown/settings", () => {
  test("parseWidthInput matches reference arithmetic, units, commas, and invalid inputs", () => {
    const ch = 8.8;
    expect(parseWidthInput("72", ch)).toBe(72);
    expect(parseWidthInput("120ch", ch)).toBe(120);
    expect(parseWidthInput("300CH", ch)).toBe(300);
    expect(parseWidthInput("88px", ch)).toBeCloseTo(10, 10);
    expect(parseWidthInput("1,600pt", ch)).toBeCloseTo(1600 / ch, 10);
    expect(parseWidthInput("90,5", ch)).toBe(90.5);
    expect(parseWidthInput("(100 + 60) / 2", ch)).toBe(80);
    expect(parseWidthInput("100 × 2 ÷ 4", ch)).toBe(50);
    expect(parseWidthInput("  -(-80 + 20)  ", ch)).toBe(60);
    expect(parseWidthInput(".5 * 200", ch)).toBe(100);
    expect(parseWidthInput("1200pt + 10ch", ch)).toBeCloseTo(1200 / ch + 10, 10);
    expect(parseWidthInput("100\t+ 20", ch)).toBe(120);
    expect(parseWidthInput("", ch)).toBeNull();
    expect(parseWidthInput("   ", ch)).toBeNull();
    expect(parseWidthInput("100 / 0", ch)).toBeNull();
    expect(parseWidthInput("0 / 0", ch)).toBeNull();
    expect(parseWidthInput("100 + (20", ch)).toBeNull();
    expect(parseWidthInput("100chs", ch)).toBeNull();
    expect(parseWidthInput("1".repeat(81), ch)).toBeNull();
  });

  test("markdownStyleVariables, markdownReadingValues, markdownCodeTheme, markdownWidthPreset, cssValue", () => {
    expect(markdownStyleVariables(undefined)).toEqual({});
    expect(markdownStyleVariables({})).toEqual({});
    expect(markdownReadingValues(null)).toEqual({
      width: 72,
      fullWidth: false,
      fontSize: 16,
      fontPreset: "system",
      lineHeight: 1.6,
      paragraph: 1,
      codeScale: 0.875,
      tables: "scroll",
      theme: "app",
    });
    const styled = markdownStyleVariables({
      font: { preset: "serif", size: 18, weight: 500, lineHeight: 1.75 },
      headings: { scale: 1.2, sizes: [2.4] },
      code: { scale: 0.9, inlineSize: 0.95, blockSize: 14 },
      layout: { width: 120, padding: 28 },
      spacing: { paragraph: 1.2, list: 6, listIndent: 24 },
      colors: {
        text: "#111",
        link: { light: "#06c", dark: "#6bf" },
        quoteBorder: "#888",
        tableBorder: "#ccc",
        taskChecked: "#0a0",
      },
    });
    expect(styled["--cmux-md-font-family"]).toContain("Georgia");
    expect(styled["--cmux-md-font-size"]).toBe("18px");
    expect(styled["--cmux-md-h1-size"]).toBe("2.4em");
    expect(styled["--cmux-md-h5-size"]).toBe("1em");
    expect(styled["--cmux-md-content-width"]).toBe("120ch");
    expect(styled["--cmux-md-link-color"]).toBe("light-dark(#06c, #6bf)");
    expect(styled["--cmux-md-quote-border"]).toBe("3px solid #888");
    expect(styled["--cmux-md-table-border"]).toBe("1px solid #ccc");
    expect(styled["--cmux-md-task-check-color"]).toBe("var(--cmux-surface-solid, Canvas)");

    expect(markdownCodeTheme({})).toEqual({ light: "terminal", dark: "terminal" });
    expect(markdownCodeTheme({ code: { theme: "github-dark" } })).toEqual({
      light: "github-dark",
      dark: "github-dark",
    });
    expect(markdownCodeTheme({ code: { theme: { light: "github-light", dark: "bad theme!" } } })).toEqual({
      light: "github-light",
      dark: "github-light",
    });
    expect(markdownBehavior({ defaultMode: "source", toolbar: false, tables: "wrap", theme: "dark" })).toEqual({
      defaultMode: "source",
      toolbar: false,
      tables: "wrap",
      theme: "dark",
    });
    expect(markdownWidthPreset({ width: 56, fullWidth: false })).toBe("narrow");
    expect(markdownWidthPreset({ width: 72, fullWidth: false })).toBe("comfortable");
    expect(markdownWidthPreset({ width: 100, fullWidth: false })).toBe("wide");
    expect(markdownWidthPreset({ width: 160, fullWidth: false })).toBe("extraWide");
    expect(markdownWidthPreset({ width: 300, fullWidth: false })).toBe("ultraWide");
    expect(markdownWidthPreset({ width: 120, fullWidth: false })).toBe("custom");
    expect(markdownWidthPreset({ width: 72, fullWidth: true })).toBe("fullWidth");

    expect(cssValue("16px")).toBe("16px");
    expect(cssValue("16px; color: red")).toBeNull();
    expect(cssValue("foo /* comment */")).toBeNull();
    expect(cssValue("<script>")).toBeNull();
    expect(cssValue(Number.NaN)).toBeNull();
  });
});

describe("wave 55a: warmFolders", () => {
  test("homeOf and isWarmableCwd preserve exact boundary and case-folding semantics", () => {
    expect(homeOf("/Users/alice/Projects/demo-repo")).toBe("/Users/alice");
    expect(homeOf("/USERS/ALICE")).toBe("/USERS/ALICE");
    expect(homeOf("/home/bob/work")).toBe("/home/bob");
    expect(homeOf("/Users/")).toBeUndefined();
    expect(homeOf("/Users//alice")).toBeUndefined();
    expect(homeOf("/tmp/demo-repo")).toBeUndefined();

    expect(isWarmableCwd("/Users/alice/Projects/demo-repo")).toBe(true);
    expect(isWarmableCwd("/Users/alice/Projects/demo-repo///")).toBe(true);
    expect(isWarmableCwd("/Users/alice/Library/Caches/demo-app")).toBe(true);
    expect(isWarmableCwd("/Users/alice/Projects/foo..bar/demo")).toBe(true);
    expect(isWarmableCwd("/tmp/demo-repo")).toBe(true);
    expect(isWarmableCwd("/Users/alice")).toBe(false);
    expect(isWarmableCwd("/Users/alice/")).toBe(false);
    expect(isWarmableCwd("/Users/alice/Desktop")).toBe(false);
    expect(isWarmableCwd("/Users/alice/DESKTOP/notes")).toBe(false);
    expect(isWarmableCwd("/Users/alice/Library/Mail/V10")).toBe(false);
    expect(isWarmableCwd("/Users/alice/Library/Mobile Documents/doc")).toBe(false);
    expect(isWarmableCwd("/Volumes/Backup/demo-repo")).toBe(false);
    expect(isWarmableCwd("/Network/Servers/example-host")).toBe(false);
    expect(isWarmableCwd("/net/share")).toBe(false);
    expect(isWarmableCwd("/Users/alice/Projects/../Desktop")).toBe(false);
    expect(isWarmableCwd("/")).toBe(false);
    expect(isWarmableCwd("relative/demo-repo")).toBe(false);
    expect(isWarmableCwd("/Users//Desktop")).toBe(true);
    expect(isWarmableCwd("/Users/alice//Desktop")).toBe(true);
  });
});

describe("wave 55a: pickerHeldOrder", () => {
  function refInHeldOrder<T>(rows: readonly T[], held: ReadonlyMap<string, number>, keyOf: (row: T) => string): T[] {
    if (held.size === 0) return [...rows];
    let after = -1;
    const placed = rows.map((row, index) => {
      const rank = held.get(keyOf(row));
      if (rank !== undefined) after = rank;
      return { row, rank: rank ?? after + 0.5, index };
    });
    placed.sort((a, b) => a.rank - b.rank || a.index - b.index);
    return placed.map((entry) => entry.row);
  }

  test("matches reference across ordered, shuffled, duplicate, sparse, and float rank maps", () => {
    const base = Array.from({ length: 40 }, (_, i) => ({ id: `sample-${i}` }));
    const ranks = heldRanks(base, (r) => r.id);
    expect(ranks.size).toBe(40);
    expect(inHeldOrder(base, ranks, (r) => r.id)).toEqual(refInHeldOrder(base, ranks, (r) => r.id));

    const shuffled = [
      { id: "leading-new" },
      ...base.slice(25),
      { id: "mid-new-1" },
      { id: "mid-new-2" },
      ...base.slice(0, 12),
      base[5]!,
      { id: "tail-new" },
    ];
    expect(inHeldOrder(shuffled, ranks, (r) => r.id)).toEqual(refInHeldOrder(shuffled, ranks, (r) => r.id));

    // Sparse / non-integer / negative fallback ranks
    const custom = new Map<string, number>([
      ["a", -2.5],
      ["b", 100000],
      ["c", 1.25],
    ]);
    const customRows = [{ id: "b" }, { id: "x" }, { id: "c" }, { id: "a" }, { id: "y" }];
    expect(inHeldOrder(customRows, custom, (r) => r.id)).toEqual(refInHeldOrder(customRows, custom, (r) => r.id));
  });
});

describe("wave 55a: motion/syncStreams", () => {
  function refApply(rows: readonly SyncRow[], op: SyncStreamOp): SyncRow[] {
    const refPlace = (list: SyncRow[], row: SyncRow, before: string | null): SyncRow[] => {
      const rest = list.filter((other) => other.id !== row.id);
      const index = before === null ? -1 : rest.findIndex((other) => other.id === before);
      if (index < 0) return [...rest, row];
      return [...rest.slice(0, index), row, ...rest.slice(index)];
    };
    switch (op.op) {
      case "snapshot":
        return op.rows.map((row) => ({ ...row }));
      case "rename":
        return rows.map((row) => (row.id === op.id ? { ...row, title: op.title } : row));
      case "move": {
        const row = rows.find((other) => other.id === op.id);
        return row ? refPlace([...rows], row, op.before) : [...rows];
      }
      case "insert":
        return refPlace([...rows], { id: op.id, title: op.title }, op.before);
      case "remove":
        return rows.filter((row) => row.id !== op.id);
    }
  }

  test("applySyncOp and foldBatch match reference and never mutate caller rows", () => {
    const initial: SyncRow[] = Array.from({ length: 20 }, (_, i) => ({ id: `row-${i}`, title: `Item ${i}` }));
    const initialSnapshot = JSON.stringify(initial);
    const events: SyncStreamEvent[] = [
      { op: "rename", id: "row-3", title: "Updated 3", at: 1, client: "c1", origin: "local" },
      { op: "move", id: "row-15", before: "row-2", at: 2, client: "c1", origin: "local" },
      { op: "move", id: "row-2", before: "row-2", at: 3, client: "c1", origin: "local" },
      { op: "move", id: "missing", before: "row-1", at: 4, client: "c1", origin: "local" },
      { op: "insert", id: "row-new", title: "Inserted", before: "row-10", at: 5, client: "c1", origin: "local" },
      { op: "insert", id: "row-new", title: "Reinserted", before: null, at: 6, client: "c1", origin: "local" },
      { op: "remove", id: "row-7", at: 7, client: "c1", origin: "local" },
    ];
    let expected = [...initial];
    for (const ev of events) {
      expect(applySyncOp(expected, ev)).toEqual(refApply(expected, ev));
      expected = refApply(expected, ev);
    }
    const batch = foldBatch(initial, events, "c1");
    expect(batch).toEqual({ rows: expected, snapshot: false, direct: true });
    expect(JSON.stringify(initial)).toBe(initialSnapshot);

    const withSnap: SyncStreamEvent[] = [
      ...events,
      {
        op: "snapshot",
        rows: [
          { id: "s-1", title: "Snap 1" },
          { id: "s-2", title: "Snap 2" },
        ],
        at: 10,
        client: "c2",
        origin: "remote",
      },
      { op: "move", id: "s-2", before: "s-1", at: 11, client: "c1", origin: "local" },
    ];
    let expectedSnap = [...initial];
    for (const ev of withSnap) expectedSnap = refApply(expectedSnap, ev);
    expect(foldBatch(initial, withSnap, "c1")).toEqual({ rows: expectedSnap, snapshot: true, direct: false });
  });
});

describe("wave 55a: pages/changelog/areas", () => {
  function refAreaOf(title: string, label?: string): AreaKey | undefined {
    for (const text of [label, title]) {
      const hit = text ? AREAS.find(([, pattern]) => pattern.test(text)) : undefined;
      if (hit) return hit[0];
    }
    return undefined;
  }

  test("areaOf matches reference regex priority on single, overlapping, boundary, and Unicode cases", () => {
    const cases: Array<[string, string | undefined]> = [
      ["Fix sidebar drag flicker", undefined],
      ["Keep workspace group open", undefined],
      ["Workspace groups collapsed", undefined],
      ["What's new tab shortcut", undefined],
      ["Open new tab beside pane", undefined],
      ["Fix dictation in composer", undefined],
      ["Cloud startup optimization", undefined],
      ["Agent pane transcript scrolling", undefined],
      ["Sub-session cleanup on close", undefined],
      ["Sub-sessions retry handling", undefined],
      ["Home chief summary layout", undefined],
      ["Tab row hover flicker", undefined],
      ["Terminal scrollback buffer", undefined],
      ["Shell command parser", undefined],
      ["Browser link preview", undefined],
      ["Command palette ranking", undefined],
      ["Settings sync conflict", undefined],
      ["Update card progress", undefined],
      ["Updated card release notes", undefined],
      ["Restart to update cleanly", undefined],
      ["What's new formatting", undefined],
      ["Roll back previous build", undefined],
      ["Keyboard shortcuts conflict", undefined],
      ["Fix keys repeat rate", undefined],
      ["Fix API key rotation", undefined],
      ["Split panes resize jump", undefined],
      ["Windows focus restore", undefined],
      ["Unrelated internal refactor", undefined],
      ["Check İsidebar and sidebarİ boundaries", undefined],
      ["Windows crash", "sidebar"],
      ["", ""],
    ];
    for (const [title, label] of cases) {
      expect(areaOf(title, label)).toBe(refAreaOf(title, label));
    }
  });

  test("byArea sorts named areas by count then first appearance and puts undefined last", () => {
    const items = [
      { id: 1, area: undefined as AreaKey | undefined },
      { id: 2, area: "tabs" as AreaKey },
      { id: 3, area: "sidebar" as AreaKey },
      { id: 4, area: "tabs" as AreaKey },
      { id: 5, area: "cloud" as AreaKey },
      { id: 6, area: "sidebar" as AreaKey },
      { id: 7, area: undefined as AreaKey | undefined },
    ];
    expect(byArea(items)).toEqual([
      { area: "tabs", items: [items[1]!, items[3]!] },
      { area: "sidebar", items: [items[2]!, items[5]!] },
      { area: "cloud", items: [items[4]!] },
      { area: undefined, items: [items[0]!, items[6]!] },
    ]);
  });
});

describe("wave 55a: cloudStartCarry", () => {
  const att = (id: string): ComposerAttachment =>
    ({ id, kind: "file", name: `${id}.ts` }) as unknown as ComposerAttachment;

  test("holdsDraft and promptBeforeTyped match reference across text, single, multi, and missing attachments", () => {
    expect(holdsDraft(undefined)).toBe(false);
    expect(holdsDraft({ text: "   \n\t ", attachments: [] })).toBe(false);
    expect(holdsDraft({ text: "", attachments: [att("a1")] })).toBe(true);
    expect(holdsDraft({ text: "\u00a0", attachments: [] })).toBe(false);

    const composer: CloudStartDraft = {
      text: "First prompt\n\nSecond draft",
      attachments: [att("a1"), att("a2"), att("a3"), att("a4")],
    };
    const typed: CloudStartDraft = {
      text: "Second draft",
      attachments: [att("a2"), att("a4")],
    };
    expect(promptBeforeTyped(composer, typed)).toEqual({
      prompt: { text: "First prompt", attachments: [att("a1"), att("a3")] },
      typed,
    });

    // Missing attachment returns undefined
    expect(
      promptBeforeTyped(composer, { text: "Second draft", attachments: [att("a2"), att("missing")] }),
    ).toBeUndefined();

    // Text-only typed draft
    expect(promptBeforeTyped(composer, { text: "Second draft", attachments: [] })).toEqual({
      prompt: { text: "First prompt", attachments: composer.attachments },
      typed: { text: "Second draft", attachments: [] },
    });

    // Single-attachment typed draft without text
    expect(
      promptBeforeTyped(
        { text: "Only prompt", attachments: [att("a1"), att("a2")] },
        { text: "  ", attachments: [att("a2")] },
      ),
    ).toEqual({
      prompt: { text: "Only prompt", attachments: [att("a1")] },
      typed: { text: "  ", attachments: [att("a2")] },
    });
  });
});

describe("wave 55a: subagents/trayHeadOrder", () => {
  const cmd = (id: string, startedAt?: number): TrayItem =>
    ({ kind: "command", command: { id, startedAt, command: `run ${id}` } }) as unknown as TrayItem;

  test("longestRunningFirst is stable for monotonic, small unsorted, and large shuffled lists", () => {
    const mono = Array.from({ length: 30 }, (_, i) => cmd(`m-${i}`, 1000 + i * 10));
    expect(longestRunningFirst(mono)).toEqual(mono);

    const small = [cmd("b", 200), cmd("u1"), cmd("a", 100), cmd("b2", 200), cmd("u2")];
    expect(longestRunningFirst(small).map((x) => (x as { command: { id: string } }).command.id)).toEqual([
      "a",
      "b",
      "b2",
      "u1",
      "u2",
    ]);

    const large = Array.from({ length: 48 }, (_, i) =>
      cmd(`l-${i}`, i % 7 === 0 ? undefined : 1000 + ((i * 19) % 12) * 100),
    );
    const refSorted = large
      .map((item, index) => ({
        item,
        index,
        start: (item as { command: { startedAt?: number } }).command.startedAt ?? Number.POSITIVE_INFINITY,
      }))
      .sort((a, b) => a.start - b.start || a.index - b.index)
      .map(({ item }) => item);
    expect(longestRunningFirst(large)).toEqual(refSorted);
    expect(runSince(500, mono)).toBe(500);
    expect(runSince(undefined, mono)).toBe(1000);
    expect(runSince(100, [])).toBeUndefined();
  });
});

describe("wave 55a: harnesses/hostCommand lastLine", () => {
  const refLastLine = (text: string): string | undefined =>
    cleanShellOutput(text)
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean)
      .at(-1);

  test("matches reference across plain, CRLF, CR progress bars, ANSI CSI/ESC, OSC, and Unicode whitespace", () => {
    const samples = [
      "",
      "   \n\t\n  ",
      "first\nsecond\n  final line  \n\n",
      "line1\r\nline2\r\n  done  \r\n  \r\n",
      "loading 10%\rloading 50%\rInstalled demo-cli\r\n",
      "foo\r\r\nbar\r\n",
      "bar\r\r\n",
      "\u001b[32mok\u001b[0m\n\u001b[1mReady\u001b[0m\n\u001b[0m   \u001b[0m\n",
      "\u001b]0;title\nacross\u0007real last line\n",
      "\u00a0  hello world \u2003\n\u00a0\n",
      "only one line without newline",
      "a\r",
      "prev\nblank\r   ",
    ];
    for (const sample of samples) {
      expect(lastLine(sample)).toBe(refLastLine(sample));
    }
  });
});
