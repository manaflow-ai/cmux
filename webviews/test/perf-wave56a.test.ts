import { describe, expect, test } from "bun:test";
import { graphemePrefix, initials } from "../src/ui/initials";
import { BUCKETS, BUCKET_MS, FrameTally } from "../src/agent-session/acpmux/conversation/frameTally";
import { splitClaims } from "../src/agent-session/acpmux/conversation/claimMarks";
import type { ClaimCheck } from "../src/agent-session/acpmux/model";
import {
  axisLabelIndexes,
  bandPath,
  bucketLabel,
  bucketTitle,
  formatCount,
  formatMs,
  formatPercent,
  formatTokens,
  formatUSD,
  formatWhen,
  linePath,
  niceMax,
  scaleY,
  slotCenter,
  stackedBars,
  type Plot,
} from "../src/pages/chief-usage/shape";
import type { UsagePoint } from "../src/pages/chief-usage/types";
import { cutBetween, type Span } from "../src/agent-session/acpmux/conversation/lineCut";
import { parseComments, topIndexForLine } from "../src/pages/markdown/comments";
import type { QuoteSourceMap } from "../src/pages/markdown/selectionQuote";
import { catalogProfiles, familyProfiles } from "../src/agent-session/acpmux/pickerProfiles";
import { paneFailureLine } from "../src/agent-session/acpmux/paneFailureLine";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("Wave 56A: ui/initials.ts", () => {
  const seg = new Intl.Segmenter(undefined, { granularity: "grapheme" });
  function refPrefix(text: string, count: number): string {
    let out = "";
    let rem = count;
    for (const part of seg.segment(text)) {
      if (rem-- <= 0) break;
      out += part.segment;
    }
    return out;
  }
  function refInitials(name: string, count = 2): string {
    const words = name.trim().split(/\s+/).filter(Boolean);
    const letters =
      words.length > 1
        ? [refPrefix(words[0]!, 1), refPrefix(words[1]!, 1)]
        : [...seg.segment(refPrefix(words[0] ?? "?", 2))].map((p) => p.segment);
    return letters.slice(0, count).join("").toUpperCase();
  }

  test("graphemePrefix and initials match reference across ASCII, combining marks, emoji, whitespace, and counts", () => {
    const inputs = [
      "",
      "   ",
      "\t\n\r ",
      "A",
      "Alice",
      "Alice Johnson",
      "  bob   smith  jr ",
      "demo\u00a0user",
      "e\u0301clair pastry",
      "e\u0301clair",
      "a\r\nb",
      "👨‍👩‍👧‍👦 family",
      "🇺🇸🇬🇧 flags",
      "🚀",
      "José García",
      "東京 太郎",
      "ßeta",
    ];
    for (const text of inputs) {
      for (const count of [-2, -1, 0, 1, 2, 3, 5]) {
        expect(graphemePrefix(text, count)).toBe(refPrefix(text, count));
        expect(initials(text, count)).toBe(refInitials(text, count));
      }
    }
  });
});

describe("Wave 56A: conversation/frameTally.ts", () => {
  test("buckets accurately, emits sorted pairs, resets cleanly across flushes, and enforces failure stop", async () => {
    const timers: (() => void)[] = [];
    const payloads: Array<{ op: string; bucketMs: number; gaps: [number, number][] }> = [];
    const tally = new FrameTally((cb) => timers.push(cb));

    tally.note(0);
    tally.note(-5);
    tally.note(Number.NaN);
    tally.note(5000);
    tally.note(9999);
    expect(tally.held()).toEqual([]);

    tally.note(33.4);
    tally.note(8.3);
    tally.note(16.6);
    tally.note(16.6);
    tally.note(150);
    expect(tally.held()).toEqual([
      [83, 1],
      [166, 2],
      [334, 1],
      [BUCKETS, 1],
    ]);

    let failCount = 0;
    tally.attach(async (params) => {
      if (failCount > 0) {
        failCount -= 1;
        throw new Error("transient");
      }
      payloads.push(params as { op: string; bucketMs: number; gaps: [number, number][] });
    });

    expect(timers.length).toBe(1);
    timers.shift()!();
    await Promise.resolve();
    expect(payloads).toEqual([
      {
        op: "tally",
        bucketMs: BUCKET_MS,
        gaps: [
          [83, 1],
          [166, 2],
          [334, 1],
          [BUCKETS, 1],
        ],
      },
    ]);
    expect(tally.held()).toEqual([]);

    // Second flush with narrower bucket range verifies clean fill(0) and min/max reset
    tally.note(12.0);
    tally.note(0.05);
    expect(tally.held()).toEqual([
      [0, 1],
      [120, 1],
    ]);
    timers.shift()!();
    await Promise.resolve();
    expect(payloads.length).toBe(2);
    expect(payloads[1]!.gaps).toEqual([
      [0, 1],
      [120, 1],
    ]);
    expect(tally.held()).toEqual([]);

    // Failure counter resets after a successful send
    failCount = 2;
    for (let i = 0; i < 3; i += 1) {
      tally.note(16.6);
      timers.shift()!();
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(payloads.length).toBe(3);
  });
});

describe("Wave 56A: conversation/claimMarks.ts", () => {
  function refSplitClaims(text: string, claims: readonly ClaimCheck[] | undefined) {
    if (!claims?.length || !text) return [text];
    const hits: { start: number; end: number; claim: ClaimCheck }[] = [];
    for (const claim of claims) {
      if (!claim.text) continue;
      let from = 0;
      for (;;) {
        const start = text.indexOf(claim.text, from);
        if (start < 0) break;
        const end = start + claim.text.length;
        if (!hits.some((hit) => start < hit.end && hit.start < end)) hits.push({ start, end, claim });
        from = end;
      }
    }
    if (!hits.length) return [text];
    hits.sort((a, b) => a.start - b.start);
    const out: (string | { claim: ClaimCheck; text: string })[] = [];
    let at = 0;
    for (const hit of hits) {
      if (hit.start > at) out.push(text.slice(at, hit.start));
      out.push({ claim: hit.claim, text: text.slice(hit.start, hit.end) });
      at = hit.end;
    }
    if (at < text.length) out.push(text.slice(at));
    return out;
  }

  test("handles empty inputs, single-claim fast path, and overlapping multi-claim differential fuzzing", () => {
    const c1 = { text: "alpha", kind: "tests", verdict: "supported" } as unknown as ClaimCheck;
    const cEmpty = { text: "", kind: "tests", verdict: "supported" } as unknown as ClaimCheck;
    expect(splitClaims("", [c1])).toEqual([""]);
    expect(splitClaims("hello", undefined)).toEqual(["hello"]);
    expect(splitClaims("hello", [])).toEqual(["hello"]);
    expect(splitClaims("hello", [cEmpty])).toEqual(["hello"]);
    expect(splitClaims("alpha alpha!", [c1])).toEqual([
      { claim: c1, text: "alpha" },
      " ",
      { claim: c1, text: "alpha" },
      "!",
    ]);
    expect(splitClaims("no match here", [c1])).toEqual(["no match here"]);

    const rand = mulberry32(5601);
    const tokens = ["alpha", "beta", "gamma", "alpha beta", "beta gamma", "delta", "a", "ab"];
    for (let trial = 0; trial < 50; trial += 1) {
      const words: string[] = [];
      const n = 8 + Math.floor(rand() * 25);
      for (let i = 0; i < n; i += 1) words.push(tokens[Math.floor(rand() * tokens.length)]!);
      const prose = words.join(" ");
      const claimCount = 1 + Math.floor(rand() * 6);
      const claims: ClaimCheck[] = [];
      for (let c = 0; c < claimCount; c += 1) {
        const phrase = tokens[Math.floor(rand() * tokens.length)]!;
        claims.push({
          text: phrase,
          kind: "tests",
          verdict: c % 2 === 0 ? "supported" : "contradicted",
        } as unknown as ClaimCheck);
      }
      expect(splitClaims(prose, claims)).toEqual(refSplitClaims(prose, claims));
    }
  });
});

describe("Wave 56A: pages/chief-usage/shape.ts", () => {
  const plot: Plot = { width: 640, height: 220, left: 40, right: 12, top: 10, bottom: 24 };

  function refLinePath(values: (number | null)[], max: number, p: Plot): string {
    let path = "";
    let drawing = false;
    values.forEach((value, index) => {
      if (value === null || !Number.isFinite(value)) {
        drawing = false;
        return;
      }
      const x = slotCenter(index, values.length, p).toFixed(1);
      const y = scaleY(value, max, p).toFixed(1);
      path += `${drawing ? "L" : "M"}${x},${y}`;
      drawing = true;
    });
    return path;
  }

  function refBandPath(low: (number | null)[], high: (number | null)[], max: number, p: Plot): string {
    const runs: number[][] = [];
    let run: number[] = [];
    low.forEach((value, index) => {
      if (value === null || high[index] === null || high[index] === undefined) {
        if (run.length) runs.push(run);
        run = [];
      } else run.push(index);
    });
    if (run.length) runs.push(run);
    const count = low.length;
    return runs
      .map((indices) => {
        const top = indices.map((index) => {
          const x = slotCenter(index, count, p).toFixed(1);
          return `${x},${scaleY(high[index]!, max, p).toFixed(1)}`;
        });
        const bottom = [...indices].reverse().map((index) => {
          const x = slotCenter(index, count, p).toFixed(1);
          return `${x},${scaleY(low[index]!, max, p).toFixed(1)}`;
        });
        return `M${top.join("L")}L${bottom.join("L")}Z`;
      })
      .join("");
  }

  function refAxisLabelIndexes(count: number, room: number): number[] {
    if (count <= 0) return [];
    const step = Math.max(1, Math.ceil(count / Math.max(1, room)));
    const indexes: number[] = [];
    for (let index = count - 1; index >= 0; index -= step) indexes.unshift(index);
    return indexes;
  }

  test("linePath, bandPath, stackedBars, niceMax, and axisLabelIndexes match reference bit-for-bit", () => {
    const rand = mulberry32(5602);
    for (let trial = 0; trial < 20; trial += 1) {
      const len = trial === 0 ? 0 : 1 + Math.floor(rand() * 45);
      const low: (number | null)[] = [];
      const high: (number | null)[] = [];
      for (let i = 0; i < len; i += 1) {
        if (rand() < 0.2) {
          low.push(null);
          high.push(rand() < 0.5 ? null : 100);
        } else {
          const l = (rand() - 0.05) * 1000;
          const h = l + rand() * 500;
          low.push(l);
          high.push(h);
        }
      }
      expect(linePath(low, 1500, plot)).toBe(refLinePath(low, 1500, plot));
      expect(bandPath(low, high, 1500, plot)).toBe(refBandPath(low, high, 1500, plot));
    }
    // Tie values like .15 / .25 / negative values / NaN
    expect(linePath([0, 1.15, 1.25, Number.NaN, -5, 123.45], 200, plot)).toBe(
      refLinePath([0, 1.15, 1.25, Number.NaN, -5, 123.45], 200, plot),
    );

    for (const v of [-10, 0, 0.003, 0.5, 1, 1.01, 2, 2.5, 5, 5.1, 10, 1234, 99999]) {
      const power = v > 0 ? 10 ** Math.floor(Math.log10(v)) : 1;
      const expected = v <= 0 ? 1 : ([1, 2, 5, 10].find((s) => s * power >= v) ?? 10) * power;
      expect(niceMax(v)).toBe(expected);
    }

    for (const count of [0, 1, 2, 7, 10, 30, 90, 365]) {
      for (const room of [0, 1, 2, 5, 12, 50, 400]) {
        expect(axisLabelIndexes(count, room)).toEqual(refAxisLabelIndexes(count, room));
      }
    }

    const samplePoints: UsagePoint[] = [
      { t: 0, input: 100, cache_read: 0, cache_write: 50, output: 25, cost: 1, turns: 1 } as unknown as UsagePoint,
      { t: 1, input: 0, cache_read: 0, cache_write: 0, output: 0, cost: 0, turns: 0 } as unknown as UsagePoint,
      { t: 2, input: 500, cache_read: 1000, cache_write: 300, output: 200, cost: 2, turns: 3 } as unknown as UsagePoint,
    ];
    const bars = stackedBars(samplePoints, plot, 2000);
    expect(bars.length).toBe(3);
    expect(bars[0]!.segments.map((s) => s.kind)).toEqual(["input", "cache_write", "output"]);
    expect(bars[0]!.total).toBe(175);
    expect(bars[1]!.segments).toEqual([]);
    expect(bars[2]!.segments.map((s) => s.kind)).toEqual(["input", "cache_read", "cache_write", "output"]);
    expect(bars[2]!.total).toBe(2000);
  });

  test("Intl formatters produce consistent results across languages and time zones", () => {
    expect(formatUSD(0.0042, "en-US")).toBe("$0.0042");
    expect(formatUSD(41.2, "en-US")).toBe("$41.20");
    expect(formatUSD(1234, "en-US")).toBe("$1,234");
    expect(formatTokens(1_200_000, "en-US")).toBe("1.2M");
    expect(formatCount(12345, "en-US")).toBe("12,345");
    expect(formatPercent(null, "en-US")).toBe("–");
    expect(formatPercent(0.934, "en-US")).toBe("93.4%");
    expect(formatMs(undefined, "en-US")).toBe("–");
    expect(formatMs(850, "en-US")).toBe("850ms");
    expect(formatMs(6100, "en-US")).toBe("6.1s");
    expect(formatMs(12_400, "en-US")).toBe("12s");
    expect(formatMs(60_000, "en-US")).toBe("1m");
    expect(formatMs(65_000, "en-US")).toBe("1m 5s");
    const ts = Date.UTC(2026, 9, 19, 14, 5);
    expect(bucketLabel(ts, "day", "en-US", "UTC")).toBe("Oct 19");
    expect(bucketLabel(ts, "month", "en-US", "UTC")).toContain("Oct");
    expect(bucketTitle(ts, "month", "en-US", "UTC")).toBe("October 2026");
    expect(formatWhen(ts, "en-US", "UTC")).toContain("Oct 19");
    // Repeat calls hit cached bundles across second locale
    expect(formatUSD(41.2, "de-DE")).toContain("41,20");
    expect(bucketLabel(ts, "hour", "en-US")).toBeTruthy();
  });
});

describe("Wave 56A: conversation/lineCut.ts", () => {
  function refCutBetween(spans: readonly Span[], limit: number): number {
    let cut = limit;
    for (let moved = true; moved;) {
      moved = false;
      for (const span of spans) {
        if (span.top < cut && span.bottom > cut) {
          cut = Math.max(0, span.top);
          moved = cut > 0;
        }
      }
    }
    return cut;
  }

  test("cutBetween matches fixed-point reference across 100 seeded random and adversarial span sets", () => {
    const rand = mulberry32(5603);
    for (let trial = 0; trial < 100; trial += 1) {
      const n = Math.floor(rand() * 40);
      const spans: Span[] = [];
      for (let i = 0; i < n; i += 1) {
        const top = Math.floor((rand() - 0.1) * 300);
        const bottom = top + 1 + Math.floor(rand() * 60);
        spans.push({ top, bottom });
      }
      const limit = trial < 5 ? -5 + trial : Math.floor(rand() * 300);
      expect(cutBetween(spans, limit)).toBe(refCutBetween(spans, limit));
      expect(cutBetween([...spans].reverse(), limit)).toBe(refCutBetween(spans, limit));
    }

    // Long staircase cascade
    const cascade = Array.from({ length: 120 }, (_, i) => ({ top: 10 + i * 3, bottom: 15 + i * 3 }));
    expect(cutBetween(cascade, 368)).toBe(10);
    expect(cutBetween([...cascade].reverse(), 368)).toBe(10);
  });
});

describe("Wave 56A: pages/markdown/comments.ts", () => {
  function refTopIndexForLine(map: QuoteSourceMap, line: number): number | null {
    if (line < 1 || map.blocks.length === 0) return null;
    let offset = 0;
    for (let current = 1; current < line; current++) {
      const next = map.text.indexOf("\n", offset);
      if (next < 0) {
        offset = map.text.length;
        break;
      }
      offset = next + 1;
    }
    let index = 0;
    let found: number | null = null;
    for (const block of map.blocks) {
      if (block.nodes.length && block.start <= offset) found = index;
      if (block.start > offset) break;
      index += block.nodes.length;
    }
    return found ?? 0;
  }

  test("parseComments validates entries and topIndexForLine matches linear scan across edge cases", () => {
    expect(parseComments(null)).toEqual([]);
    expect(parseComments({ v: 2, comments: [] })).toEqual([]);
    expect(
      parseComments({
        v: 1,
        comments: [
          { id: "c1", startLine: 1, endLine: 2, quoted: "q", comment: "ok" },
          { id: "bad1", startLine: 0, endLine: 1, quoted: "q", comment: "bad" },
          { id: "bad2", startLine: 1.5, endLine: 2, quoted: "q", comment: "bad" },
          null,
        ],
      }),
    ).toEqual([{ id: "c1", startLine: 1, endLine: 2, quoted: "q", comment: "ok" }]);

    const lines = Array.from({ length: 120 }, (_, i) => `Sample paragraph ${i + 1}`);
    const text = lines.join("\n");
    const blocks: { start: number; end: number; nodes: unknown[] }[] = [];
    let off = 0;
    for (let i = 0; i < lines.length; i += 1) {
      const end = off + lines[i]!.length;
      if (i % 5 === 0) blocks.push({ start: off, end, nodes: [] });
      else if (i % 7 === 0) blocks.push({ start: off, end, nodes: [{}, {}] });
      else blocks.push({ start: off, end, nodes: [{}] });
      off = end + 1;
    }
    const map: QuoteSourceMap = { text, blocks };
    for (const line of [0, 1, 5, 10, 50, 12, 119, 120, 121, 500, 2, 77]) {
      expect(topIndexForLine(map, line)).toBe(refTopIndexForLine(map, line));
    }

    // Equal-start blocks and non-monotonic fallback
    const tieMap: QuoteSourceMap = {
      text: "aaa\nbbb\nccc",
      blocks: [
        { start: 0, end: 3, nodes: [{}] },
        { start: 0, end: 3, nodes: [{}] },
        { start: 4, end: 7, nodes: [{}, {}] },
      ],
    };
    expect(topIndexForLine(tieMap, 1)).toBe(refTopIndexForLine(tieMap, 1));
    expect(topIndexForLine(tieMap, 2)).toBe(refTopIndexForLine(tieMap, 2));

    const unsortedMap: QuoteSourceMap = {
      text: "aaa\nbbb\nccc",
      blocks: [
        { start: 4, end: 7, nodes: [{}] },
        { start: 0, end: 3, nodes: [{}] },
      ],
    };
    expect(topIndexForLine(unsortedMap, 1)).toBe(refTopIndexForLine(unsortedMap, 1));
    expect(topIndexForLine(unsortedMap, 2)).toBe(refTopIndexForLine(unsortedMap, 2));
  });
});

describe("Wave 56A: agent-session/acpmux/pickerProfiles.ts", () => {
  test("familyProfiles and catalogProfiles match semantics including folder/endpoint/pickable/probeFailed", () => {
    const catalog = [
      { id: "sample-a", name: "Sample A", family: "fam-a" },
      { id: "sample-a-work", name: "sample-a-work", family: "fam-a" },
      { id: "sample-a-hidden", name: "Hidden", family: "fam-a", pickable: false },
      { id: "sample-a-folder", name: "Folder", family: "fam-a", folder: "/demo-repo" },
      { id: "sample-a-unavail", name: "Offline", family: "fam-a", unavailable: "missing" },
      { id: "sample-a-probe", name: "Probed", family: "fam-a", unavailable: "timed out", probeFailed: true },
      { id: "sample-ep", name: "Endpoint First", family: "fam-b", endpoint: "https://example.invalid" },
      { id: "sample-ep", name: "Duplicate After Endpoint", family: "fam-b" },
      { id: "sample-b", name: "Sample B", family: "fam-b" },
    ] as unknown as Parameters<typeof familyProfiles>[0];

    const expectedFamA = [
      { id: "sample-a", name: "Sample A" },
      { id: "sample-a-work", name: "sample-a-work" },
      { id: "sample-a-unavail", name: "Offline", unavailable: "missing" },
      { id: "sample-a-probe", name: "Probed" },
    ];
    expect(familyProfiles(catalog, "sample-a")).toEqual(expectedFamA);
    expect(familyProfiles(catalog, "sample-a-hidden")).toEqual(expectedFamA);
    expect(familyProfiles(catalog, "sample-ep")).toEqual([]);
    expect(familyProfiles(catalog, "unknown")).toEqual([]);
    expect(familyProfiles(catalog, null)).toEqual([]);

    const map = catalogProfiles(catalog, [
      { acpmuxHarness: "sample-a" },
      { acpmuxHarness: "sample-a-work" },
      { acpmuxHarness: "sample-ep" },
      { acpmuxHarness: "missing" },
      { acpmuxHarness: null },
    ]);
    expect(map["sample-a"]).toEqual(expectedFamA);
    expect(map["sample-a-work"]).toEqual(expectedFamA);
    expect(map["sample-a"]).not.toBe(map["sample-a-work"]);
    expect(map["sample-ep"]).toEqual([]);
    expect(map["missing"]).toEqual([]);
  });
});

describe("Wave 56A: agent-session/acpmux/paneFailureLine.ts", () => {
  function refFrames(stack: string | undefined, limit: number): string[] {
    const out: string[] = [];
    for (const raw of (stack ?? "").split("\n")) {
      const line = raw.trim();
      const v8 = /^at (?:(.+?) \()?(.+?)\)?$/.exec(line);
      const jsc = v8 ? undefined : /^([^\s@]*)@(.+:\d+:\d+)$/.exec(line);
      const match = v8 ?? jsc;
      if (!match) continue;
      const where = match[2]!.replace(/^.*\//, "");
      out.push(match[1] ? `${match[1]}@${where}` : where);
      if (out.length === limit) break;
    }
    return out;
  }
  function refPaneFailureLine(error: unknown, componentStack?: string): string {
    const words = error instanceof Error ? error.message : String(error);
    const components = refFrames(componentStack, 16);
    const stack = error instanceof Error ? refFrames(error.stack, 12) : [];
    return [
      `agent pane render failed: ${words || "no message"}`,
      ...(components.length ? [`in: ${components.join(" < ")}`] : []),
      ...(stack.length ? [`stack: ${stack.join(", ")}`] : []),
    ].join(" | ");
  }

  test("matches reference parser across V8, JSC, malformed frames, Unicode whitespace, and frame limits", () => {
    const stacks = [
      "",
      "Error: boom\n    at render (https://example.invalid/assets/pane.js:12:34)\n    at https://example.invalid/main.js:1:2",
      "fnA@https://example.invalid/a/b/pane.js:10:20\n@https://example.invalid/anon.js:3:4\nbad line@no-digits\nwith space@https://example.invalid/x.js:1:2",
      "  at foo (a (b)/file.js:1:2)\n  at (file.js:1:2)\n  at )\n  at fn ()\n\u00a0at spaced (file.js:5:6)\u00a0",
      Array.from({ length: 25 }, (_, i) => `    at Frame${i} (https://example.invalid/chunk-${i}.js:${i + 1}:7)`).join(
        "\n",
      ),
      Array.from({ length: 25 }, (_, i) => `step${i}@https://example.invalid/jsc-${i}.js:${i + 1}:9`).join("\n"),
    ];
    for (const s of stacks) {
      const err = new Error("render boom");
      err.stack = s;
      expect(paneFailureLine(err, s)).toBe(refPaneFailureLine(err, s));
    }
    const emptyMsgErr = new Error("");
    emptyMsgErr.stack = stacks[1];
    expect(paneFailureLine(emptyMsgErr)).toBe(refPaneFailureLine(emptyMsgErr));
    expect(paneFailureLine("plain string failure", stacks[2])).toBe(
      refPaneFailureLine("plain string failure", stacks[2]),
    );
  });
});
