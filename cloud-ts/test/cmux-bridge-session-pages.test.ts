import { expect, test } from "bun:test";
import { wholeSessionList } from "../apps/cmux-bridge/src/acpmux.ts";

// A move found its chat only on the session list's first page ("no chat ... on this computer");
// every page is read now.
test("every page of the session list is read", async () => {
  const asked: unknown[] = [];
  const pages: Record<string, { sessions: { sessionId: string }[]; nextCursor?: string }> = {
    "": { sessions: [{ sessionId: "a" }], nextCursor: "c1" },
    c1: { sessions: [{ sessionId: "b" }], nextCursor: "c2" },
    c2: { sessions: [{ sessionId: "c" }] },
  };
  const rows = await wholeSessionList(async (p) => {
    asked.push(p);
    const page = pages[(p.cursor as string) ?? ""];
    if (!page) throw new Error("unexpected session cursor");
    return page;
  });
  expect(rows.map((r) => r.sessionId)).toEqual(["a", "b", "c"]);
  expect(asked).toEqual([{}, { cursor: "c1" }, { cursor: "c2" }]);
});

test("a list that fits is one answer", async () => {
  let n = 0;
  const rows = await wholeSessionList(async () => (n++, { sessions: [{ sessionId: "a" }] }));
  expect(rows.map((r) => r.sessionId)).toEqual(["a"]);
  expect(n).toBe(1);
});

test("a cursor that comes again is refused", async () => {
  await expect(wholeSessionList(async () => ({ sessions: [], nextCursor: "same" }))).rejects.toThrow("again");
});
