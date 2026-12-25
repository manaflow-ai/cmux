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

  test("mutation isolation holds across note, get, and sliced reads for nested objects and arrays", () => {
    const pages = new SealedPages();
    const ask = { sessionId: "iso", beforeSeq: 100, limit: 50, kinds: ["transcript"] };
    const input = {
      events: Array.from({ length: 20 }, (_, i) => ({
        seq: 80 + i,
        kind: "transcript",
        msg: { nested: { list: [i, { text: `v${i}` }] } },
      })),
      lastSeq: 500,
      hasMore: true,
      meta: { tag: "orig", tags: ["a", "b"] },
    };
    pages.note(ask, input);
    // Mutate caller input after note(): cached copy must stay untouched.
    input.events[0]!.msg.nested.list[0] = -1;
    input.meta.tag = "mutated";
    input.meta.tags.push("c");

    const hit = pages.get(ask) as typeof input;
    expect(hit.events[0]!.msg.nested.list[0]).toBe(0);
    expect(hit.meta.tag).toBe("orig");
    expect(hit.meta.tags).toEqual(["a", "b"]);

    // Mutate sliced result: cached copy must stay untouched.
    const sliced = pages.get({ sessionId: "iso", beforeSeq: 90, limit: 5, kinds: ["transcript"] }) as typeof input;
    expect(sliced.events.map((e) => e.seq)).toEqual([85, 86, 87, 88, 89]);
    sliced.events[0]!.msg.nested.list[0] = 999;
    sliced.meta.tag = "mutated-slice";
    const slicedAgain = pages.get({ sessionId: "iso", beforeSeq: 90, limit: 5, kinds: ["transcript"] }) as typeof input;
    expect(slicedAgain.events[0]!.msg.nested.list[0]).toBe(5);
    expect(slicedAgain.meta.tag).toBe("orig");
  });

  test("rejects cyclic objects and oversized pages without retaining partial entries", () => {
    const pages = new SealedPages(10_000, 1_000);
    const cyclic: Record<string, unknown> = { events: [{ seq: 1, msg: {} }], lastSeq: 10, hasMore: false };
    (cyclic.events as Record<string, unknown>[])[0]!.self = cyclic;
    pages.note({ sessionId: "c", beforeSeq: 2 }, cyclic);
    expect(pages.size).toBe(0);
    expect(pages.bytes).toBe(0);

    // Oversized page aborts early and leaves cache clean.
    const big = {
      events: [{ seq: 1, msg: { text: "x".repeat(2_000) } }],
      lastSeq: 10,
      hasMore: false,
    };
    pages.note({ sessionId: "c", beforeSeq: 2 }, big);
    expect(pages.size).toBe(0);
    expect(pages.bytes).toBe(0);
  });

  test("handles unsorted events, duplicate seq boundaries, and non-plain values cleanly", () => {
    const pages = new SealedPages();
    const kinds = ["transcript"];
    const created = new Date("2026-12-01T00:00:00Z");
    const unsorted = {
      events: [
        { seq: 30, msg: { when: created } },
        { seq: 10, msg: { when: created } },
        { seq: 20, msg: { when: created } },
      ],
      lastSeq: 100,
      hasMore: false,
    };
    pages.note({ sessionId: "u", beforeSeq: 31, kinds }, unsorted);
    const slice = pages.get({ sessionId: "u", beforeSeq: 25, kinds }) as typeof unsorted;
    expect(slice.events.map((e) => e.seq)).toEqual([10, 20]);
    expect(slice.events[0]!.msg.when).toBeInstanceOf(Date);
    expect(slice.events[0]!.msg.when.getTime()).toBe(created.getTime());
    expect(slice.events[0]!.msg.when).not.toBe(created);
  });

  test("secondary shape and chat indexes stay clean across LRU eviction, dropChat, and clear", () => {
    const one = JSON.stringify(page(1, 20, 1_000)).length;
    const pages = new SealedPages(one * 3 + 300, one * 2);
    for (let chat = 0; chat < 5; chat += 1) {
      pages.note({ sessionId: `chat-${chat}`, beforeSeq: 21, kinds: ["transcript"] }, page(1, 20, 1_000));
    }
    expect(pages.size).toBeLessThanOrEqual(3);
    expect(pages.bytes).toBeLessThanOrEqual(one * 3 + 300);
    // Evicted chats cannot be sliced either.
    expect(pages.get({ sessionId: "chat-0", beforeSeq: 15, kinds: ["transcript"] })).toBeUndefined();
    expect(pages.get({ sessionId: "chat-4", beforeSeq: 15, kinds: ["transcript"] })).toBeDefined();

    pages.dropChat("chat-4");
    expect(pages.get({ sessionId: "chat-4", beforeSeq: 15, kinds: ["transcript"] })).toBeUndefined();
    pages.clear();
    expect(pages.size).toBe(0);
    expect(pages.bytes).toBe(0);
  });

  test("trimTo drops other chats first and LRU-evicts kept chat down to hidden byte cap", () => {
    const cache = new SealedPages(10_000_000, 2_000_000);
    const body = "x".repeat(4000);
    const makePage = (sessionId: string, beforeSeq: number) => {
      const ask = { sessionId, beforeSeq, limit: 10, kinds: ["transcript"] };
      cache.note(ask, {
        events: [
          { seq: beforeSeq - 2, kind: "user_message", msg: { text: body } },
          { seq: beforeSeq - 1, kind: "agent_message_chunk", msg: { text: body } },
        ],
        hasMore: true,
        lastSeq: 1000,
      });
      return ask;
    };
    const activeOld = makePage("chat-active", 50);
    const activeNew = makePage("chat-active", 100);
    const otherA = makePage("chat-other-a", 50);
    const otherB = makePage("chat-other-b", 50);
    expect(cache.size).toBe(4);
    const beforeBytes = cache.bytes;

    const onePageCap = Math.floor(beforeBytes / 4) + 500;
    cache.trimTo(onePageCap, "chat-active");
    expect(cache.get(otherA)).toBeUndefined();
    expect(cache.get(otherB)).toBeUndefined();
    expect(cache.get(activeOld)).toBeUndefined();
    expect(cache.get(activeNew)).toBeDefined();
    expect(cache.size).toBe(1);
    expect(cache.bytes).toBeLessThanOrEqual(onePageCap);
  });
});
