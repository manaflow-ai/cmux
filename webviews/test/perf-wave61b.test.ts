// Unit & differential parity tests for Wave 61B pure-TS hot-path optimizations across 8 modules.
import { describe, expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { emptySnapshot } from "../src/agent-session/acpmux/snapshotCache";
import { streamedOnly, streamedWithToolOutput } from "../src/agent-session/acpmux/streamedOnly";
import { drewStreamingRow, streamingRow } from "../src/agent-session/acpmux/streamingRow";
import { recordReason, sameButRows, sameLink, toolRowOutputGrew } from "../src/agent-session/acpmux/liveToolOutput";
import { applySupersededMessage, mergeIntoHeld } from "../src/agent-session/acpmux/direct/heldRecords";
import { mergeEventRecordsBySort, type EventRecord } from "../src/agent-session/acpmux/direct/records";
import { sameList } from "../src/agent-session/acpmux/transcript/references";
import { noteKeptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { hasTimestamp, showsTimestamp, timestampText } from "../src/agent-session/acpmux/conversation/timestamps";
import { resetIntlCacheForTests } from "../src/ui/intl";
import { shownChrome } from "../src/agent-session/acpmux/shownChrome";
import {
  isCompletedPlumbingTool,
  isPlumbingName,
  showsNothing,
  withAwaitingCall,
} from "../src/agent-session/acpmux/hiddenTools";
import { PrefetchCache } from "../src/protocol/intents/prefetch";

function makeAssistantRow(id: string, text: string, version: number, streaming = true): AcpmuxRow {
  return { id, kind: "assistant", at: 1_700_000_000_000, text, version, streaming };
}

function makeExecActivityRow(id: string, toolId: string, output: string, version: number): AcpmuxRow {
  const item: AcpmuxActivity = {
    kind: "tool",
    text: "Run tests",
    tool: {
      id: toolId,
      title: "Run tests",
      kind: "execute",
      status: "in_progress",
      command: "bun test",
      output,
    },
  };
  return { id, kind: "activity", at: 1_700_000_000_000, version, items: [item] };
}

function makeRecord(seq: number, kind = "agent_message_chunk", payload = seq): EventRecord {
  return { seq, at: 1_700_000_000_000 + seq * 1000, dir: "mux", kind, msg: { payload } };
}

describe("Wave 61B: streamedOnly", () => {
  test("matches streaming assistant text append and rejects non-row diffs or extra own keys", () => {
    const r0 = makeAssistantRow("a1", "hello", 1, true);
    const r1 = makeAssistantRow("a1", "hello world", 2, true);
    const drawn: AcpmuxSnapshot = { ...emptySnapshot(), connection: "attached", rows: [r0] };
    const next: AcpmuxSnapshot = { ...drawn, rows: [r1] };
    drewStreamingRow("a1", "hello");
    try {
      expect(streamedOnly(drawn, next)).toBe(0);
      expect(streamedOnly(drawn, { ...next, connection: "connected" })).toBe(-1);
      // Extra own key even with undefined value must reject (Object.keys parity).
      const extraNext = { ...next, extraField: undefined } as AcpmuxSnapshot;
      expect(streamedOnly(drawn, extraNext)).toBe(-1);
      const extraDrawn = { ...drawn, extraField: undefined } as AcpmuxSnapshot;
      expect(streamedOnly(extraDrawn, next)).toBe(-1);
      expect(streamedOnly(extraDrawn, extraNext)).toBe(0);
    } finally {
      drewStreamingRow(undefined, undefined);
      streamingRow.clear();
    }
  });

  test("streamedWithToolOutput handles combined reply + shell output growth without stale scratch state", () => {
    const reply0 = makeAssistantRow("a1", "working", 1, true);
    const reply1 = makeAssistantRow("a1", "working on it", 2, true);
    const reply2 = makeAssistantRow("a1", "working on it now", 3, true);
    const tool0 = makeExecActivityRow("t1", "call-1", "line 1\n", 1);
    const tool1 = makeExecActivityRow("t1", "call-1", "line 1\nline 2\n", 2);
    const drawn: AcpmuxSnapshot = { ...emptySnapshot(), connection: "attached", rows: [tool0, reply0] };
    const received: AcpmuxSnapshot = { ...drawn, rows: [tool0, reply0] };
    const next1: AcpmuxSnapshot = { ...drawn, rows: [tool1, reply1] };
    const next2: AcpmuxSnapshot = { ...drawn, rows: [tool1, reply2] };
    drewStreamingRow("a1", "working");
    try {
      const both = streamedWithToolOutput(drawn, received, next1);
      expect(both?.at).toBe(1);
      expect(both?.call?.id).toBe("call-1");
      expect(both?.call?.output).toBe("line 1\nline 2\n");
      // Reply-only move after tool moved in previous snapshot.
      const replyOnly = streamedWithToolOutput(drawn, next1, next2);
      expect(replyOnly).toEqual({ at: 1, call: undefined });
      // Non-append reply must return undefined even after previous positive match.
      const replaced = makeAssistantRow("a1", "completely different", 4, true);
      expect(streamedWithToolOutput(drawn, next2, { ...drawn, rows: [tool1, replaced] })).toBeUndefined();
    } finally {
      drewStreamingRow(undefined, undefined);
      streamingRow.clear();
    }
  });
});

describe("Wave 61B: liveToolOutput", () => {
  const ORACLE_WORDS = new Set(["status", "response", "mode", "plan", "titled", "tools"]);
  const ORACLE_RE = /^[a-z][a-z0-9]*(?:[._][a-z0-9]+)+$/;
  const oracleRecordReason = (v: unknown) => typeof v === "string" && (ORACLE_RE.test(v) || ORACLE_WORDS.has(v));

  test("recordReason and sameLink match regex oracle across edge inputs", () => {
    const cases: unknown[] = [
      "",
      "a",
      "status",
      "response",
      "mode",
      "plan",
      "titled",
      "tools",
      "connected",
      "attached",
      "failed",
      "session changed",
      "waiting: daemon",
      "agent_message_chunk",
      "claude.system.task_progress",
      "a.b",
      "a_b",
      "a1.b2_c3",
      "a.",
      "a_",
      ".a",
      "_a",
      "a..b",
      "a__b",
      "a._b",
      "1.a",
      "A.b",
      "a.B",
      "a-b",
      "a b",
      "status.extra",
      "status.",
      null,
      undefined,
      42,
      {},
    ];
    for (const c of cases) {
      expect(recordReason(c)).toBe(oracleRecordReason(c));
    }
    expect(sameLink("agent_message_chunk", "claude.system.task_progress")).toBe(true);
    expect(sameLink("status", "tool_call_update")).toBe(true);
    expect(sameLink("attached", "status")).toBe(false);
    expect(sameLink("attached", "attached")).toBe(true);
  });

  test("sameButRows matches settled wrappers, connection record kinds, and rejects extra own keys", () => {
    const base: AcpmuxSnapshot = {
      ...emptySnapshot(),
      connection: "agent_message_chunk",
      settled: { lastSeq: 10, forkSeqs: [1, 3, 7] },
      rows: [],
    };
    const same: AcpmuxSnapshot = {
      ...base,
      connection: "claude.system.task_progress",
      settled: { lastSeq: 10, forkSeqs: [1, 3, 7] },
      rows: [makeAssistantRow("x", "hi", 1)],
    };
    expect(sameButRows(base, same)).toBe(true);
    expect(sameButRows(base, { ...same, settled: { lastSeq: 10, forkSeqs: [1, 3, 8] } })).toBe(false);
    expect(sameButRows(base, { ...same, settled: { lastSeq: 11, forkSeqs: [1, 3, 7] } })).toBe(false);
    expect(sameButRows(base, { ...same, connection: "connected" })).toBe(false);
    expect(sameButRows(base, { ...same, extra: undefined } as AcpmuxSnapshot)).toBe(false);
    expect(sameButRows({ ...base, extra: undefined } as AcpmuxSnapshot, same)).toBe(false);
  });

  test("toolRowOutputGrew handles plain output, ANSI escapes, unfinished carry, links, and JSON start", () => {
    const row0 = makeExecActivityRow("r1", "exec-plain", "starting\n", 1);
    const row1 = makeExecActivityRow("r1", "exec-plain", "starting\nstep 1 ok\n", 2);
    expect(toolRowOutputGrew(row0, row1)).toEqual({
      id: "exec-plain",
      output: "starting\nstep 1 ok\n",
      before: "starting\n",
    });

    // Link split across ANSI escape sequence must still trigger namesSomething -> undefined.
    const esc0 = makeExecActivityRow("r2", "exec-ansi", "ready ", 1);
    const esc1 = makeExecActivityRow("r2", "exec-ansi", "ready http://localhost:\x1b[1m", 2);
    expect(toolRowOutputGrew(esc0, esc1)).toBeUndefined();

    // Unfinished CSI sequence carried across chunks then completed cleanly (non-link).
    const carry0 = makeExecActivityRow("r3", "exec-carry", "ok ", 1);
    const carry1 = makeExecActivityRow("r3", "exec-carry", "ok \x1b[32", 2);
    const carry2 = makeExecActivityRow("r3", "exec-carry", "ok \x1b[32mgreen\x1b[0m done", 3);
    expect(toolRowOutputGrew(carry0, carry1)?.id).toBe("exec-carry");
    expect(toolRowOutputGrew(carry1, carry2)?.id).toBe("exec-carry");

    // Non-output field change on tool rejects fast path.
    const changedTitle: AcpmuxRow = {
      ...row1,
      items: [{ ...row1.items![0]!, tool: { ...row1.items![0]!.tool!, title: "Changed" } }],
    };
    expect(toolRowOutputGrew(row0, changedTitle)).toBeUndefined();
  });
});

describe("Wave 61B: direct/heldRecords", () => {
  test("mergeIntoHeld matches oracle across single-item, sorted, unsorted, and duplicate batches", () => {
    const check = (initial: EventRecord[], batches: EventRecord[][]) => {
      const actual = initial.slice();
      let expected = initial.slice();
      for (const batch of batches) {
        mergeIntoHeld(actual, batch);
        expected = mergeEventRecordsBySort(expected, batch);
        expect(actual).toEqual(expected);
      }
    };

    // Single-record fast paths: empty, tail append, tail replace, mid replace, mid insert, prepend.
    check(
      [],
      [
        [],
        [makeRecord(10)],
        [makeRecord(20)],
        [makeRecord(20, "updated", 99)],
        [makeRecord(15)],
        [makeRecord(10, "updated", 88)],
        [makeRecord(5)],
      ],
    );

    // Multi-record sorted & unsorted batches with duplicates and overlapping holes.
    check(
      [makeRecord(2), makeRecord(4), makeRecord(10), makeRecord(20)],
      [
        [makeRecord(21), makeRecord(22), makeRecord(23)],
        [makeRecord(23, "dup", 1), makeRecord(23, "dup", 2), makeRecord(25)],
        [makeRecord(5), makeRecord(6), makeRecord(10, "mid", 7)],
        [makeRecord(30), makeRecord(28), makeRecord(29)],
        [makeRecord(12), makeRecord(1), makeRecord(4, "old", 3)],
      ],
    );

    // Deterministic randomized differential fuzz (40 rounds).
    let seed = 0x51a7b00d;
    const nextRand = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const actual: EventRecord[] = [];
    let expected: EventRecord[] = [];
    for (let round = 0; round < 40; round += 1) {
      const len = nextRand() % 7;
      const batch: EventRecord[] = [];
      for (let i = 0; i < len; i += 1) {
        const seq = 1 + (nextRand() % 60);
        batch.push(makeRecord(seq, "evt", round * 100 + i));
      }
      mergeIntoHeld(actual, batch);
      expected = mergeEventRecordsBySort(expected, batch);
      expect(actual).toEqual(expected);
    }
  });

  test("applySupersededMessage deletes mapped rows and tolerates missing message ids", () => {
    const rows = new Map<string, AcpmuxRow>([
      ["r1", makeAssistantRow("r1", "a", 1)],
      ["r2", makeAssistantRow("r2", "b", 1)],
      ["r3", makeAssistantRow("r3", "c", 1)],
    ]);
    const messageRows = new Map<string, string[]>([["m1", ["r1", "r2"]]]);
    const superseded = new Set<string>();
    applySupersededMessage(rows, messageRows, superseded, "missing");
    expect(superseded.has("missing")).toBe(true);
    expect(rows.size).toBe(3);

    applySupersededMessage(rows, messageRows, superseded, "m1");
    expect(superseded.has("m1")).toBe(true);
    expect(messageRows.has("m1")).toBe(false);
    expect([...rows.keys()]).toEqual(["r3"]);
  });
});

describe("Wave 61B: transcript/references", () => {
  test("sameList handles identity, shallow-equal rows, key mismatches, Object.is, and keptPrefix", () => {
    const shared = { id: "1", text: "alpha", count: NaN };
    const copy = { id: "1", text: "alpha", count: NaN };
    expect(sameList([shared], [shared])).toBe(true);
    expect(sameList([shared], [copy])).toBe(true);
    expect(sameList([], [])).toBe(true);
    expect(sameList([shared], [])).toBe(false);
    expect(sameList([{ a: -0 }], [{ a: +0 }])).toBe(false);
    expect(sameList([{ a: 1 }], [{ a: 1, b: undefined }])).toBe(false);
    expect(sameList([{ a: 1, b: undefined }], [{ a: 1 }])).toBe(false);
    expect(sameList([{ b: 1 }], [{ a: undefined }])).toBe(false);
    expect(sameList([[1]], [[1]])).toBe(false);
    expect(sameList([null], [null])).toBe(true);

    const a = [shared, { id: "2", text: "beta" }];
    const b = [shared, { id: "2", text: "beta" }];
    noteKeptPrefix(b, a, 1);
    expect(sameList(a, b)).toBe(true);
    const c = [shared, { id: "2", text: "gamma" }];
    noteKeptPrefix(c, a, 1);
    expect(sameList(a, c)).toBe(false);
  });
});

describe("Wave 61B: conversation/timestamps", () => {
  test("hasTimestamp matches Date.getTime() oracle across boundary values", () => {
    const oracle = (at: number | undefined) =>
      typeof at === "number" && at !== 0 && Number.isFinite(new Date(at).getTime());
    const samples: Array<number | undefined> = [
      undefined,
      0,
      -0,
      NaN,
      Infinity,
      -Infinity,
      1,
      -1,
      1_700_000_000_000,
      8.64e15,
      -8.64e15,
      8.64e15 + 0.5,
      -8.64e15 - 0.5,
      8.64e15 + 1,
      -8.64e15 - 1,
      Number.MAX_SAFE_INTEGER,
      -Number.MAX_SAFE_INTEGER,
    ];
    for (const s of samples) {
      expect(hasTimestamp(s)).toBe(oracle(s));
    }
  });

  test("showsTimestamp and timestampText match expected formats across zones, locales, and cache churn", () => {
    const now = Date.UTC(2026, 8, 13, 19, 55, 0);
    expect(showsTimestamp({ promptAt: now - 3_700_000 }, undefined, now, true)).toBe(true);
    expect(showsTimestamp({ promptAt: now - 1_000_000 }, undefined, now, true)).toBe(false);
    expect(showsTimestamp({ promptAt: now }, { answerAt: now - 3_700_000 }, now, false)).toBe(true);

    const oracleText = (ms: number, clock: { now: number; timeZone?: string; locale?: string }) => {
      const { timeZone } = clock;
      const locale = clock.locale ?? new Intl.DateTimeFormat().resolvedOptions().locale;
      const dayNum = (t: number) => {
        const parts = new Intl.DateTimeFormat("en-US", {
          timeZone,
          year: "numeric",
          month: "numeric",
          day: "numeric",
        }).formatToParts(t);
        const part = (type: string) => Number(parts.find((e) => e.type === type)?.value);
        return Date.UTC(part("year"), part("month") - 1, part("day")) / 864e5;
      };
      const days = Math.max(dayNum(clock.now) - dayNum(ms), 0);
      const fmt = (o: Intl.DateTimeFormatOptions) => new Intl.DateTimeFormat(locale, { timeZone, ...o }).format(ms);
      let date: string;
      if (days <= 1) {
        const rel = new Intl.RelativeTimeFormat(locale, { numeric: "auto" }).format(-days, "day");
        date = locale.startsWith("en") ? rel[0]!.toUpperCase() + rel.slice(1) : rel;
      } else if (days <= 7) {
        date = fmt({ weekday: "long" });
      } else {
        const dateOpts: Intl.DateTimeFormatOptions =
          days <= 365
            ? { weekday: "short", month: "short", day: "numeric" }
            : { month: "short", day: "numeric", year: "numeric" };
        return fmt({ ...dateOpts, hour: "numeric", minute: "2-digit" });
      }
      return `${date} ${fmt({ hour: "numeric", minute: "2-digit" })}`;
    };

    const offsetsDays = [0, 1, 3, 7, 15, 200, 400];
    const zones: Array<string | undefined> = [undefined, "UTC", "America/New_York", "Asia/Tokyo", "Pacific/Chatham"];
    const locales: Array<string | undefined> = [undefined, "en-US", "fr-FR", "ja-JP"];
    for (const timeZone of zones) {
      for (const locale of locales) {
        for (const d of offsetsDays) {
          const ms = now - d * 86_400_000 - 1_234_000;
          const clock = { now, timeZone, locale };
          expect(timestampText(ms, clock)).toBe(oracleText(ms, clock));
        }
      }
    }

    // Exercise dayNumber cache eviction (> 64 distinct timestamps) and intl cache reset.
    for (let i = 0; i < 80; i += 1) {
      const ms = now - i * 3_600_000;
      expect(timestampText(ms, { now, timeZone: "UTC", locale: "en-US" })).toBe(
        oracleText(ms, { now, timeZone: "UTC", locale: "en-US" }),
      );
    }
    resetIntlCacheForTests();
    expect(timestampText(now - 86_400_000, { now, timeZone: "UTC", locale: "en-US" })).toBe(
      oracleText(now - 86_400_000, { now, timeZone: "UTC", locale: "en-US" }),
    );
  });
});

describe("Wave 61B: shownChrome", () => {
  test("preserves missing chrome fields without intermediate allocations and returns next unchanged when complete", () => {
    const chrome = shownChrome();
    const modes = { currentModeId: "bypass", availableModes: [{ id: "bypass", name: "Bypass" }] };
    const kept: AcpmuxSnapshot = {
      ...emptySnapshot(),
      connection: "connecting",
      sessionId: "s1",
      summary: { sessionId: "s1", harness: "claude", model: "opus", modes, title: "Init" } as AcpmuxSnapshot["summary"],
    };
    const partial: AcpmuxSnapshot = {
      ...emptySnapshot(),
      connection: "connected",
      sessionId: "s1",
      summary: { sessionId: "s1", harness: "claude", title: "Updated" } as AcpmuxSnapshot["summary"],
    };
    const drawn = chrome.keep(kept, partial);
    expect(drawn.summary?.modes).toBe(modes);
    expect(drawn.summary?.model).toBe("opus");
    expect(drawn.summary?.title).toBe("Updated");
    // Identity reuse on same summary pair.
    expect(chrome.keep(drawn, { ...partial }).summary).toBe(drawn.summary);
    // Complete frame returns exact `next` object.
    const full: AcpmuxSnapshot = {
      ...emptySnapshot(),
      connection: "connected",
      sessionId: "s1",
      summary: {
        sessionId: "s1",
        harness: "claude",
        model: "sonnet",
        modes,
        title: "Full",
      } as AcpmuxSnapshot["summary"],
    };
    expect(chrome.keep(kept, full)).toBe(full);
    // No onto summary at all creates one with sessionId + kept chrome.
    const noSummary: AcpmuxSnapshot = { ...emptySnapshot(), connection: "connected", sessionId: "s1" };
    const filled = chrome.keep(kept, noSummary);
    expect(filled.summary?.sessionId).toBe("s1");
    expect(filled.summary?.modes).toBe(modes);
    // Disconnected / failed ends pre-attach keeping.
    const disc: AcpmuxSnapshot = { ...emptySnapshot(), connection: "disconnected", sessionId: "s1" };
    expect(chrome.keep(kept, disc)).toBe(disc);
  });
});

describe("Wave 61B: hiddenTools", () => {
  test("isCompletedPlumbingTool, isPlumbingName, showsNothing, and withAwaitingCall preserve parity", () => {
    const baseTool = {
      status: "completed",
      title: "ToolSearch",
      provenance: { claudeTool: "ToolSearch" },
      output: "",
    };
    expect(isCompletedPlumbingTool(baseTool)).toBe(true);
    expect(isCompletedPlumbingTool({ ...baseTool, output: undefined })).toBe(true);
    expect(isCompletedPlumbingTool({ ...baseTool, output: '{"isError": false}' })).toBe(true);
    expect(isCompletedPlumbingTool({ ...baseTool, output: '{"isError": true}' })).toBe(false);
    expect(isCompletedPlumbingTool({ ...baseTool, output: '{"success": false}' })).toBe(false);
    expect(isCompletedPlumbingTool({ ...baseTool, output: '{"status": "failed"}' })).toBe(false);
    expect(isCompletedPlumbingTool({ ...baseTool, output: "Error: timed out" })).toBe(false);
    expect(isCompletedPlumbingTool({ ...baseTool, exitCode: 1 })).toBe(false);
    expect(isCompletedPlumbingTool({ awaitingCall: true })).toBe(true);

    expect(isPlumbingName("ToolSearch")).toBe(true);
    expect(isPlumbingName("  load_tools  ")).toBe(true);
    expect(isPlumbingName("Bash")).toBe(false);
    expect(isPlumbingName(null)).toBe(false);

    expect(showsNothing({ content: [{ type: "content", content: { type: "text", text: "hi" } }] })).toBe(true);
    expect(showsNothing({ content: [{ type: "diff" }] })).toBe(false);
    expect(showsNothing({ content: [{ type: "content", content: { type: "image" } }] })).toBe(false);
    expect(showsNothing({ title: "Read" })).toBe(false);

    const plain: { id: string; awaitingCall?: true } = { id: "t1" };
    expect(withAwaitingCall(plain, false)).toBe(plain);
    const marked = withAwaitingCall(plain, true);
    expect(marked.awaitingCall).toBe(true);
    expect(withAwaitingCall(marked, true)).toBe(marked);
    const cleared = withAwaitingCall(marked, false);
    expect("awaitingCall" in cleared).toBe(false);
    expect(cleared.id).toBe("t1");
  });
});

describe("Wave 61B: protocol/intents/prefetch", () => {
  test("PrefetchCache handles set, lazy promise, LRU promotion, eviction, and re-entrant invalidate", async () => {
    const cache = new PrefetchCache<string>({ limit: 3 });
    cache.set("a", "va");
    cache.set("b", "vb");
    cache.set("c", "vc");
    expect(cache.size).toBe(3);

    // Promote "a" via peek, keep "c" untouched, hit MRU "a" again (fast path).
    expect(cache.peek("a")).toBe("va");
    expect(cache.peek("a")).toBe("va");
    // Adding "d" must evict "b" (oldest after "a" was promoted).
    cache.set("d", "vd");
    expect(cache.peek("b")).toBeUndefined();
    expect(cache.peek("a")).toBe("va");
    expect(cache.peek("c")).toBe("vc");
    expect(cache.peek("d")).toBe("vd");

    // Lazy promise creation when prefetch/get hits a seeded value.
    let fetched = 0;
    const val = await cache.get("a", async () => {
      fetched += 1;
      return "wrong";
    });
    expect(val).toBe("va");
    expect(fetched).toBe(0);

    // Single-key invalidate aborts in-flight fetch.
    let aborted = false;
    let resolvePending!: (v: string) => void;
    const p = cache.prefetch("inflight", (sig) => {
      sig.addEventListener("abort", () => {
        aborted = true;
      });
      return new Promise<string>((r) => {
        resolvePending = r;
      });
    });
    cache.invalidate("inflight");
    expect(aborted).toBe(true);
    expect(cache.peek("inflight")).toBeUndefined();
    resolvePending("late");
    await p;
    expect(cache.peek("inflight")).toBeUndefined();

    // Full invalidate aborts all in-flight fetches and preserves entries added by abort listeners.
    let fullAborted = false;
    const p2 = cache.prefetch("inflight2", (sig) => {
      sig.addEventListener("abort", () => {
        fullAborted = true;
        cache.set("reentrant", "kept");
      });
      return new Promise<string>(() => {});
    });
    void p2;
    cache.invalidate();
    expect(fullAborted).toBe(true);
    expect(cache.size).toBe(1);
    expect(cache.peek("reentrant")).toBe("kept");
  });
});
