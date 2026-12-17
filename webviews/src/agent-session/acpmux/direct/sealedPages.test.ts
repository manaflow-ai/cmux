// Older pages that can no longer change answer repeat reads from memory, across chat switches,
// and go when the chat's journal goes back or is replaced.
import { describe, expect, test } from "bun:test";
import { pageIsSealed, SealedPages } from "./sealedPages";

const page = (from: number, to: number, lastSeq: number, extra: Record<string, unknown> = {}) => ({
  events: Array.from({ length: to - from + 1 }, (_, i) => ({ seq: from + i, kind: "transcript", msg: { i } })),
  lastSeq,
  hasMore: from > 1,
  ...extra,
});

describe("pageIsSealed", () => {
  test("a page below the log end is sealed", () => {
    expect(pageIsSealed({ sessionId: "a", beforeSeq: 100 }, page(60, 99, 500))).toBe(true);
    expect(pageIsSealed({ sessionId: "a", beforeSeq: 501 }, page(460, 500, 500))).toBe(true);
  });
  test("a page that reads to the live end, or with no cursor, is not", () => {
    expect(pageIsSealed({ sessionId: "a", beforeSeq: 502 }, page(460, 500, 500))).toBe(false);
    expect(pageIsSealed({ sessionId: "a", beforeSeq: Number.MAX_SAFE_INTEGER }, page(460, 500, 500))).toBe(false);
    expect(pageIsSealed({ sessionId: "a" }, page(460, 500, 500))).toBe(false);
  });
  test("an empty or unnamed reply is not", () => {
    expect(pageIsSealed({ sessionId: "a", beforeSeq: 10 }, { events: [], lastSeq: 50 })).toBe(false);
    expect(pageIsSealed({ sessionId: "a", beforeSeq: 10 }, { events: [{ seq: 1 }] })).toBe(false);
  });
});

describe("SealedPages", () => {
  test("a repeat read answers from memory with a copy the caller may change", () => {
    const pages = new SealedPages();
    const ask = { sessionId: "a", beforeSeq: 100, limit: 400, kinds: ["transcript"] };
    pages.note(ask, page(60, 99, 500));
    const first = pages.get(ask) as ReturnType<typeof page>;
    expect(first.events.length).toBe(40);
    first.events[0]!.msg.i = 999;
    const second = pages.get(ask) as ReturnType<typeof page>;
    expect(second.events[0]!.msg.i).toBe(0);
    expect(pages.get({ ...ask, limit: 200 })).toBeUndefined();
  });
  test("pages of another chat stay through a switch", () => {
    const pages = new SealedPages();
    pages.note({ sessionId: "a", beforeSeq: 100 }, page(60, 99, 500));
    pages.note({ sessionId: "b", beforeSeq: 50 }, page(10, 49, 70));
    expect(pages.get({ sessionId: "a", beforeSeq: 100 })).toBeDefined();
  });
  test("a log end behind the newest seen drops the chat's pages", () => {
    const pages = new SealedPages();
    pages.note({ sessionId: "a", beforeSeq: 100 }, page(60, 99, 500));
    pages.note({ sessionId: "b", beforeSeq: 50 }, page(10, 49, 70));
    pages.note({ sessionId: "a", beforeSeq: 300 }, page(260, 299, 320));
    expect(pages.get({ sessionId: "a", beforeSeq: 100 })).toBeUndefined();
    expect(pages.get({ sessionId: "a", beforeSeq: 300 })).toBeDefined();
    expect(pages.get({ sessionId: "b", beforeSeq: 50 })).toBeDefined();
  });
  test("a new journal under the same id drops the chat's pages", () => {
    const pages = new SealedPages();
    pages.note({ sessionId: "a", beforeSeq: 100 }, page(60, 99, 500, { createdAt: 1 }));
    pages.note({ sessionId: "a", beforeSeq: 400 }, page(360, 399, 600, { createdAt: 2 }));
    expect(pages.get({ sessionId: "a", beforeSeq: 100 })).toBeUndefined();
  });
  test("dropChat forgets a rewound chat", () => {
    const pages = new SealedPages();
    pages.note({ sessionId: "a", beforeSeq: 100 }, page(60, 99, 500));
    pages.dropChat("a");
    expect(pages.get({ sessionId: "a", beforeSeq: 100 })).toBeUndefined();
    expect(pages.bytes).toBe(0);
  });
  test("bytes stay bounded, least recently used first; an oversized page is not kept", () => {
    const one = JSON.stringify(page(1, 40, 1000)).length;
    const pages = new SealedPages(one * 2 + 200, one * 3);
    pages.note({ sessionId: "a", beforeSeq: 41 }, page(1, 40, 1000));
    pages.note({ sessionId: "a", beforeSeq: 81 }, page(41, 80, 1000));
    pages.get({ sessionId: "a", beforeSeq: 41 });
    pages.note({ sessionId: "a", beforeSeq: 121 }, page(81, 120, 1000));
    expect(pages.size).toBe(2);
    expect(pages.get({ sessionId: "a", beforeSeq: 81 })).toBeUndefined();
    expect(pages.get({ sessionId: "a", beforeSeq: 41 })).toBeDefined();
    expect(pages.bytes).toBeLessThanOrEqual(one * 2 + 200);
    pages.note({ sessionId: "a", beforeSeq: 400 }, page(200, 399, 1000));
    expect(pages.get({ sessionId: "a", beforeSeq: 400 })).toBeUndefined();
  });
  test("a cursor inside a kept page answers with its records below the cursor", () => {
    const pages = new SealedPages();
    const kinds = ["transcript"];
    pages.note({ sessionId: "a", beforeSeq: 100, limit: 400, kinds }, page(60, 99, 500));
    const slice = pages.get({ sessionId: "a", beforeSeq: 80, limit: 400, kinds }) as ReturnType<typeof page>;
    expect(slice.events.map((event) => event.seq)).toEqual(Array.from({ length: 20 }, (_, i) => 60 + i));
    expect(slice.hasMore).toBe(true);
    const capped = pages.get({ sessionId: "a", beforeSeq: 80, limit: 5, kinds }) as ReturnType<typeof page>;
    expect(capped.events.map((event) => event.seq)).toEqual([75, 76, 77, 78, 79]);
    expect(capped.hasMore).toBe(true);
    expect(pages.get({ sessionId: "a", beforeSeq: 60, limit: 400, kinds })).toBeUndefined();
    expect(pages.get({ sessionId: "a", beforeSeq: 80, limit: 400, kinds: ["other"] })).toBeUndefined();
    expect(pages.get({ sessionId: "a", afterSeq: 10, beforeSeq: 80, limit: 400, kinds })).toBeUndefined();
  });

  test("a turn window answers only the same window ask, never a slice", () => {
    const pages = new SealedPages();
    const kinds = ["transcript"];
    const window = { sessionId: "a", beforeSeq: 100, turns: 24, cursor: "w1.100", limit: 400, kinds };
    pages.note(window, page(60, 99, 500, { cursor: "w1.60" }));
    expect((pages.get(window) as { cursor: string }).cursor).toBe("w1.60");
    expect(pages.get({ ...window, cursor: "w1.99" })).toBeUndefined();
    expect(pages.get({ ...window, turns: 8 })).toBeUndefined();
    // A window is no page for a beforeSeq read, nor sliced for another window inside it.
    expect(pages.get({ sessionId: "a", beforeSeq: 100, limit: 400, kinds })).toBeUndefined();
    expect(pages.get({ sessionId: "a", beforeSeq: 80, limit: 400, kinds })).toBeUndefined();
    expect(pages.get({ ...window, beforeSeq: 80, cursor: "w1.80" })).toBeUndefined();
  });
});
