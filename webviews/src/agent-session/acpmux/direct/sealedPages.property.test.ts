// Differential properties for the #84175 SealedPages fast path (byte measure without
// JSON.stringify, copies without structuredClone, slices by binary search over a shape index):
// any sequence of notes, reads, drops and caller mutations answers exactly as the pre-#84175
// implementation kept in sealedPages.reference.ts.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { describe, expect, test } from "bun:test";
import fc from "fast-check";
import { SealedPages, type SealedPageAsk } from "./sealedPages";
import { SealedPagesReference } from "./sealedPages.reference";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;

// Strings that JSON escapes (quotes, backslashes, control characters, lone surrogates) beside
// plain and non-ASCII text: the byte measure has to count what JSON.stringify writes.
const text = fc.oneof(
  fc.string({ maxLength: 12 }),
  fc.string({
    unit: fc.constantFrom('"', "\\", "\n", "\t", "\u0001", "\u001f", "\ud800", "\udc00", "😀", "a", "é", " "),
    maxLength: 12,
  }),
);
const number = fc.oneof(
  fc.integer(),
  fc.double(),
  fc.constantFrom(-0, Number.NaN, Infinity, -Infinity, 1e21, 123_456_789, -100_000_000, 0.1, 5e-7, 2 ** 53),
);
const { value: payload } = fc.letrec((tie) => ({
  value: fc.oneof(
    { depthSize: "small", withCrossShrink: true },
    fc.constant(null),
    fc.boolean(),
    number,
    text,
    fc.constant(undefined),
    fc.date({ noInvalidDate: true }),
    fc.array(tie("value"), { maxLength: 4 }),
    fc.dictionary(fc.oneof(text, fc.constantFrom("__proto__", "constructor", "seq", "toJSON")), tie("value"), {
      maxKeys: 4,
    }),
  ),
}));

const sessionId = fc.constantFrom("a", "b", "a b");
const kinds = fc.constantFrom(undefined, ["transcript"], ["transcript", "tool"], ["k 1"], ["k"]);
const cursor = fc.constantFrom(undefined, "c", " c", "w1.80");
const ask: fc.Arbitrary<SealedPageAsk> = fc.record(
  {
    sessionId,
    beforeSeq: fc.integer({ min: 1, max: 40 }),
    afterSeq: fc.constantFrom(undefined, undefined, undefined, 3),
    limit: fc.constantFrom(undefined, 1, 3, 8, 20),
    kinds,
    turns: fc.constantFrom(undefined, undefined, 1, 2),
    cursor,
  },
  { requiredKeys: ["sessionId"] },
);

const seqs = fc.oneof(
  // Ascending runs (the daemon's shape): the sorted binary-search path.
  fc
    .tuple(fc.integer({ min: 1, max: 30 }), fc.integer({ min: 1, max: 12 }))
    .map(([from, length]) => Array.from({ length }, (_, i) => from + i)),
  // Duplicates, gaps, out of order and missing seqs: the unsorted filter path.
  fc.array(fc.oneof(fc.integer({ min: 1, max: 40 }), fc.constantFrom(undefined, Number.NaN, "7")), {
    minLength: 1,
    maxLength: 10,
  }),
);
const reply = fc.record(
  {
    events: seqs.chain((list) =>
      fc.tuple(...list.map((seq) => payload.map((msg) => ({ seq, kind: "transcript", msg })))),
    ),
    lastSeq: fc.integer({ min: 20, max: 60 }),
    hasMore: fc.boolean(),
    createdAt: fc.constantFrom(undefined, 1, 2),
    meta: payload,
  },
  { requiredKeys: ["events", "lastSeq"] },
);

type Op =
  | { kind: "note"; ask: SealedPageAsk; reply: unknown }
  | { kind: "get"; ask: SealedPageAsk }
  | { kind: "dropChat"; sessionId: string }
  | { kind: "clear" }
  | { kind: "mutateInput"; at: number }
  | { kind: "mutateOutput"; at: number };

const op: fc.Arbitrary<Op> = fc.oneof(
  { weight: 5, arbitrary: fc.record({ kind: fc.constant("note" as const), ask, reply }) },
  { weight: 6, arbitrary: fc.record({ kind: fc.constant("get" as const), ask }) },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("dropChat" as const), sessionId }) },
  { weight: 1, arbitrary: fc.constant({ kind: "clear" as const }) },
  { weight: 2, arbitrary: fc.record({ kind: fc.constant("mutateInput" as const), at: fc.nat() }) },
  { weight: 2, arbitrary: fc.record({ kind: fc.constant("mutateOutput" as const), at: fc.nat() }) },
);

/// Changes everything reachable in `value` in place: a kept copy that aliases it would show it.
function scribble(value: unknown, seen = new Set<unknown>()): void {
  if (!value || typeof value !== "object" || seen.has(value)) return;
  seen.add(value);
  if (value instanceof Date) {
    value.setTime(0);
    return;
  }
  if (Array.isArray(value)) {
    for (const each of value) scribble(each, seen);
    value.push("scribbled");
    return;
  }
  const record = value as Record<string, unknown>;
  for (const key of Object.keys(record)) {
    if (key === "seq") record[key] = -1;
    else if (record[key] && typeof record[key] === "object") scribble(record[key], seen);
    else record[key] = "scribbled";
  }
  record.scribbled = true;
}

/// Runs `ops` on the fast path and the reference side by side: each read answers the same, and
/// both hold the same bytes and pages after every step.
function runBoth(ops: readonly Op[], maxBytes: number, maxPageBytes: number): void {
  const fast = new SealedPages(maxBytes, maxPageBytes);
  const reference = new SealedPagesReference(maxBytes, maxPageBytes);
  const inputs: [unknown, unknown][] = [];
  const outputs: [unknown, unknown][] = [];
  for (const step of ops) {
    switch (step.kind) {
      case "note": {
        // Each side gets its own input, as each caller holds its own reply.
        const mine = structuredClone(step.reply);
        const theirs = structuredClone(step.reply);
        fast.note(step.ask, mine);
        reference.note(step.ask, theirs);
        inputs.push([mine, theirs]);
        break;
      }
      case "get": {
        const got = fast.get(step.ask);
        const want = reference.get(step.ask);
        expect(got).toStrictEqual(want);
        if (got !== undefined) outputs.push([got, want]);
        break;
      }
      case "dropChat":
        fast.dropChat(step.sessionId);
        reference.dropChat(step.sessionId);
        break;
      case "clear":
        fast.clear();
        reference.clear();
        break;
      case "mutateInput":
      case "mutateOutput": {
        const pool = step.kind === "mutateInput" ? inputs : outputs;
        const pair = pool[step.at % Math.max(pool.length, 1)];
        if (pair) {
          scribble(pair[0]);
          scribble(pair[1]);
        }
        break;
      }
    }
    expect(fast.size).toBe(reference.size);
    expect(fast.bytes).toBe(reference.bytes);
  }
}

describe("SealedPages matches its pre-#84175 reference", () => {
  test("any sequence of notes, reads, drops and caller mutations", () => {
    fc.assert(
      fc.property(
        fc.array(op, { minLength: 1, maxLength: 40 }),
        fc.constantFrom(48 * 1024 * 1024, 4_000, 1_500),
        fc.constantFrom(4 * 1024 * 1024, 1_200, 300),
        (ops, maxBytes, maxPageBytes) => runBoth(ops, maxBytes, maxPageBytes),
      ),
      { numRuns },
    );
  });

  test("pages that overlap the same cursor answer from the least recently used one, as before", () => {
    fc.assert(
      fc.property(
        fc.array(fc.integer({ min: 2, max: 40 }), { minLength: 2, maxLength: 6 }),
        fc.array(fc.nat(), { maxLength: 8 }),
        fc.integer({ min: 2, max: 40 }),
        (befores, touches, before) => {
          const asks = befores.map((beforeSeq, i) => ({ sessionId: "a", beforeSeq, limit: 5 + i, kinds: ["t"] }));
          const ops: Op[] = asks.map((each) => ({
            kind: "note",
            ask: each,
            reply: {
              events: Array.from({ length: each.limit }, (_, i) => ({
                seq: each.beforeSeq - each.limit + i,
                kind: "t",
              })),
              lastSeq: 60 + each.limit,
              hasMore: true,
            },
          }));
          for (const at of touches) ops.push({ kind: "get", ask: asks[at % asks.length]! });
          ops.push({ kind: "get", ask: { sessionId: "a", beforeSeq: before, limit: 3, kinds: ["t"] } });
          runBoth(ops, 48 * 1024 * 1024, 4 * 1024 * 1024);
        },
      ),
      { numRuns },
    );
  });
});
