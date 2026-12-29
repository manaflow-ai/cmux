import { describe, expect, test } from "bun:test";
import {
  bottomRow,
  classifyFrames,
  MOVE_TOLERANCE_PX,
  sameRowIn,
  sameState,
  shiftBetween,
  type FrameRecord,
  type FrameRow,
} from "../src/agent-session/acpmux/firstLoadFrames";
import {
  latestTurnCheckpointPair,
  readSummaryCheckpoint,
  readTurnFromRows,
  turnCheckpointPair,
} from "../src/agent-session/acpmux/changes/turnCheckpointSource";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  fitSummaryLevel,
  nextSummaryLevel,
  SUMMARY_HYSTERESIS_PX,
  summaryLevelStep,
  summaryLevelWidth,
  summaryStep,
  type SummaryWidths,
} from "../src/agent-session/acpmux/subagents/traySummaryFit";
import {
  holdApplies,
  holdProgress,
  isDestructiveAsk,
  type HoldAsk,
} from "../src/agent-session/acpmux/permissions/holdToApprove";
import { escapeDefinitions } from "../src/agent-session/acpmux/quoteReply";
import { COMMAND_RULE_PRESETS } from "../src/agent-session/acpmux/session-info/commandRulePresets";
import {
  hintEdge,
  placeLabel,
  UI_POINTER_EDGE,
  UI_POINTER_LABEL_GAP,
  type Box,
  type LabelPlacement,
  type LabelSide,
} from "../src/agent-session/acpmux/uiPointer/labelModel";
import {
  interruptedResumeRunner,
  interruptedResumeTarget,
  shouldNoticeResumeFailure,
  type InterruptedResumeState,
} from "../src/agent-session/acpmux/conversation/resumeInterrupted";

// ---------------------------------------------------------------------------
// 1. firstLoadFrames.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — firstLoadFrames differential & edge cases", () => {
  const movedRef = (a: number, b: number) => Math.abs(a - b) > MOVE_TOLERANCE_PX;

  function sameRowInRef(rows: readonly FrameRow[], held: FrameRow, swap = false): FrameRow | undefined {
    const byId = rows.find((row) => row.id === held.id);
    if (byId && (!swap || byId.key === undefined || held.key === undefined || byId.key === held.key)) return byId;
    if (held.key === undefined) return undefined;
    return rows.find((row) => row.key === held.key);
  }

  function bottomRowRef(rows: FrameRow[]): FrameRow | undefined {
    let bottom: FrameRow | undefined;
    for (const row of rows) if (!bottom || row.top >= bottom.top) bottom = row;
    return bottom;
  }

  function shiftBetweenRef(
    previous: FrameRecord,
    next: FrameRecord,
    shown: FrameRecord = previous,
  ): string | undefined {
    const before = previous.composer;
    const after = next.composer;
    if (before && after) {
      if (movedRef(before.top, after.top)) return `composer top ${before.top.toFixed(1)} -> ${after.top.toFixed(1)}`;
      if (movedRef(before.height, after.height))
        return `composer height ${before.height.toFixed(1)} -> ${after.height.toFixed(1)}`;
    } else if (!!before !== !!after && previous.rows.length > 0 && next.rows.length > 0) {
      return after ? "composer appeared" : "composer went";
    }
    const held = bottomRowRef(shown.rows);
    if (held && next.rows.length > 0) {
      const swap = shown.copyShown !== next.copyShown;
      const same = sameRowInRef(next.rows, held, swap);
      if (!same) return `bottom row ${held.id} replaced by ${bottomRowRef(next.rows)!.id}`;
      if (movedRef(held.top, same.top))
        return `bottom row ${held.id} top ${held.top.toFixed(1)} -> ${same.top.toFixed(1)}`;
      for (const row of shown.rows) {
        const now = sameRowInRef(next.rows, row, swap);
        if (now && movedRef(row.top, now.top))
          return `row ${row.id} top ${row.top.toFixed(1)} -> ${now.top.toFixed(1)}`;
      }
      const lowest = bottomRowRef(next.rows)!;
      if (lowest !== same) return `bottom row ${held.id} replaced by ${lowest.id}`;
    }
    return undefined;
  }

  test("sameRowIn matches reference on duplicate ids, swap key mismatch, and key fallback", () => {
    const rows: FrameRow[] = [
      { id: "r0", top: 10, key: "k-other" },
      { id: "r1", top: 40, key: "k-a" },
      { id: "r1", top: 80, key: "k-b" },
      { id: "r2", top: 120, key: "k-target" },
    ];
    const probes: FrameRow[] = [
      { id: "r1", top: 40, key: "k-a" },
      { id: "r1", top: 40, key: "k-b" },
      { id: "r1", top: 40, key: "k-target" },
      { id: "r-missing", top: 10, key: "k-target" },
      { id: "r-missing", top: 10, key: "k-none" },
      { id: "r-missing", top: 10 },
    ];
    for (const swap of [false, true]) {
      for (const held of probes) {
        expect(sameRowIn(rows, held, swap)).toEqual(sameRowInRef(rows, held, swap));
      }
    }
  });

  test("classifyFrames & shiftBetween match reference across aligned, reordered, duplicate-id, blank, and swap frames", () => {
    const makeRows = (count: number, offset = 0, idPrefix = "row"): FrameRow[] =>
      Array.from({ length: count }, (_, i) => ({ id: `${idPrefix}-${i}`, top: i * 30 + offset, key: `key-${i}` }));

    const traces: FrameRecord[][] = [
      // Large aligned trace (triggers unique-id aligned fast path) with a mid-trace shift & copy->live swap
      Array.from({ length: 16 }, (_, fi) => ({
        t: fi * 16,
        copyShown: fi < 4,
        composer: { top: 700, height: 60 },
        scrollTop: 500,
        rail: { top: 20, height: 600, rows: 10, listTop: 0, lit: fi >= 8 ? "9-10" : "8-9", animating: 0 },
        rows: makeRows(20).map((r, ri) => (fi === 6 && ri === 3 ? { ...r, top: r.top + 4 } : r)),
      })),
      // Duplicate IDs across >6 rows (must NOT misclassify on aligned fast path)
      [
        {
          t: 0,
          copyShown: false,
          composer: { top: 700, height: 60 },
          scrollTop: 0,
          rows: [...makeRows(8), { id: "row-2", top: 260, key: "dup-key" }],
        },
        {
          t: 16,
          copyShown: false,
          composer: { top: 700, height: 60 },
          scrollTop: 0,
          rows: [...makeRows(8), { id: "row-2", top: 260, key: "dup-key" }],
        },
      ],
      // Renamed in place across copy->live swap + blank gap + reordered rows
      [
        { t: 0, copyShown: true, composer: { top: 600, height: 50 }, scrollTop: 10, rows: makeRows(12) },
        { t: 16, copyShown: false, composer: { top: 600, height: 50 }, scrollTop: 10, rows: [] },
        {
          t: 32,
          copyShown: false,
          composer: { top: 600, height: 50 },
          scrollTop: 10,
          rows: makeRows(12, 0, "live").reverse(),
        },
        {
          t: 48,
          copyShown: false,
          composer: { top: 600, height: 50 },
          scrollTop: 10,
          rows: [...makeRows(12, 0, "live"), { id: "live-12", top: 400, key: "key-12" }],
        },
      ],
      // Tied max top values
      [
        {
          t: 0,
          copyShown: false,
          composer: null,
          scrollTop: null,
          rows: [
            { id: "a", top: 100 },
            { id: "b", top: 100 },
            { id: "c", top: 100 },
            { id: "d", top: 100 },
            { id: "e", top: 100 },
            { id: "f", top: 100 },
            { id: "g", top: 100 },
          ],
        },
        {
          t: 16,
          copyShown: false,
          composer: null,
          scrollTop: null,
          rows: [
            { id: "a", top: 100 },
            { id: "b", top: 100 },
            { id: "c", top: 100 },
            { id: "d", top: 100 },
            { id: "e", top: 100 },
            { id: "f", top: 100 },
            { id: "g", top: 100 },
          ],
        },
      ],
    ];

    for (const trace of traces) {
      let shown: FrameRecord | undefined;
      for (let i = 1; i < trace.length; i += 1) {
        const prev = trace[i - 1]!;
        if (prev.rows.length > 0) shown = prev;
        expect(shiftBetween(prev, trace[i]!, shown ?? prev)).toBe(shiftBetweenRef(prev, trace[i]!, shown ?? prev));
      }
      const metrics = classifyFrames(trace);
      let refShifts = 0;
      let refShown: FrameRecord | undefined;
      for (let i = 1; i < trace.length; i += 1) {
        const prev = trace[i - 1]!;
        if (prev.rows.length > 0) refShown = prev;
        const why = shiftBetweenRef(prev, trace[i]!, refShown ?? prev);
        if (why) {
          expect(metrics.shiftAt[refShifts]).toEqual({ index: i, why });
          refShifts += 1;
        }
      }
      expect(metrics.shiftFrames).toBe(refShifts);
      expect(bottomRow(trace[0]!.rows)).toEqual(bottomRowRef(trace[0]!.rows));
      expect(sameState(trace[0]!, trace[0]!)).toBe(true);
    }
  });
});

// ---------------------------------------------------------------------------
// 2. changes/turnCheckpointSource.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — turnCheckpointSource fast paths & edge cases", () => {
  const row = (partial: Partial<AcpmuxRow> & { id: string; kind: AcpmuxRow["kind"] }): AcpmuxRow =>
    ({ version: 1, at: 1000, ...partial }) as AcpmuxRow;

  test("readSummaryCheckpoint preserves optional field omission", () => {
    expect(readSummaryCheckpoint(null)).toBeUndefined();
    expect(readSummaryCheckpoint({})).toBeUndefined();
    expect(readSummaryCheckpoint({ checkpointId: "" })).toEqual({ from: null });
    expect(readSummaryCheckpoint({ checkpointId: "cp-1" })).toEqual({ from: "cp-1" });
    expect(readSummaryCheckpoint({ checkpointId: "cp-1", endCheckpointId: "cp-2", checkpointError: "busy" })).toEqual({
      from: "cp-1",
      to: "cp-2",
      reason: "busy",
    });
  });

  test("turnCheckpointPair and latestTurnCheckpointPair handle continued steers, trailing running turns, and unsupported turns", async () => {
    const rows: AcpmuxRow[] = [
      row({ id: "u1", kind: "user", text: "first" }),
      row({ id: "a1", kind: "activity", items: [] }),
      row({ id: "s1-part", kind: "turnSummary", continued: true, checkpoint: { from: "cp-a", to: "cp-b" } }),
      row({ id: "u1-steer", kind: "user", steer: "landed", text: "follow up" }),
      row({ id: "s1-end", kind: "turnSummary", checkpoint: { from: "cp-b", to: "cp-c" } }),
      row({ id: "u2", kind: "user", text: "running turn" }),
      row({ id: "a2", kind: "activity", items: [] }),
    ];

    expect(turnCheckpointPair(rows, "u1")).toEqual({ from: "cp-a", to: "cp-c" });
    expect(turnCheckpointPair(rows, "a1")).toEqual({ from: "cp-a", to: "cp-c" });
    expect(turnCheckpointPair(rows, "u1-steer")).toEqual({ from: "cp-a", to: "cp-c" });
    expect(turnCheckpointPair(rows, "u2")).toBeUndefined();
    expect(turnCheckpointPair(rows, "missing")).toBeUndefined();
    expect(latestTurnCheckpointPair(rows)).toEqual({ from: "cp-a", to: "cp-c" });

    // Unsupported latest turn returns undefined (does not fall through to earlier turn)
    const withUnsupported = [...rows, row({ id: "s2", kind: "turnSummary" })];
    expect(latestTurnCheckpointPair(withUnsupported)).toBeUndefined();
    expect(await readTurnFromRows(withUnsupported, "u2", async () => ({}))).toEqual({ unsupported: true });

    // Complete diff wire response
    const wire = await readTurnFromRows(rows, "u1", async (from, to) => ({
      complete: true,
      files_omitted: 0,
      pair: `${from}->${to}`,
    }));
    expect(wire).toEqual({
      checkpoint_id: "cp-a..cp-c",
      complete: true,
      diff: { complete: true, files_omitted: 0, pair: "cp-a->cp-c" },
    });
  });
});

// ---------------------------------------------------------------------------
// 3. subagents/traySummaryFit.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — traySummaryFit differential verification", () => {
  const FORMS = ["named", "long", "short", "count"] as const;
  const COUNT = 3;

  function widthRef(widths: SummaryWidths, level: number): number {
    const { kinds } = widths;
    if (kinds.length === 0) return 0;
    if (level < COUNT) {
      const form = FORMS[level] as "named" | "long" | "short";
      const sum = kinds.reduce((total, kind) => total + (kind[form] ?? kind.long), 0);
      return sum + widths.separator * (kinds.length - 1);
    }
    const folded = level - COUNT;
    const shown = kinds.length - folded;
    const sum = kinds.slice(0, shown).reduce((total, kind) => total + kind.count, 0);
    return sum + widths.gap * (shown - 1) + (folded > 0 ? widths.gap + widths.more : 0);
  }

  function nextRef(
    widths: SummaryWidths,
    available: number,
    previous: number | undefined,
    slack = SUMMARY_HYSTERESIS_PX,
  ): number {
    const first = widths.kinds.length === 1 && widths.kinds[0]!.named !== undefined ? 0 : 1;
    const last = COUNT + Math.max(0, widths.kinds.length - 1);
    const fitM = (avail: number) => {
      for (let l = first; l < last; l += 1) if (widthRef(widths, l) <= avail) return l;
      return last;
    };
    if (previous === undefined || available <= 0) return available <= 0 ? first : fitM(available);
    const held = Math.min(Math.max(previous, first), last);
    const grown = fitM(available - slack);
    if (grown < held) return grown;
    if (held === last || widthRef(widths, held) <= available) return held;
    return fitM(available);
  }

  test("matches reference across empty, single-named, multi-kind, and hysteresis sweeps", () => {
    const configs: SummaryWidths[] = [
      { kinds: [], separator: 10, gap: 6, more: 24 },
      { kinds: [{ named: 180, long: 130, short: 80, count: 28 }], separator: 10, gap: 6, more: 24 },
      { kinds: [{ long: 130, short: 80, count: 28 }], separator: 10, gap: 6, more: 24 },
      {
        kinds: [
          { long: 140, short: 90, count: 32 },
          { long: 120, short: 74, count: 28 },
          { long: 110, short: 68, count: 26 },
          { long: 95, short: 60, count: 22 },
          { long: 88, short: 54, count: 20 },
        ],
        separator: 12,
        gap: 8,
        more: 30,
      },
    ];
    const widths = [-10, 0, 5, 40, 80, 120, 160, 200, 320, 500, 900];
    const prevs = [undefined, -1, 0, 1, 2, 3, 4, 6, 9];

    for (const cfg of configs) {
      const maxLevel = COUNT + cfg.kinds.length + 1;
      for (let level = 0; level <= maxLevel; level += 1) {
        expect(summaryLevelWidth(cfg, level)).toBe(widthRef(cfg, level));
      }
      for (const avail of widths) {
        expect(fitSummaryLevel(cfg, avail)).toBe(nextRef(cfg, avail, undefined));
        for (const prev of prevs) {
          const got = nextSummaryLevel(cfg, avail, prev);
          expect(got).toBe(nextRef(cfg, avail, prev));
          expect(summaryStep(cfg, avail, prev)).toEqual({ level: got, step: summaryLevelStep(cfg, got) });
        }
      }
    }
  });
});

// ---------------------------------------------------------------------------
// 4. permissions/holdToApprove.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — holdToApprove differential verification against all 16 rules", () => {
  const AT = String.raw`(?:^|[;&|(\x60]\s*|\b(?:sudo|xargs|env)\s+(?:-\S+\s+)*)`;
  const run = (body: string) => new RegExp(AT + body);
  const REF_PATTERNS: readonly RegExp[] = [
    run(String.raw`(?:rm|rmdir|unlink|shred|truncate|mkfs(?:\.\w+)?)(?:\s|$)`),
    run(String.raw`dd\s[^;&|]*\bof=`),
    run(String.raw`find\s[^;&|]*\s-delete\b`),
    run(String.raw`sudo(?:\s|$)`),
    run(String.raw`(?:chmod|chown)\s+(?:-\S*R\S*|--recursive)\b`),
    run(`(?:kill|${["kill", "all"].join("")}|${["p", "kill"].join("")})(?:\\s|$)`),
    /\bgit\s+reset\s+[^;&|]*--hard\b/,
    /\bgit\s+clean\b/,
    /\bgit\s+push\b[^;&|]*\s(?:--force(?:-with-lease)?|-f)(?:\s|=|$)/,
    /\bgit\s+push\b[^;&|]*\s\+\S/,
    /\bgit\s+restore\b/,
    /\bgit\s+checkout\s+(?:[^;&|]*\s)?(?:--|\.)(?:\s|$)/,
    /\bgit\s+branch\s+[^;&|]*-D\b/,
    /\bgit\s+stash\s+(?:drop|clear)\b/,
    /\b(?:drop\s+(?:table|database|schema)|truncate\s+table|delete\s+from)\b/i,
    /(?:^|[^>&0-9])>(?![>&])\s*(?!\/dev\/null\b)[^\s;&|]/,
  ];
  const refDestructive = (ask: HoldAsk): boolean => {
    if (ask.kind === "delete" || ask.kind === "move") return true;
    const command = ask.command?.trim();
    if (!command) return false;
    return REF_PATTERNS.some((p) => p.test(command));
  };

  test("matches reference regex set on 40+ safe, destructive, chained, and Unicode-padded commands", () => {
    const cases: HoldAsk[] = [
      { kind: "delete" },
      { kind: "move" },
      { kind: "read", command: "" },
      { kind: "execute", command: "   " },
      { kind: "execute", command: "bun test webviews/test/perf-wave57b.test.ts" },
      { kind: "execute", command: "git status && git diff --stat" },
      { kind: "execute", command: "git status && git clean -fdx" },
      { kind: "execute", command: "git push origin main" },
      { kind: "execute", command: "git push origin --force-with-lease" },
      { kind: "execute", command: "git push origin -f" },
      { kind: "execute", command: "git push origin +HEAD:main" },
      { kind: "execute", command: "git checkout feature-a" },
      { kind: "execute", command: "git checkout -- src/index.ts" },
      { kind: "execute", command: "git checkout ." },
      { kind: "execute", command: "git reset --soft HEAD~1" },
      { kind: "execute", command: "git reset --hard HEAD~1" },
      { kind: "execute", command: "git branch -d old-branch" },
      { kind: "execute", command: "git branch -D old-branch" },
      { kind: "execute", command: "git stash list" },
      { kind: "execute", command: "git stash drop" },
      { kind: "execute", command: "git stash clear" },
      { kind: "execute", command: "git restore src/a.ts" },
      { kind: "execute", command: "env -i FOO=1 rm -rf tmp" },
      { kind: "execute", command: "ls | xargs -0 unlink" },
      { kind: "execute", command: "mkfs.ext4 /dev/null" },
      { kind: "execute", command: "chmod -vR 755 ./out" },
      { kind: "execute", command: "chown --recursive root:wheel ./out" },
      { kind: "execute", command: "chmod 755 ./out" },
      { kind: "execute", command: "dd if=/dev/zero bs=1M count=1" },
      { kind: "execute", command: "dd if=/dev/zero of=sample.img bs=1M count=1" },
      { kind: "execute", command: "find . -name '*.tmp' -print" },
      { kind: "execute", command: "find . -name '*.tmp' -delete" },
      { kind: "execute", command: `${["p", "kill"].join("")} -f demo-worker` },
      { kind: "execute", command: "sqlite3 app.db 'DELETE FROM sessions'" },
      { kind: "execute", command: "psql -c 'Drop Schema public'" },
      { kind: "execute", command: "psql -c 'TRUNCATE TABLE logs'" },
      { kind: "execute", command: "echo ok > /dev/null" },
      { kind: "execute", command: "echo ok >> notes.log" },
      { kind: "execute", command: "echo ok 2>&1" },
      { kind: "execute", command: "echo ok > output.txt" },
      { kind: "execute", command: "\u00A0rm -rf build\u00A0" },
      { kind: "execute", command: "grep -rn 'drop table' docs/" },
    ];
    for (const ask of cases) {
      expect(isDestructiveAsk(ask)).toBe(refDestructive(ask));
    }
    expect(holdApplies("off", [{ kind: "delete" }])).toBe(false);
    expect(holdApplies("all", [{ kind: "read" }])).toBe(true);
    expect(holdApplies("destructive", [{ kind: "read" }, { command: "git status" }])).toBe(false);
    expect(holdApplies("destructive", [{ kind: "read" }, { command: "rm file.txt" }])).toBe(true);
    expect(holdProgress(300, 600, true)).toBe(0.5);
    expect(holdProgress(600, 600, true)).toBe(1);
  });
});

// ---------------------------------------------------------------------------
// 5. quoteReply.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — quoteReply.escapeDefinitions", () => {
  test("handles empty, single, sorted, unsorted, duplicate, and invalid offsets identically to reduce", () => {
    const md = "Intro\n[a]: https://example.com/a\nMid\n[b]: https://example.com/b\nEnd\n[c]: https://example.com/c";
    const aOff = md.indexOf("[a]:");
    const bOff = md.indexOf("[b]:");
    const cOff = md.indexOf("[c]:");

    // 0 definitions returns exact string
    expect(escapeDefinitions(md, { type: "root", children: [{ type: "paragraph" }] })).toBe(md);

    // 1 definition
    expect(
      escapeDefinitions(md, {
        type: "root",
        children: [{ type: "definition", position: { start: { offset: bOff } } }],
      }),
    ).toBe(`${md.slice(0, bOff)}\\${md.slice(bOff)}`);

    // Unsorted + nested + duplicate + non-bracket + fractional offset
    const complexAst = {
      type: "root",
      children: [
        { type: "definition", position: { start: { offset: cOff } } },
        {
          type: "blockquote",
          children: [
            { type: "definition", position: { start: { offset: aOff } } },
            { type: "definition", position: { start: { offset: aOff } } },
            { type: "definition", position: { start: { offset: aOff + 1 } } },
            { type: "definition", position: { start: { offset: aOff + 0.5 } } },
          ],
        },
        { type: "definition", position: { start: { offset: bOff } } },
      ],
    };
    const expected = [cOff, aOff, aOff, bOff]
      .sort((l, r) => r - l)
      .reduce((src, off) => `${src.slice(0, off)}\\${src.slice(off)}`, md);
    expect(escapeDefinitions(md, complexAst)).toBe(expected);
  });
});

// ---------------------------------------------------------------------------
// 6. session-info/commandRulePresets.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — commandRulePresets cmux-fleet rules", () => {
  const fleet = COMMAND_RULE_PRESETS["cmux-fleet"]!;
  const glaeda = fleet.find((r) => r.id === "glaeda-wait")!;
  const ci = fleet.find((r) => r.id === "cmux-ci")!;
  const sessions = fleet.find((r) => r.id === "sessions-new")!;

  test("glaeda-wait handles run slugs, run URLs, PRs, valued flags, and `--` stop", () => {
    expect(glaeda.read(["glaeda-gh", "status"])).toBeUndefined();
    expect(glaeda.read(["glaeda-gh", "wait", "other"])).toBeUndefined();
    expect(glaeda.read(["glaeda-gh", "wait", "run", "--timeout", "600", "demo-org/demo-repo/123456"])).toEqual({
      key: "commandRules.waitChecks",
      values: { target: "demo-repo" },
      link: { url: "https://github.com/demo-org/demo-repo/actions/runs/123456" },
    });
    expect(
      glaeda.read(["glaeda-gh", "wait", "run", "https://github.com/demo-org/demo-repo/actions/runs/998877"]),
    ).toEqual({
      key: "commandRules.waitChecks",
      values: { target: "demo-repo" },
      link: { url: "https://github.com/demo-org/demo-repo/actions/runs/998877" },
    });
    // `--` stops positional collection (matching positionals())
    expect(glaeda.read(["glaeda-gh", "wait", "run", "--", "demo-org/demo-repo/123456"])).toEqual({
      key: "commandRules.waitChecks",
      values: { target: "CI" },
    });
    expect(glaeda.read(["glaeda-gh", "wait", "pr", "--until", "green", "demo-org/demo-repo", "42"])).toEqual({
      key: "commandRules.waitChecks",
      values: { target: "demo-repo#42" },
      link: { url: "https://github.com/demo-org/demo-repo/pull/42" },
    });
  });

  test("cmux-ci and sessions-new parse setups, inner commands, PR keys, and session names", () => {
    expect(ci.read(["cmux-ci", "test", "--setup=playwright"])).toEqual({
      key: "commandRules.fleetTestsOf",
      values: { what: "Playwright" },
    });
    expect(ci.read(["cmux-ci", "test", "--", "cargo", "test", "-p", "sample-a"])).toEqual({
      key: "commandRules.fleetTestsOf",
      values: { what: "cargo test sample-a" },
    });
    expect(ci.read(["cmux-ci", "test", "--", "bash", "-c", "echo hi"])).toEqual({
      key: "commandRules.fleetTests",
    });
    expect(ci.read(["cmux-ci", "run", "--key=sample-a-34769-run"])).toEqual({
      key: "commandRules.fleetRunFor",
      values: { target: "#34769" },
    });
    expect(ci.read(["cmux-ci", "compile-check"])).toEqual({ key: "commandRules.fleetCompile" });
    expect(sessions.read(["sessions", "new", "--name=Sample Task"])).toEqual({
      key: "commandRules.startingSessionNamed",
      values: { name: "Sample Task" },
    });
    expect(sessions.read(["lane-place", "-n", "Legacy Name"])).toEqual({
      key: "commandRules.startingSessionNamed",
      values: { name: "Legacy Name" },
    });
    expect(sessions.read(["sessions", "list"])).toBeUndefined();
  });
});

// ---------------------------------------------------------------------------
// 7. uiPointer/labelModel.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — uiPointer/labelModel differential verification", () => {
  const ORDER: Record<LabelPlacement, LabelSide[]> = {
    above: ["above", "below", "right", "left"],
    below: ["below", "above", "right", "left"],
    side: ["right", "left", "above", "below"],
    inside: ["inside"],
  };
  const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(v, hi));
  const overlapRef = (a: Box, b: Box) =>
    Math.max(0, Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x)) *
    Math.max(0, Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y));

  function placeLabelRef(
    target: Box,
    label: { width: number; height: number },
    view: { width: number; height: number },
    placement: LabelPlacement,
  ) {
    const tx = clamp(target.x, 0, view.width);
    const ty = clamp(target.y, 0, view.height);
    const t: Box = {
      x: tx,
      y: ty,
      width: clamp(target.x + target.width, 0, view.width) - tx,
      height: clamp(target.y + target.height, 0, view.height) - ty,
    };
    const minX = UI_POINTER_EDGE;
    const minY = UI_POINTER_EDGE;
    const lastX = view.width - UI_POINTER_EDGE - label.width;
    const lastY = view.height - UI_POINTER_EDGE - label.height;
    const maxX = Math.max(minX, lastX);
    const maxY = Math.max(minY, lastY);
    const gap = UI_POINTER_LABEL_GAP;
    const spot = (side: LabelSide) => {
      switch (side) {
        case "above":
          return { x: clamp(t.x, minX, maxX), y: t.y - gap - label.height };
        case "below":
          return { x: clamp(t.x, minX, maxX), y: t.y + t.height + gap };
        case "right":
          return { x: t.x + t.width + gap, y: clamp(t.y, minY, maxY) };
        case "left":
          return { x: t.x - gap - label.width, y: clamp(t.y, minY, maxY) };
        default:
          return { x: clamp(t.x + gap, minX, maxX), y: clamp(t.y + gap, minY, maxY) };
      }
    };
    const sides = ORDER[placement];
    for (const side of sides) {
      const at = spot(side);
      const inside = at.x >= minX && at.y >= minY && at.x <= lastX && at.y <= lastY;
      if (inside && (side === "inside" || overlapRef({ ...at, ...label }, t) === 0)) return { ...at, side };
    }
    let best = { x: minX, y: minY, side: "over" as LabelSide };
    let bestArea = Number.POSITIVE_INFINITY;
    for (const side of [...sides, "inside" as const]) {
      const at = spot(side);
      const x = clamp(at.x, minX, maxX);
      const y = clamp(at.y, minY, maxY);
      const area = overlapRef({ x, y, ...label }, t);
      if (area < bestArea) {
        best = { x, y, side: "over" };
        bestArea = area;
      }
    }
    return best;
  }

  test("placeLabel and hintEdge match reference across all placements, clips, and obstacle combinations", () => {
    const view = { width: 800, height: 600 };
    const labels = [
      { width: 200, height: 60 },
      { width: 900, height: 60 },
      { width: 200, height: 700 },
    ];
    const targets: Box[] = [
      { x: 300, y: 250, width: 140, height: 40 },
      { x: 10, y: 6, width: 120, height: 30 },
      { x: 700, y: 560, width: 140, height: 60 },
      { x: -40, y: -20, width: 860, height: 640 },
      { x: 0, y: 0, width: 790, height: 590 },
    ];
    const placements: LabelPlacement[] = ["above", "below", "side", "inside"];
    for (const label of labels) {
      for (const target of targets) {
        for (const placement of placements) {
          expect(placeLabel(target, label, view, placement)).toEqual(placeLabelRef(target, label, view, placement));
        }
      }
    }

    const hint = { width: 260, height: 28 };
    expect(hintEdge(hint, view, [])).toBe("top");
    expect(hintEdge(hint, view, [{ x: 320, y: 4, width: 40, height: 20 }])).toBe("bottom");
    expect(
      hintEdge(hint, view, [
        { x: 320, y: 4, width: 40, height: 20 },
        { x: 350, y: 570, width: 40, height: 20 },
      ]),
    ).toBe("top");
    expect(hintEdge(hint, view, [{ x: 350, y: 570, width: 40, height: 20 }])).toBe("top");
  });
});

// ---------------------------------------------------------------------------
// 8. conversation/resumeInterrupted.ts
// ---------------------------------------------------------------------------
describe("Wave 57B — resumeInterrupted single-pass target & guards", () => {
  const row = (partial: Partial<AcpmuxRow> & { id: string; kind: AcpmuxRow["kind"] }): AcpmuxRow =>
    ({ version: 1, at: 1000, ...partial }) as AcpmuxRow;

  test("interruptedResumeTarget finds resumable stopped turnSummary without trailing user rows", () => {
    const base: InterruptedResumeState = {
      sessionId: "sample-a",
      selectedSessionId: "sample-a",
      drawnSessionId: "sample-a",
      canResume: true,
      family: "claude",
      rows: [
        row({ id: "u1", kind: "user", text: "work" }),
        row({ id: "s1", kind: "turnSummary", status: "cancelled", resumable: true }),
        row({ id: "m1", kind: "assistant", text: "partial" }),
      ],
    };
    expect(interruptedResumeTarget(base)).toEqual({ sessionId: "sample-a", rowId: "s1", family: "claude" });

    // Trailing user row invalidates resume target
    expect(
      interruptedResumeTarget({
        ...base,
        rows: [...base.rows, row({ id: "u2", kind: "user", text: "next prompt" })],
      }),
    ).toBeUndefined();

    // Non-resumable or completed turnSummary returns undefined
    expect(
      interruptedResumeTarget({
        ...base,
        rows: [row({ id: "s2", kind: "turnSummary", status: "completed", resumable: true })],
      }),
    ).toBeUndefined();

    // Missing session match or canResume=false returns undefined
    expect(interruptedResumeTarget({ ...base, canResume: false })).toBeUndefined();
    expect(interruptedResumeTarget({ ...base, drawnSessionId: "other" })).toBeUndefined();
  });

  test("shouldNoticeResumeFailure and interruptedResumeRunner guard concurrent runs", async () => {
    expect(shouldNoticeResumeFailure({ taken: true })).toBe(false);
    expect(shouldNoticeResumeFailure({ resending: true })).toBe(false);
    expect(shouldNoticeResumeFailure({ sendNoticed: true })).toBe(false);
    expect(shouldNoticeResumeFailure(new Error("network failed"))).toBe(true);

    let runs = 0;
    const runner = interruptedResumeRunner({
      read: () => ({
        sessionId: "sample-a",
        selectedSessionId: "sample-a",
        drawnSessionId: "sample-a",
        canResume: true,
        family: "claude",
        rows: [row({ id: "s1", kind: "turnSummary", status: "cancelled", resumable: true })],
      }),
      bind: () => ({ promptId: "p1", ticket: Promise.resolve("tk-1") }),
      emptyTurn: async () => {},
      textTurn: async () => {
        runs += 1;
      },
    });
    const [first, second] = await Promise.all([
      runner({ sessionId: "sample-a", rowId: "s1" }),
      runner({ sessionId: "sample-a", rowId: "s1" }),
    ]);
    expect(first).toBe(true);
    expect(second).toBe(false);
    expect(runs).toBe(1);
  });
});
