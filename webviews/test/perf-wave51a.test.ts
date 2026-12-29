import { describe, expect, test } from "bun:test";
import {
  PASS_MARK,
  PlacedHeightIndex,
  placedIndexStats,
  type GapBetween,
} from "../src/agent-session/acpmux/placedHeightIndex";
import {
  IDLE_GAP_MS,
  clockLabel,
  continueSeq,
  replayTimeline,
  seqAt,
  toolMark,
  type ReplayMark,
  type ReplayTimeline,
} from "../src/agent-session/acpmux/replay/timeline";
import { turnReplies, undrawnReplies } from "../src/agent-session/acpmux/conversation/repliesDrawn";
import {
  ARRIVAL_TAIL,
  PROMPT_LANDED_TAIL,
  TokenRows,
  arrivedAtTail,
  broughtSentPrompt,
  newestPromptIndex,
  noReplyCame,
  promptLanded,
  rememberSentPromptId,
} from "../src/agent-session/acpmux/transcript/arrivals";
import { childAsks } from "../src/agent-session/acpmux/subagents/childAsks";
import { TICK_OVERSCAN, tickOverscan, tickRanges } from "../src/agent-session/acpmux/threadMinimap/tickWindow";
import {
  TURN_PREVIEW_CHARS,
  TURN_PREVIEW_RETRY_MS,
  TurnPreviews,
  replyFromPage,
} from "../src/agent-session/acpmux/direct/turnPreviews";
import { outputsSection, type OutputsInput } from "../src/agent-session/acpmux/session-info/native/outputs";
import { NativeInfoActions, type NativeInfoSection } from "../src/agent-session/acpmux/session-info/native/model";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { isLineRow } from "../src/agent-session/acpmux/model";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import { OUTPUTS_SHOWN } from "../src/agent-session/acpmux/session-info/outputsSectionModel";
import { producedLabel } from "../src/agent-session/acpmux/session-info/producedLinks";
import { safeExternalUrl } from "../src/agent-session/acpmux/session-info/native/links";

// ---------------------------------------------------------------------------
// 1. placedHeightIndex.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
function refPlaceRows(
  heights: readonly number[],
  marks: readonly number[] | undefined,
  gaps: readonly number[] | undefined,
  between: GapBetween | undefined,
) {
  const norm = heights.map((h) => (Number.isFinite(h) && h >= 0 ? h : 0));
  const tops: number[] = [];
  const rowGaps: number[] = [];
  let top = 0;
  let drawn = false;
  let lastMark = 0;
  for (let i = 0; i < norm.length; i += 1) {
    const h = norm[i]!;
    const m = marks ? marks[i]! : 0;
    let g = 0;
    if (h > 0 && m !== PASS_MARK) {
      if (drawn) g = between ? between(lastMark, m) : (gaps?.[i] ?? 0);
      top += g;
      drawn = true;
      lastMark = m;
    }
    rowGaps.push(g);
    tops.push(top);
    top += h;
  }
  return { norm, tops, rowGaps, total: top };
}

describe("wave51a: placedHeightIndex", () => {
  test("differential: plain, between-gapped, own-gapped, and PASS_MARK layouts match oracle", () => {
    const between: GapBetween = (prev, next) => (prev === next ? 3 : 7 + prev + next * 2);
    for (const count of [0, 1, 2, 63, 64, 65, 128, 129, 260]) {
      const heights = Array.from({ length: count }, (_, i) =>
        i % 13 === 0 ? 0 : i % 29 === 0 ? Number.NaN : ((i * 19) % 41) + 0.5,
      );
      const marks = Array.from({ length: count }, (_, i) => (i % 11 === 0 ? PASS_MARK : (i * 5) % 7));
      const ownGaps = Array.from({ length: count }, (_, i) => (i % 5) * 2.5);

      // Plain heights
      const plainIdx = PlacedHeightIndex.fromHeights(heights);
      const plainRef = refPlaceRows(heights, undefined, undefined, undefined);
      expect([...plainIdx.materializeHeights()]).toEqual(plainRef.norm);
      expect([...plainIdx.materializeTops()]).toEqual(plainRef.tops);
      expect(plainIdx.totalHeight).toBeCloseTo(plainRef.total, 6);

      // Between-gapped with PASS_MARK
      const gapIdx = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
      const gapRef = refPlaceRows(heights, marks, undefined, between);
      expect([...gapIdx.materializeHeights()]).toEqual(gapRef.norm);
      const matTops = [...gapIdx.materializeTops()];
      expect(matTops).toEqual(gapRef.tops);
      expect(gapIdx.totalHeight).toBeCloseTo(gapRef.total, 6);
      for (let i = 0; i < count; i += 1) {
        expect(gapIdx.topAt(i)).toBeCloseTo(gapRef.tops[i]!, 6);
        expect(gapIdx.gapAt(i)).toBeCloseTo(gapRef.rowGaps[i]!, 6);
      }

      // Own-gapped
      const ownIdx = PlacedHeightIndex.fromRows(heights, undefined, ownGaps);
      const ownRef = refPlaceRows(heights, undefined, ownGaps, undefined);
      expect([...ownIdx.materializeTops()]).toEqual(ownRef.tops);
      for (let i = 0; i < count; i += 1) {
        expect(ownIdx.topAt(i)).toBeCloseTo(ownRef.tops[i]!, 6);
        expect(ownIdx.gapAt(i)).toBeCloseTo(ownRef.rowGaps[i]!, 6);
      }
    }
  });

  test("upperBoundTop matches oracle across leaf boundaries, duplicates, and NaN", () => {
    const between: GapBetween = (prev, next) => (prev === next ? 0 : 10);
    const heights = Array.from({ length: 300 }, (_, i) => (i % 6 === 0 ? 0 : (i % 7) + 0.1));
    const marks = Array.from({ length: 300 }, (_, i) => (i % 17 === 0 ? PASS_MARK : i % 4));
    const idx = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    const tops = Array.from({ length: heights.length }, (_, i) => idx.topAt(i));
    const probeTargets = [
      -5,
      0,
      0.0001,
      idx.totalHeight - 1e-6,
      idx.totalHeight,
      idx.totalHeight + 10,
      Number.NaN,
      ...tops.filter((_, i) => i % 15 === 0 || i === 63 || i === 64 || i === 127 || i === 128),
      ...tops.filter((_, i) => i === 63 || i === 64 || i === 127 || i === 128).map((t) => t - 1e-12),
      ...tops.filter((_, i) => i === 63 || i === 64 || i === 127 || i === 128).map((t) => t + 1e-12),
    ];
    for (const target of probeTargets) {
      let expected = 0;
      while (expected < tops.length && !(tops[expected]! > target)) expected += 1;
      expect(idx.upperBoundTop(target)).toBe(expected);
    }
    expect(PlacedHeightIndex.empty().upperBoundTop(0)).toBe(0);
  });

  test("scan visits subranges, stops early on false, and preserves prefixWalks contract", () => {
    const between: GapBetween = (a, b) => a + b + 1;
    const heights = Array.from({ length: 200 }, (_, i) => (i % 4 === 0 ? 0 : 10 + (i % 9)));
    const marks = Array.from({ length: 200 }, (_, i) => i % 5);
    const idx = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    const tops = [...idx.materializeTops()];
    const visited: Array<[number, number, number]> = [];
    idx.scan(50, 140, (index, top, height) => {
      visited.push([index, top, height]);
      if (index === 130) return false;
    });
    expect(visited.length).toBe(81);
    for (const [index, top, height] of visited) {
      expect(top).toBeCloseTo(tops[index]!, 6);
      expect(height).toBe(heights[index]!);
    }
    const beforeWalks = placedIndexStats.prefixWalks;
    for (let i = 130; i < 190; i += 1) {
      idx.topAt(i);
      idx.gapAt(i);
    }
    expect(placedIndexStats.prefixWalks - beforeWalks).toBeLessThanOrEqual(2);
  });

  test("splice preserves prefix leaves and handles boundary cuts across all gap modes", () => {
    const ownGaps = Array.from({ length: 150 }, (_, i) => (i % 4) + 1);
    const heights = Array.from({ length: 150 }, (_, i) => 5 + (i % 11));
    const base = PlacedHeightIndex.fromRows(heights, undefined, ownGaps);
    const spliced = base.splice(70, [0, 12, 8], undefined, [9, 4, 2]);
    const expected = refPlaceRows(
      [...heights.slice(0, 70), 0, 12, 8],
      undefined,
      [...ownGaps.slice(0, 70), 9, 4, 2],
      undefined,
    );
    expect([...spliced.materializeHeights()]).toEqual(expected.norm);
    expect([...spliced.materializeTops()]).toEqual(expected.tops);
    expect(base.count).toBe(150);
  });
});

// ---------------------------------------------------------------------------
// 2. replay/timeline.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
function refReplayTimeline(events: readonly EventRecord[]): ReplayTimeline {
  const steps: ReplayTimeline["steps"] = [];
  const tools: ReplayMark[] = [];
  const turnEnds: ReplayTimeline["turnEnds"] = [];
  let time = 0;
  let previous: number | undefined;
  for (const event of [...events].sort((a, b) => a.seq - b.seq)) {
    const at = Number.isFinite(event.at) ? event.at : (previous ?? 0);
    if (previous !== undefined) time += Math.min(Math.max(at - previous, 0), IDLE_GAP_MS);
    previous = at;
    steps.push({ seq: event.seq, time });
    const update = event.dir === "in" && event.msg?.method === "session/update" ? event.msg.params?.update : undefined;
    if (update?.sessionUpdate === "tool_call")
      tools.push({ seq: event.seq, time, label: String(update.title ?? update.kind ?? "") });
    if (event.dir === "mux" && event.kind === "turn_result") turnEnds.push({ seq: event.seq, time });
  }
  return { steps, duration: time, tools, turnEnds };
}

describe("wave51a: replay/timeline", () => {
  test("differential: sorted, unsorted, duplicate timestamps, idle gaps, and NaN timestamps", () => {
    const baseEvents: EventRecord[] = [
      { seq: 1, at: 1000, dir: "mux", kind: "turn_started", msg: {} },
      {
        seq: 2,
        at: 1200,
        dir: "in",
        kind: "tool_call",
        msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call", title: "Read" } } },
      },
      { seq: 3, at: Number.NaN, dir: "in", kind: "agent_message_chunk", msg: {} },
      {
        seq: 4,
        at: 20_000,
        dir: "in",
        kind: "tool_call",
        msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call", kind: "edit" } } },
      },
      {
        seq: 5,
        at: 20_000,
        dir: "in",
        kind: "tool_call",
        msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call", title: "Run" } } },
      },
      { seq: 6, at: 19_500, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
      {
        seq: 7,
        at: 25_000,
        dir: "in",
        kind: "tool_call",
        msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call" } } },
      },
      { seq: 8, at: 26_000, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
    ] as EventRecord[];

    const shuffled = [
      baseEvents[5]!,
      baseEvents[2]!,
      baseEvents[7]!,
      baseEvents[0]!,
      baseEvents[4]!,
      baseEvents[1]!,
      baseEvents[6]!,
      baseEvents[3]!,
    ];

    for (const input of [[], baseEvents, shuffled]) {
      const actual = replayTimeline(input);
      const expected = refReplayTimeline(input);
      expect(actual).toEqual(expected);

      const probeTimes = [
        -100,
        0,
        199,
        200,
        201,
        949,
        950,
        951,
        2199,
        2200,
        2201,
        2950,
        2951,
        4199,
        4200,
        4950,
        4951,
        5200,
        99999,
        Number.NaN,
      ];
      for (const t of probeTimes) {
        const refNext = expected.tools.find((m) => m.time > t);
        let refPrev: ReplayMark | undefined;
        for (const m of expected.tools) if (m.time < t - 750) refPrev = m;
        let refCont: number | undefined;
        for (const e of expected.turnEnds) if (e.time <= t) refCont = e.seq;
        expect(toolMark(actual, t, "next")).toEqual(refNext);
        expect(toolMark(actual, t, "previous")).toEqual(refPrev);
        expect(continueSeq(actual, t)).toBe(refCont);
      }
      expect(seqAt(actual, actual.duration)).toBe(expected.steps.at(-1)?.seq ?? 0);
    }
  });

  test("clockLabel matches reference formatting including edge values", () => {
    for (const ms of [-5000, 0, 999, 1000, 9999, 10_000, 59_999, 60_000, 61_000, 605_000, 3_661_000, Number.NaN]) {
      const seconds = Math.floor(Math.max(ms, 0) / 1000);
      const ref = `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
      expect(clockLabel(ms)).toBe(ref);
    }
  });
});

// ---------------------------------------------------------------------------
// 3. conversation/repliesDrawn.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
describe("wave51a: conversation/repliesDrawn", () => {
  test("single-segment, multi-segment, Unicode whitespace, subagent skip, and segment revisit", () => {
    const events: EventRecord[] = [
      // Turn 1: single segment, normal end_turn
      { seq: 1, at: 1, dir: "mux", kind: "turn_started", msg: { turnId: "t1" } },
      {
        seq: 2,
        at: 2,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          params: { _meta: { acpmux: { segment: "s1" } }, update: { messageId: "m1", content: { text: "Hello " } } },
        },
      },
      {
        seq: 3,
        at: 3,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          params: { _meta: { acpmux: { segment: "s1" } }, update: { messageId: "m1", content: { text: "world" } } },
        },
      },
      { seq: 4, at: 4, dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn" } },
      // Turn 2: pre-tool note + subagent tool (ignored) + real tool + post-tool reply + unicode-blank trailing seg
      { seq: 10, at: 10, dir: "mux", kind: "turn_started", msg: { turnId: "t2" } },
      {
        seq: 11,
        at: 11,
        dir: "in",
        kind: "agent_message_chunk",
        msg: { params: { _meta: { acpmux: { segment: "pre" } }, update: { content: { text: "Before tool" } } } },
      },
      { seq: 12, at: 12, dir: "in", kind: "tool_call", msg: { params: { update: { sessionUpdate: "tool_call" } } } },
      {
        seq: 13,
        at: 13,
        dir: "in",
        kind: "agent_message_chunk",
        msg: { params: { _meta: { acpmux: { segment: "post1" } }, update: { content: { text: "Final answer" } } } },
      },
      {
        seq: 14,
        at: 14,
        dir: "in",
        kind: "tool_call",
        msg: { params: { _meta: { acpmux: { subagent: true } }, update: { sessionUpdate: "tool_call" } } },
      },
      {
        seq: 15,
        at: 15,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          params: { _meta: { acpmux: { segment: "blank" } }, update: { content: { text: " \t\n\u00a0\u3000" } } },
        },
      },
      {
        seq: 16,
        at: 16,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          params: {
            _meta: { acpmux: { subagent: true, segment: "sub" } },
            update: { content: { text: "subagent text" } },
          },
        },
      },
      { seq: 17, at: 17, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
      // Turn 3: non-completed turn ignored
      { seq: 20, at: 20, dir: "mux", kind: "turn_started", msg: { turnId: "t3" } },
      {
        seq: 21,
        at: 21,
        dir: "in",
        kind: "agent_message_chunk",
        msg: { params: { _meta: { acpmux: { segment: "aborted" } }, update: { content: { text: "partial" } } } },
      },
      { seq: 22, at: 22, dir: "mux", kind: "turn_result", msg: { status: "cancelled" } },
      // Turn 4: non-ASCII CJK text in final segment
      { seq: 30, at: 30, dir: "mux", kind: "turn_started", msg: { turnId: "t4" } },
      {
        seq: 31,
        at: 31,
        dir: "in",
        kind: "agent_message_chunk",
        msg: { params: { _meta: { acpmux: { segment: "cjk" } }, update: { content: { text: "完成" } } } },
      },
      { seq: 32, at: 32, dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn" } },
    ] as EventRecord[];

    const replies = turnReplies(events);
    expect(replies.map((r) => [r.turnId, r.segment, r.text, r.fromSeq, r.toSeq])).toEqual([
      ["t1", "s1", "Hello world", 2, 3],
      ["t2", "post1", "Final answer", 13, 13],
      ["t4", "cjk", "完成", 31, 31],
    ]);

    expect(undrawnReplies([], [])).toEqual([]);
    expect(undrawnReplies(replies, [])).toEqual(replies);
    const drawn: AcpmuxRow[] = [
      { id: "assistant-s1", kind: "assistant", text: "Hello " } as AcpmuxRow,
      { id: "assistant-s1", kind: "assistant", text: "world  " } as AcpmuxRow,
      { id: "assistant-other-id", kind: "assistant", text: "  Final answer\n" } as AcpmuxRow,
      { id: "assistant-cjk", kind: "assistant", foldedReply: true, text: "完成" } as AcpmuxRow,
    ];
    expect(undrawnReplies(replies, drawn).map((r) => r.turnId)).toEqual(["t4"]);
  });
});

// ---------------------------------------------------------------------------
// 4. transcript/arrivals.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
function refNoReplyCame(before: readonly AcpmuxRow[], after: readonly AcpmuxRow[]): boolean {
  const first = Math.max(0, before.length - ARRIVAL_TAIL);
  const known = new Set<string>();
  for (let i = first; i < before.length; i += 1) known.add(before[i]!.id);
  for (let i = first; i < after.length; i += 1) {
    const row = after[i]!;
    if (!known.has(row.id) && row.kind === "assistant") return false;
  }
  return true;
}

function refBroughtSentPrompt(before: readonly AcpmuxRow[], after: readonly AcpmuxRow[]): boolean {
  const promptRow = (row: AcpmuxRow | undefined): row is AcpmuxRow => row?.kind === "user" && !isLineRow(row);
  if (after.length === before.length) {
    const first = Math.max(0, before.length - ARRIVAL_TAIL);
    for (let i = first; i < after.length; i += 1) {
      const was = before[i];
      const row = after[i];
      if (!promptRow(was) || !promptRow(row)) continue;
      const opt =
        was.id.startsWith("local-") ||
        was.pending === true ||
        was.delivery?.state === "sending" ||
        was.delivery?.state === "delivered";
      const settled = row.pending !== true && row.delivery?.state !== "sending" && row.delivery?.state !== "delivered";
      if (opt && settled && (was.id !== row.id || was.version !== row.version)) return true;
    }
    return false;
  }
  if (after.length < before.length) return false;
  const seen = new Set<number>();
  for (
    let i = Math.max(0, before.length - ARRIVAL_TAIL);
    i < Math.min(after.length, before.length + ARRIVAL_TAIL);
    i += 1
  )
    seen.add(i);
  for (let i = Math.max(0, after.length - ARRIVAL_TAIL); i < after.length; i += 1) seen.add(i);
  for (const i of seen) {
    const row = after[i]!;
    if (row.kind === "user" && !isLineRow(row) && row.id !== before[i]?.id) return true;
  }
  return false;
}

describe("wave51a: transcript/arrivals", () => {
  test("differential: promptLanded, noReplyCame, broughtSentPrompt, arrivedAtTail, TokenRows", () => {
    const makeRow = (id: string, kind: AcpmuxRow["kind"], extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
      ({ id, version: 1, kind, ...extra }) as AcpmuxRow;

    const base = Array.from({ length: 80 }, (_, i) =>
      makeRow(`r-${i}`, i % 7 === 0 ? "user" : i % 3 === 0 ? "assistant" : "activity"),
    );
    expect(promptLanded(base, "")).toBe(false);
    expect(promptLanded(base, "r-0")).toBe(false); // older than PROMPT_LANDED_TAIL (64)
    expect(promptLanded(base, "r-77")).toBe(true);
    const withLocal = [...base, makeRow("local-p42", "user")];
    expect(promptLanded(withLocal, "p42")).toBe(true);
    expect(promptLanded(withLocal, "p43")).toBe(false);
    expect(PROMPT_LANDED_TAIL).toBe(64);

    // Test burst append spanning > ARRIVAL_TAIL (two disjoint windows)
    const burst = [...base, ...Array.from({ length: 20 }, (_, i) => makeRow(`b-${i}`, i === 18 ? "user" : "activity"))];
    const withAssistant = [...base, makeRow("a-new", "assistant")];
    const shrunk = base.slice(0, 70);
    const handoff = base.map((r, i) => (i === 77 ? makeRow("r-77", "user", { version: 2 }) : r));
    const beforeOpt = base.map((r, i) => (i === 77 ? makeRow("local-77", "user", { pending: true, version: 1 }) : r));
    for (const [b, a] of [
      [base, base],
      [base, burst],
      [base, withAssistant],
      [base, shrunk],
      [beforeOpt, handoff],
      [[], [makeRow("u0", "user")]],
      [[makeRow("a0", "assistant")], [makeRow("a0", "assistant"), makeRow("a1", "assistant")]],
    ] as const) {
      expect(noReplyCame(b, a)).toBe(refNoReplyCame(b, a));
      expect(broughtSentPrompt(b, a)).toBe(refBroughtSentPrompt(b, a));
    }

    expect(arrivedAtTail(base, base)).toBe(false);
    expect(newestPromptIndex(base)).toBe(77);
    const tokens = new TokenRows(base);
    const streamed = base.map((r, i) => (i === 78 ? { ...r, version: 2 } : r));
    tokens.draw(streamed);
    expect(tokens.get(streamed)).toBe(true);
    const ids = new Set<string>();
    for (let i = 0; i < 40; i += 1) rememberSentPromptId(ids, `p-${i}`);
    expect(ids.size).toBe(32);
  });
});

// ---------------------------------------------------------------------------
// 5. subagents/childAsks.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
describe("wave51a: subagents/childAsks", () => {
  test("direct, grandchild, deep chain, cycle, peer, self-only, and cached sessions reuse", () => {
    const sessions = [
      { sessionId: "root", name: "root" },
      { sessionId: "c1", startedBy: "root", shortName: "child1", harness: "claude" },
      { sessionId: "gc1", startedBy: "c1", displayTitle: "grandchild1" },
      { sessionId: "ggc1", startedBy: "gc1", name: "greatgrand1" },
      { sessionId: "peerChild", startedBy: "root", peer: "remote-box", shortName: "remote" },
      { sessionId: "loopA", startedBy: "loopB" },
      { sessionId: "loopB", startedBy: "loopA" },
      { sessionId: "selfLoop", startedBy: "selfLoop" },
    ];
    const mkAsk = (sessionId: string, at: number) => ({ sessionId, at }) as any;

    expect(childAsks([mkAsk("root", 1)], sessions, "root")).toEqual([]);
    expect(childAsks([], sessions, "root")).toEqual([]);
    expect(childAsks([mkAsk("c1", 1)], sessions, undefined)).toEqual([]);

    const asks = [
      mkAsk("ggc1", 300),
      mkAsk("c1", 100),
      mkAsk("gc1", 200),
      mkAsk("ggc1", 50),
      mkAsk("peerChild", 10),
      mkAsk("loopA", 20),
      mkAsk("selfLoop", 30),
      mkAsk("root", 5),
    ];
    const first = childAsks(asks, sessions, "root");
    const second = childAsks(asks, sessions, "root"); // hits WeakMap cache
    expect(first).toEqual(second);
    expect(first.map((a) => [a.ask.sessionId, a.ask.at, a.name, a.direct, a.harness])).toEqual([
      ["ggc1", 50, "greatgrand1", false, undefined],
      ["c1", 100, "child1", true, "claude"],
      ["gc1", 200, "grandchild1", false, undefined],
      ["ggc1", 300, "greatgrand1", false, undefined],
    ]);
  });
});

// ---------------------------------------------------------------------------
// 6. threadMinimap/tickWindow.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
function refTickRanges(
  count: number,
  listTop: number,
  height: number,
  keep: ReadonlyArray<number | undefined> = [],
  pitch = 14,
): Array<[number, number]> {
  if (count <= 0) return [];
  const top = Math.max(0, Math.min(listTop, count * pitch - Math.max(0, height)));
  const view = Math.max(0, height);
  const overscan = Math.max(TICK_OVERSCAN, Math.ceil(Math.ceil(view / pitch) / 4));
  const step = Math.max(1, Math.ceil(overscan / 2));
  const first = Math.max(0, Math.floor((Math.floor(top / pitch) - overscan) / step) * step);
  const last = Math.min(count, Math.ceil((Math.ceil((top + view) / pitch) + overscan) / step) * step);
  const ranges: Array<[number, number]> = [[first, Math.max(first, last)]];
  for (const index of keep)
    if (index !== undefined && index >= 0 && index < count && (index < first || index >= last))
      ranges.push([index, index + 1]);
  ranges.sort((a, b) => a[0] - b[0]);
  const merged: Array<[number, number]> = [];
  for (const range of ranges) {
    const previous = merged.at(-1);
    if (previous && range[0] <= previous[1]) previous[1] = Math.max(previous[1], range[1]);
    else if (range[1] > range[0]) merged.push([range[0], range[1]]);
  }
  return merged;
}

describe("wave51a: threadMinimap/tickWindow", () => {
  test("differential across counts, scroll offsets, and keep sets (0, 1, 2, 3, 20 items, duplicates, adjacent)", () => {
    expect(tickOverscan(10)).toBe(TICK_OVERSCAN);
    expect(tickOverscan(100)).toBe(25);
    const keepCases: ReadonlyArray<ReadonlyArray<number | undefined>> = [
      [],
      [undefined],
      [0],
      [199],
      [25, 24],
      [199, 0],
      [180, 3, 5],
      [180, 5, 5, 4, 3, undefined, -1, 999],
      [11, 12, 13, 14, 15, 0, 1, 2, 190, 191, 192, 193, 194, 195, 196, 197, 198, 199],
    ];
    for (const count of [0, 1, 10, 200]) {
      for (const listTop of [-50, 0, 140, 1200, 9999]) {
        for (const height of [0, 140, 500]) {
          for (const keep of keepCases) {
            expect(tickRanges(count, listTop, height, keep, 14)).toEqual(
              refTickRanges(count, listTop, height, keep, 14),
            );
          }
        }
      }
    }
  });
});

// ---------------------------------------------------------------------------
// 7. direct/turnPreviews.ts — differential oracle & LRU/backoff tests (zero timers)
// ---------------------------------------------------------------------------
describe("wave51a: direct/turnPreviews", () => {
  test("replyFromPage handles empty, sorted, unsorted, withdrawn steers, and truncation", () => {
    expect(replyFromPage([], 10)).toBe("");
    const noChunk = [{ seq: 11, at: 11, dir: "in", kind: "tool_call", msg: {} }] as EventRecord[];
    expect(replyFromPage(noChunk, 10)).toBe("");

    const chunk = (seq: number, messageId: string, text: string) =>
      ({
        seq,
        at: seq,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: { update: { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } } },
        },
      }) as EventRecord;

    const events: EventRecord[] = [
      chunk(14, "m1", "second"),
      chunk(12, "m1", "first "),
      {
        seq: 13,
        at: 13,
        dir: "mux",
        kind: "user_message",
        msg: { steer: true, promptId: "w1", text: "withdrawn steer" },
      } as EventRecord,
      { seq: 15, at: 15, dir: "mux", kind: "steer_withdrawn", msg: { promptId: "w1" } } as EventRecord,
      chunk(16, "m2", "other message"),
    ];
    expect(replyFromPage(events, 10)).toBe("first second");

    // Truncation at TURN_PREVIEW_CHARS
    const longEvents = Array.from({ length: 20 }, (_, i) => chunk(20 + i, "m1", "a".repeat(60)));
    expect(replyFromPage(longEvents, 10).length).toBe(TURN_PREVIEW_CHARS);
  });

  test("TurnPreviews hot get fast path, LRU eviction, and deterministic backoff without timers", async () => {
    let now = 1_000;
    let calls = 0;
    const cache = new TurnPreviews(
      async (seq) => {
        calls += 1;
        return seq === 99 ? undefined : `v-${seq}`;
      },
      2,
      () => now,
    );
    expect(await cache.load(1)).toBe("v-1");
    expect(await cache.load(2)).toBe("v-2");
    // Repeated hot reads on newest entry keep newest order
    expect(cache.get(2)).toBe("v-2");
    expect(cache.get(2)).toBe("v-2");
    // Promote 1 to newest, then insert 3 -> 2 must be evicted, 1 kept
    expect(cache.get(1)).toBe("v-1");
    expect(await cache.load(3)).toBe("v-3");
    expect(cache.get(2)).toBeUndefined();
    expect(cache.get(1)).toBe("v-1");
    expect(cache.get(3)).toBe("v-3");

    // Deterministic backoff without setTimeout
    const callsBeforeFail = calls;
    expect(await cache.load(99)).toBeUndefined();
    expect(calls).toBe(callsBeforeFail + 1);
    expect(await cache.load(99)).toBeUndefined();
    expect(calls).toBe(callsBeforeFail + 1);
    now += TURN_PREVIEW_RETRY_MS;
    expect(await cache.load(99)).toBeUndefined();
    expect(calls).toBe(callsBeforeFail + 2);
  });
});

// ---------------------------------------------------------------------------
// 8. session-info/native/outputs.ts — differential oracle & edge cases
// ---------------------------------------------------------------------------
function refOutputsSection(
  input: OutputsInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const {
    files,
    links,
    produced = [],
    artifacts,
    documents = [],
    onOpenFile,
    onOpenArtifacts,
    onOpenDocument,
    onOpenUrl,
  } = input;
  if (produced.length + files.length + links.length + artifacts + (onOpenDocument ? documents.length : 0) === 0)
    return undefined;
  const rows: any[] = [];
  for (const link of produced) {
    const other = input.repository?.toLowerCase() !== link.repo.toLowerCase();
    rows.push({
      id: `produced:${link.key}`,
      symbol: "link",
      title: producedLabel(link, (n) => t("sessionInfo.outputs.pullRequest", { n })),
      ...(other ? { detail: link.repo.split("/")[1] } : {}),
      help: link.url,
      action: actions.add(`outputs.openProduced:${link.key}`, () => undefined),
    });
  }
  if (onOpenDocument)
    for (const doc of documents)
      rows.push({
        id: `document:${doc.key}`,
        symbol: doc.artifact.kind === "markdown" ? "doc.text" : "chevron.left.forwardslash.chevron.right",
        title: doc.title ?? t("render.untitled"),
        trailing: t("sessionInfo.outputs.artifact"),
        action: actions.add(`outputs.openDocument:${doc.key}`, () => onOpenDocument(doc.artifact)),
      });
  if (artifacts > 0 && onOpenArtifacts)
    rows.push({
      id: "gallery",
      symbol: "square.grid.2x2",
      title: t("summary.gallery"),
      trailing: String(artifacts),
      action: actions.add("outputs.openGallery", onOpenArtifacts),
    });
  for (const file of files) {
    const cut = file.displayPath.lastIndexOf("/");
    const folder = cut > 0 ? file.displayPath.slice(0, cut) : undefined;
    rows.push({
      id: `file:${file.path}`,
      symbol: file.created ? "doc.badge.plus" : "doc.text",
      title: cut >= 0 ? file.displayPath.slice(cut + 1) : file.displayPath,
      ...(folder ? { detail: folder } : {}),
      ...(file.binary ? {} : { trailing: `+${file.additions} -${file.deletions}` }),
      help: file.path,
      ...(onOpenFile ? { action: actions.add(`outputs.openFile:${file.path}`, () => onOpenFile(file.path)) } : {}),
    });
  }
  for (const link of links)
    rows.push({
      id: `link:${link.url}`,
      symbol: "link",
      title: link.label,
      trailing: t("sessionInfo.outputs.link"),
      help: link.url,
      ...(safeExternalUrl(link.url)
        ? { action: actions.add(`outputs.openLink:${link.url}`, () => onOpenUrl?.(link.url)) }
        : {}),
    });
  const expanded = input.expanded === true;
  const folds = rows.length > OUTPUTS_SHOWN;
  const shown = folds && !expanded ? rows.slice(0, OUTPUTS_SHOWN) : rows;
  return {
    id: "outputs",
    group: "made",
    title: t("rail.outputs"),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows: shown,
    ...(folds && input.onExpandedChange
      ? {
          more: {
            label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: rows.length }),
            action: actions.add("outputs.more", () => input.onExpandedChange!(!expanded)),
          },
        }
      : {}),
  };
}

describe("wave51a: session-info/native/outputs", () => {
  const t: Translate = ((key: string, values?: Record<string, unknown>) =>
    values ? `${key}:${JSON.stringify(values)}` : key) as Translate;

  test("differential: collapsed & expanded outputs match reference across all categories & edge cases", () => {
    expect(
      outputsSection({ files: [], links: [], artifacts: 0, open: true }, new NativeInfoActions(), t),
    ).toBeUndefined();
    // Artifacts > 0 without onOpenArtifacts still returns an empty-rows section
    const noGalleryHandler = outputsSection(
      { files: [], links: [], artifacts: 3, open: true },
      new NativeInfoActions(),
      t,
    );
    expect(noGalleryHandler).toEqual(
      refOutputsSection({ files: [], links: [], artifacts: 3, open: true }, new NativeInfoActions(), t),
    );

    const baseInput: OutputsInput = {
      produced: [
        {
          key: "p1",
          kind: "pull",
          repo: "Manaflow-AI/cmux",
          number: 1,
          url: "https://github.com/manaflow-ai/cmux/pull/1",
        },
        { key: "p2", kind: "issue", repo: "org/sub/extra", number: 2, url: "https://github.com/org/sub/issues/2" },
        { key: "p3", kind: "commit", repo: "noslash", sha: "abcdef12", url: "https://github.com/a/b/commit/abcdef12" },
      ] as any,
      documents: [
        { key: "d1", title: "Plan", artifact: { kind: "markdown" } as any },
        { key: "d2", title: undefined, artifact: { kind: "html" } as any },
      ],
      artifacts: 5,
      files: [
        { path: "/a/b/c.ts", displayPath: "b/c.ts", created: true, binary: false, additions: 10, deletions: 2 } as any,
        { path: "/root.bin", displayPath: "root.bin", created: false, binary: true, additions: 0, deletions: 0 } as any,
        {
          path: "/leading.ts",
          displayPath: "/leading.ts",
          created: false,
          binary: false,
          additions: 1,
          deletions: 0,
        } as any,
      ],
      links: [
        { url: "https://example.com/ok", label: "Example" },
        { url: "javascript:alert(1)", label: "Unsafe" },
      ],
      repository: "manaflow-ai/cmux",
      onOpenFile: () => {},
      onOpenArtifacts: () => {},
      onOpenDocument: () => {},
      onOpenUrl: () => {},
      onExpandedChange: () => {},
      open: true,
    };

    for (const expanded of [false, true]) {
      const input = { ...baseInput, expanded };
      const actual = outputsSection(input, new NativeInfoActions(), t);
      const expected = refOutputsSection(input, new NativeInfoActions(), t);
      expect(actual).toEqual(expected);
    }

    // Collapsed with large file list skips hidden rows and runs 'more' action cleanly
    let toggled: boolean | undefined;
    const largeInput: OutputsInput = {
      files: Array.from({ length: 100 }, (_, i) => ({
        path: `/f${i}.ts`,
        displayPath: `src/f${i}.ts`,
        created: false,
        binary: false,
        additions: i,
        deletions: 0,
      })) as any,
      links: [],
      artifacts: 0,
      onOpenFile: () => {},
      onExpandedChange: (next) => {
        toggled = next;
      },
      open: true,
      expanded: false,
    };
    const actions = new NativeInfoActions();
    const collapsed = outputsSection(largeInput, actions, t)!;
    expect(collapsed.rows.length).toBe(OUTPUTS_SHOWN);
    expect(collapsed.more?.label).toBe(`summary.viewAll:${JSON.stringify({ n: 100 })}`);
    expect(actions.run(collapsed.more!.action)).toBe(true);
    return Promise.resolve().then(() => {
      expect(toggled).toBe(true);
    });
  });
});
