import { describe, expect, test } from "bun:test";
import { noteKeptPrefix, PrefixFlatCache, PrefixFold } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { pullLabel, WHO_ELSE_SCHEMA, whoElseCall } from "../src/agent-session/acpmux/conversation/whoElseCalls";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";

describe("Wave 65 — Zero-filter PrefixFlatCache/PrefixFold streaming path and single-pass conversation parsers", () => {
  test("PrefixFlatCache & PrefixFold: streaming snapshots with noteKeptPrefix run with 0 Array.filter / Array.sort calls and 0 Array.slice on unchanged-items tokens", () => {
    const cache = new PrefixFlatCache<string, string>((row) => (row.startsWith("keep:") ? [row] : []), 4, true);
    const fold = new PrefixFold<string, string, number>(
      (row) => (row.startsWith("keep:") ? [row] : []),
      (items) => items.length,
      4,
    );

    let prev = ["keep:0", "skip:1", "keep:2"];
    expect(cache.read(prev).items).toEqual(["keep:0", "keep:2"]);
    expect(fold.read(prev)).toBe(2);

    const origFilter = Array.prototype.filter;
    const origSlice = Array.prototype.slice;
    const origSort = Array.prototype.sort;
    let filterOrSortCalls = 0;
    let sliceOnUnchanged = 0;
    let trackingSlice = false;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filterOrSortCalls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.slice = function (this: unknown[], start?: number, end?: number) {
      if (trackingSlice) sliceOnUnchanged += 1;
      return origSlice.call(this, start, end);
    } as typeof Array.prototype.slice;
    Array.prototype.sort = function (this: unknown[], compareFn?: Parameters<typeof origSort>[0]) {
      filterOrSortCalls += 1;
      return origSort.call(this, compareFn);
    } as typeof Array.prototype.sort;
    try {
      for (let i = 3; i < 40; i += 1) {
        const addsItem = i % 2 === 0;
        const next = [...prev, addsItem ? `keep:${i}` : `skip:${i}`];
        noteKeptPrefix(next, prev, prev.length, true);
        trackingSlice = !addsItem;
        cache.read(next);
        fold.read(next);
        trackingSlice = false;
        prev = next;
      }
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.slice = origSlice;
      Array.prototype.sort = origSort;
    }
    expect(filterOrSortCalls).toBe(0);
    expect(sliceOnUnchanged).toBe(0);
    expect(fold.read(prev)).toBe(20);
  });

  test("whoElseCalls: parses nested answers and pullLabel without Array.filter/flatMap/split allocations", () => {
    const payload = {
      structuredContent: {
        schema: WHO_ELSE_SCHEMA,
        query: { files: ["src/a.ts"], fileCount: 1, topic: "perf" },
        more: 0,
        unreached: [{ host: "remote-box" }, { host: "" }, null],
        sessions: [
          {
            sessionId: "s-1",
            name: "worker-1",
            harness: "claude",
            status: "running",
            live: true,
            pullRequests: ["https://github.com/manaflow-ai/cmux/pull/90498", "javascript:alert(1)"],
            files: [{ path: "src/a.ts", edited: true, at: 10 }, { path: "" }],
            topicWords: ["perf"],
          },
          "ignored-non-record",
        ],
      },
    };
    const item = {
      kind: "tool",
      text: "who_else",
      tool: {
        id: "t1",
        title: "mcp__acpmux__who_else",
        status: "completed",
        output: JSON.stringify(payload),
      },
    } as AcpmuxActivity;
    const origFilter = Array.prototype.filter;
    const origFlatMap = Array.prototype.flatMap;
    let calls = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      calls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.flatMap = function (this: unknown[], cb: Parameters<typeof origFlatMap>[0], thisArg?: unknown) {
      calls += 1;
      return origFlatMap.call(this, cb, thisArg);
    } as typeof Array.prototype.flatMap;
    let parsed: ReturnType<typeof whoElseCall>;
    let labelPr = "";
    let labelOther = "";
    try {
      parsed = whoElseCall(item);
      labelPr = pullLabel("https://github.com/manaflow-ai/cmux/pull/90498");
      labelOther = pullLabel("https://example.com/org/repo/item");
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.flatMap = origFlatMap;
    }
    expect(calls).toBe(0);
    expect(parsed?.answer?.sessions.length).toBe(1);
    expect(parsed?.answer?.sessions[0]!.pullRequests).toEqual(["https://github.com/manaflow-ai/cmux/pull/90498"]);
    expect(parsed?.answer?.unreached).toEqual(["remote-box"]);
    expect(labelPr).toBe("#90498");
    expect(labelOther).toBe("item");
  });
});
