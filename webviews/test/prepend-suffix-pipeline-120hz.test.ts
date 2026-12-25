// l10n-allow-file: differential equivalence and 120Hz duress benchmark for older-page prepend
// suffix preservation across OrderedRows, foldOlder, turnViewFrom, layoutConversation,
// transcriptRepositoriesFrom, and retryScanOf.
import { describe, expect, test } from "bun:test";
import { performance } from "node:perf_hooks";
import { layoutWork } from "../src/agent-session/acpmux/conversation/layoutCarry";
import { latestMessageIndex } from "../src/agent-session/acpmux/conversation/messagePlacement";
import { keptSuffix, noteKeptSuffix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { transcriptRepositoriesFrom } from "../src/agent-session/acpmux/conversation/transcriptRepositories";
import { retryScanOf, turnViewFrom } from "../src/agent-session/acpmux/conversation/turns";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import { type AcpmuxRow, LayoutBuffers, layoutConversation } from "../src/agent-session/acpmux/model";

function makeTurn(
  t: number,
  opts: {
    repo?: string;
    failed?: boolean;
    failoverFrom?: string;
    dayOffsetMs?: number;
  } = {},
): AcpmuxRow[] {
  const base = 1_700_000_000_000 + (opts.dayOffsetMs ?? 0) + t * 10_000;
  const repoMention = opts.repo ? ` in ${opts.repo}#${t}` : "";
  const rows: AcpmuxRow[] = [
    {
      id: `u-${t}`,
      kind: "user",
      seq: t * 6 + 1,
      version: 1,
      at: base,
      text: `Turn ${t}: investigate module_${t % 20}.ts${repoMention}`,
    } as AcpmuxRow,
    {
      id: `a1-${t}`,
      kind: "activity",
      seq: t * 6 + 2,
      version: 1,
      at: base + 1000,
      turnId: `t-${t}`,
      items: [
        {
          kind: "tool",
          tool: {
            id: `call-${t}-1`,
            title: `Read file_${t}.ts`,
            status: "completed",
            kind: "read",
            startedAt: base + 1000,
          },
        },
      ],
      toolCount: 1,
    } as AcpmuxRow,
    {
      id: `r-${t}`,
      kind: "assistant",
      seq: t * 6 + 3,
      version: 1,
      at: base + 4000,
      turnId: `t-${t}`,
      text: `Updated \`module_${t % 20}.ts\`${repoMention}.\n\n\`\`\`ts\nexport const v${t} = ${t};\n\`\`\``,
    } as AcpmuxRow,
    {
      id: `s-${t}`,
      kind: "turnSummary",
      seq: t * 6 + 4,
      version: 1,
      at: base + 5000,
      turnId: `t-${t}`,
      status: opts.failed ? "failed" : "completed",
      durationMs: 5000,
    } as AcpmuxRow,
  ];
  if (opts.failoverFrom) {
    rows.push({
      id: `fo-${t}`,
      kind: "failover",
      seq: t * 6 + 5,
      version: 1,
      at: base + 5500,
      failover: { from: opts.failoverFrom, to: "codex" },
    } as AcpmuxRow);
  }
  return rows;
}

describe("older-page prepend suffix preservation (differential equivalence + 120Hz duress)", () => {
  test("turnViewFrom, layoutConversation, transcriptRepositoriesFrom, and retryScanOf match from-scratch bit-for-bit across cross-seam edge cases", () => {
    const expanded = new Set<string>();
    const now = 1_700_500_000_000;

    const suffixRaw: AcpmuxRow[] = [];
    for (let t = 50; t < 120; t += 1) {
      suffixRaw.push(
        ...makeTurn(t, {
          repo: t === 60 ? "acme/alpha" : t === 95 ? "acme/beta" : undefined,
          failed: t === 55 || t === 119,
          failoverFrom: t === 70 ? "claude" : undefined,
          dayOffsetMs: t >= 80 ? 86_400_000 : 0,
        }),
      );
    }

    let tv = turnViewFrom(suffixRaw, expanded, { now, working: false });
    const cache = new Map();
    const known = new WeakMap();
    const buffers = new LayoutBuffers();
    let lay = layoutConversation(
      tv.rows,
      680,
      cache,
      undefined,
      known,
      undefined,
      "sess-equiv",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    const repoCache = new Map();
    let repo = transcriptRepositoriesFrom(tv.rows, "acme/default", repoCache);
    let retry = retryScanOf(tv.rows);

    const pages: AcpmuxRow[][] = [];
    const p1: AcpmuxRow[] = [];
    for (let t = 25; t < 50; t += 1) {
      p1.push(
        ...makeTurn(t, {
          repo: t === 48 ? "acme/alpha" : t === 30 ? "acme/gamma" : undefined,
          failed: t === 49,
          dayOffsetMs: -86_400_000,
        }),
      );
    }
    pages.push(p1);

    const p2: AcpmuxRow[] = [];
    for (let t = 0; t < 25; t += 1) {
      p2.push(
        ...makeTurn(t, {
          repo: t === 20 ? "acme/delta" : undefined,
          failed: t === 10,
          failoverFrom: t === 15 ? "gemini" : undefined,
          dayOffsetMs: -2 * 86_400_000,
        }),
      );
    }
    pages.push(p2);

    let raw = suffixRaw;
    for (const older of pages) {
      const nextRaw = [...older, ...raw];
      noteKeptSuffix(nextRaw, raw, raw.length);

      const nextTv = turnViewFrom(nextRaw, expanded, { now, working: false }, tv);
      const freshTv = turnViewFrom(nextRaw, expanded, { now, working: false });

      expect(nextTv.rows.length).toBe(freshTv.rows.length);
      expect(nextTv.retryAt).toBe(freshTv.retryAt);
      expect(nextTv.starts).toEqual(freshTv.starts);
      expect(nextTv.dated).toEqual(freshTv.dated);
      expect(nextTv.failures).toEqual(freshTv.failures);
      expect(nextTv.harnessSwitches).toEqual(freshTv.harnessSwitches);
      for (let i = 0; i < nextTv.rows.length; i += 1) {
        expect(nextTv.rows[i]!.id).toBe(freshTv.rows[i]!.id);
        expect(nextTv.rows[i]!.kind).toBe(freshTv.rows[i]!.kind);
        expect(nextTv.rows[i]!.recovered).toBe(freshTv.rows[i]!.recovered);
        expect(nextTv.rows[i]!.harness).toBe(freshTv.rows[i]!.harness);
      }
      expect(keptSuffix(tv.rows, nextTv.rows)).toBeGreaterThan(200);

      const carriedBefore = layoutWork.carried;
      const nextLay = layoutConversation(
        nextTv.rows,
        680,
        cache,
        undefined,
        known,
        { rows: tv.rows, layout: lay },
        "sess-equiv",
        undefined,
        undefined,
        undefined,
        buffers,
      );
      expect(layoutWork.carried - carriedBefore).toBeGreaterThan(200);

      const freshLay = layoutConversation(
        nextTv.rows,
        680,
        new Map(),
        undefined,
        new WeakMap(),
        undefined,
        "sess-equiv",
      );
      expect(nextLay.totalHeight).toBeCloseTo(freshLay.totalHeight, 6);
      expect(nextLay.tailGap ?? 0).toBeCloseTo(freshLay.tailGap ?? 0, 6);
      expect(nextLay.restBand ?? 0).toBeCloseTo(freshLay.restBand ?? 0, 6);
      expect(latestMessageIndex(nextLay)).toBe(latestMessageIndex(freshLay));
      for (let i = 0; i < nextTv.rows.length; i += 1) {
        expect(nextLay.tops[i]).toBeCloseTo(freshLay.tops[i]!, 6);
        expect(nextLay.heights[i]).toBeCloseTo(freshLay.heights[i]!, 6);
        expect(nextLay.gaps![i]).toBeCloseTo(freshLay.gaps![i]!, 6);
        expect(nextLay.marks![i]).toBe(freshLay.marks![i]);
      }

      const nextRepo = transcriptRepositoriesFrom(nextTv.rows, "acme/default", repoCache, repo);
      const freshRepo = transcriptRepositoriesFrom(nextTv.rows, "acme/default", new Map());
      expect(nextRepo.marks).toEqual(freshRepo.marks);
      for (let i = 0; i < nextTv.rows.length; i += 17) {
        expect(nextRepo.at(i)).toBe(freshRepo.at(i));
      }

      const nextRetry = retryScanOf(nextTv.rows, retry);
      const freshRetry = retryScanOf(nextTv.rows);
      expect(nextRetry.prompt).toBe(freshRetry.prompt);
      expect(nextRetry.footer).toBe(freshRetry.footer);
      expect(nextRetry.target).toEqual(freshRetry.target);

      raw = nextRaw;
      tv = nextTv;
      lay = nextLay;
      repo = nextRepo;
      retry = nextRetry;
    }
  });

  test("OrderedRows incremental backgroundTaskRows, rowsForToolCall, and prependSavedHeld stay exact across mutations", () => {
    const rows = new OrderedRows();
    rows.current = 100;
    const toolRow = {
      id: "act-1",
      kind: "activity",
      version: 1,
      at: 1000,
      items: [{ kind: "tool", tool: { id: "call-A", title: "Run", status: "running" } }],
    } as AcpmuxRow;
    const bgRow = {
      id: "bg-1",
      kind: "backgroundTask",
      version: 1,
      at: 1100,
      backgroundTask: { taskId: "t1", status: "completed", summary: "done" },
    } as unknown as AcpmuxRow;
    rows.set(toolRow.id, toolRow);
    rows.set(bgRow.id, bgRow);

    expect(rows.rowsForToolCall("call-A").map((r) => r.id)).toEqual(["act-1"]);
    expect(rows.backgroundTaskRows().map((r) => r.id)).toEqual(["bg-1"]);

    rows.beginPrepend(100);
    rows.current = 50;
    const pageRow = {
      id: "act-page",
      kind: "activity",
      version: 1,
      at: 500,
      items: [{ kind: "tool", tool: { id: "call-A", title: "Run", status: "completed" } }],
    } as AcpmuxRow;
    rows.set(pageRow.id, pageRow);
    rows.delete("bg-1");
    rows.endPrepend();

    expect(rows.prependedCreatedIds().has("act-page")).toBe(true);
    expect(rows.prependedCreatedIds().has("act-1")).toBe(false);
    expect(rows.prependedSavedHeld().get("bg-1")?.id).toBe("bg-1");
    expect(rows.backgroundTaskRows()).toEqual([]);
    expect(
      rows
        .rowsForToolCall("call-A")
        .map((r) => r.id)
        .sort(),
    ).toEqual(["act-1", "act-page"]);

    rows.clear();
    expect(rows.rowsForToolCall("call-A")).toEqual([]);
    expect(rows.backgroundTaskRows()).toEqual([]);
  });

  test("120Hz duress: 10 older-page prepends onto 2,000-turn chat preserve suffix in O(prepended)", () => {
    let raw: AcpmuxRow[] = [];
    for (let t = 400; t < 2400; t += 1) raw.push(...makeTurn(t));
    const expanded = new Set<string>();
    const now = 1_700_050_000_000;
    let tv = turnViewFrom(raw, expanded, { now, working: false });
    const cache = new Map();
    const known = new WeakMap();
    const buffers = new LayoutBuffers();
    let lay = layoutConversation(
      tv.rows,
      680,
      cache,
      undefined,
      known,
      undefined,
      "sess-duress",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    const repoCache = new Map();
    let repo = transcriptRepositoriesFrom(tv.rows, undefined, repoCache);
    let retry = retryScanOf(tv.rows);

    const tvMs: number[] = [];
    const layMs: number[] = [];
    const repoMs: number[] = [];
    let totalCarried = 0;

    for (let page = 0; page < 10; page += 1) {
      const startTurn = 400 - (page + 1) * 40;
      const older: AcpmuxRow[] = [];
      for (let t = startTurn; t < startTurn + 40; t += 1) older.push(...makeTurn(t));
      const nextRaw = [...older, ...raw];
      noteKeptSuffix(nextRaw, raw, raw.length);

      let t0 = performance.now();
      const nextTv = turnViewFrom(nextRaw, expanded, { now, working: false }, tv);
      tvMs.push(performance.now() - t0);

      const carriedBefore = layoutWork.carried;
      t0 = performance.now();
      const nextLay = layoutConversation(
        nextTv.rows,
        680,
        cache,
        undefined,
        known,
        { rows: tv.rows, layout: lay },
        "sess-duress",
        undefined,
        undefined,
        undefined,
        buffers,
      );
      layMs.push(performance.now() - t0);
      totalCarried += layoutWork.carried - carriedBefore;

      t0 = performance.now();
      const nextRepo = transcriptRepositoriesFrom(nextTv.rows, undefined, repoCache, repo);
      repoMs.push(performance.now() - t0);

      const nextRetry = retryScanOf(nextTv.rows, retry);
      expect(nextRetry.prompt).toBe(retry.prompt + (nextTv.rows.length - tv.rows.length));
      expect(keptSuffix(tv.rows, nextTv.rows)).toBeGreaterThan(7500);

      raw = nextRaw;
      tv = nextTv;
      lay = nextLay;
      repo = nextRepo;
      retry = nextRetry;
    }

    const p50 = (arr: number[]) => +[...arr].sort((a, b) => a - b)[Math.floor(arr.length / 2)]!.toFixed(3);
    console.info(
      `[bench:prepend-pipeline] 10x 40-turn prepends onto 2000 turns -> turnView_p50=${p50(tvMs)}ms layout_p50=${p50(layMs)}ms repo_p50=${p50(repoMs)}ms carriedRows=${totalCarried}`,
    );
    expect(totalCarried).toBeGreaterThan(75_000);
  });
});
