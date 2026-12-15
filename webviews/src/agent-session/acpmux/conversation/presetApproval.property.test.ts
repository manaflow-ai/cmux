// Differential property for the #84048 PresetApprovalFold fast path (binary-search insert, in-place
// truncation, two-pointer reconcile): any sequence of requests, decisions, forgets and clears, in any
// seq order with duplicates and ties, reports the same changes and outcomes as the pre-#84048 fold
// kept in presetApproval.reference.ts.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { expect, test } from "bun:test";
import fc from "fast-check";
import { type PresetApprovalAsk, PresetApprovalFold } from "./presetApproval";
import { PresetApprovalFoldReference } from "./presetApproval.reference";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;

const key = fc.record({ preset: fc.constantFrom("lane", "ci", "x"), digest: fc.constantFrom("d1", "d2") });
const seq = fc.oneof(fc.integer({ min: 1, max: 30 }), fc.integer({ min: 1, max: 5_000 }));
const ask = (k: { preset: string; digest: string }, description: string): PresetApprovalAsk => ({
  ...k,
  harness: "claude",
  policy: "never",
  description,
});

type Op =
  | { kind: "request"; seq: number; at: number; key: { preset: string; digest: string }; note: string }
  | { kind: "decide"; seq: number; key: { preset: string; digest: string }; outcome: "approved" | "declined" }
  | { kind: "forgetFrom"; seq: number }
  | { kind: "clear" };

const op: fc.Arbitrary<Op> = fc.oneof(
  {
    weight: 6,
    arbitrary: fc.record({
      kind: fc.constant("request" as const),
      seq,
      at: fc.integer({ min: 0, max: 1_000 }),
      key,
      note: fc.string({ maxLength: 3 }),
    }),
  },
  {
    weight: 4,
    arbitrary: fc.record({
      kind: fc.constant("decide" as const),
      seq,
      key,
      outcome: fc.constantFrom("approved" as const, "declined" as const),
    }),
  },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("forgetFrom" as const), seq }) },
  { weight: 1, arbitrary: fc.constant({ kind: "clear" as const }) },
);

test("PresetApprovalFold matches its pre-#84048 reference on any record order", () => {
  fc.assert(
    fc.property(fc.array(op, { minLength: 1, maxLength: 80 }), (ops) => {
      const fast = new PresetApprovalFold();
      const reference = new PresetApprovalFoldReference();
      const rows = new Set<string>();
      for (const step of ops) {
        switch (step.kind) {
          case "request": {
            const a = ask(step.key, step.note);
            const got = fast.request(step.seq, step.at, a);
            expect(got).toStrictEqual(reference.request(step.seq, step.at, a));
            for (const card of got.cards) rows.add(card.rowId);
            break;
          }
          case "decide": {
            const d = { ...step.key, outcome: step.outcome };
            expect(fast.decide(step.seq, d)).toStrictEqual(reference.decide(step.seq, d));
            break;
          }
          case "forgetFrom":
            fast.forgetFrom(step.seq);
            reference.forgetFrom(step.seq);
            break;
          case "clear":
            fast.clear();
            reference.clear();
            break;
        }
        for (const row of rows) expect(fast.outcome(row)).toBe(reference.outcome(row));
      }
    }),
    { numRuns },
  );
});
