// Invalidation property for the session-list store's incremental snapshots (#83500 keeps a
// collection's Map when nothing in it changed; dirty slots and questions are rebuilt alone): after
// ANY sequence of driver changes and question calls, every sid's published snapshot deep-equals one
// rebuilt from scratch out of the same state.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { expect, test } from "bun:test";
import fc from "fast-check";
import { SessionListStore, type SessionListChange, type SessionListRow, type SessionListSnapshot } from "./store";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;

const SIDS = ["s1", "s2", "s3"] as const;
const sid = fc.constantFrom(...SIDS);
const chat = fc.constantFrom("c1", "c2", "c3", "c4", "c5");
const origin = fc.constantFrom(undefined, "m1");
const row: fc.Arbitrary<SessionListRow> = fc
  .record({
    chat,
    origin,
    updatedMs: fc.integer({ min: 0, max: 5 }),
    title: fc.constantFrom("a", "b", "c"),
    chatIdOnly: fc.boolean(),
  })
  .map(({ chat: id, origin: from, updatedMs, title, chatIdOnly }) => {
    const out: Record<string, unknown> = chatIdOnly ? { chatId: id } : { sessionId: id, chatId: id };
    if (from) out.origin = from;
    out.updatedMs = updatedMs;
    out.title = title;
    return out as SessionListRow;
  });
const ref = fc.record({ origin: fc.constantFrom("local", "m1"), chatId: chat });
const questionId = fc.constantFrom("q1", "q2", "q3");

type Op =
  | { kind: "change"; change: SessionListChange }
  | { kind: "ask"; sid: string; id: string }
  | { kind: "rename"; sid: string; from: string; to: string }
  | { kind: "close"; sid: string; id: string }
  | { kind: "closeSid"; sid: string }
  | { kind: "open"; sid: string };

const change: fc.Arbitrary<SessionListChange> = fc.oneof(
  fc.record({
    kind: fc.constant("rows" as const),
    sid,
    slot: fc.constantFrom("live", "recent"),
    upserts: fc.array(row, { maxLength: 4 }),
    remove: fc.array(ref, { maxLength: 2 }),
    complete: fc.boolean(),
  }),
  fc.record({
    kind: fc.constant("page" as const),
    sid,
    id: questionId,
    rows: fc.array(row, { maxLength: 4 }),
    hasBefore: fc.boolean(),
    hasAfter: fc.boolean(),
    complete: fc.boolean(),
    coldUnread: fc.boolean(),
    deeper: fc.constant([]),
    missing: fc.constant([]),
    unknown: fc.constant([]),
  }),
  fc.record({
    kind: fc.constant("origin" as const),
    sid,
    origin: fc.constantFrom("m1", "m2"),
    state: fc.constantFrom("up", "down"),
  }),
  fc.record({ kind: fc.constant("on" as const), sid }),
  fc.record({ kind: fc.constant("off" as const), sid, code: fc.constant("list.off") }),
  fc.record({ kind: fc.constant("error" as const), sid, id: questionId, code: fc.constant("list.failed") }),
);

const op: fc.Arbitrary<Op> = fc.oneof(
  { weight: 8, arbitrary: fc.record({ kind: fc.constant("change" as const), change }) },
  { weight: 2, arbitrary: fc.record({ kind: fc.constant("ask" as const), sid, id: questionId }) },
  { weight: 2, arbitrary: fc.record({ kind: fc.constant("rename" as const), sid, from: questionId, to: questionId }) },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("close" as const), sid, id: questionId }) },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("closeSid" as const), sid }) },
  { weight: 1, arbitrary: fc.record({ kind: fc.constant("open" as const), sid }) },
);

type SidListInternals = { refresh(keys?: readonly string[]): void; settle(): SessionListSnapshot | null };
/// The sid's snapshot rebuilt from scratch out of the state it holds now (`refresh()` marks every
/// collection dirty, as a whole-list resync does).
function fresh(store: SessionListStore, id: string): SessionListSnapshot {
  const list = (store as unknown as { sids: Map<string, SidListInternals> }).sids.get(id)!;
  list.refresh();
  return list.settle()!;
}

test("every published session-list snapshot equals a whole rebuild of the same state", () => {
  fc.assert(
    fc.property(fc.array(op, { minLength: 1, maxLength: 40 }), (ops) => {
      const store = new SessionListStore();
      for (const id of SIDS) store.open(id);
      // An asked or renamed question publishes nothing alone (question ids stay opaque until the
      // page or the next change publishes them: session-list.test.ts "question ids are opaque"), so
      // a sid is not compared from its ask until it publishes again.
      const quiet = new Set<string>();
      for (const step of ops) {
        switch (step.kind) {
          case "change":
            store.apply(step.change);
            break;
          case "ask":
            try {
              store.questionAsked(step.sid, step.id, "recent");
              quiet.add(step.sid);
            } catch {
              // list.busy / list.sid: the driver refuses it, nothing changed.
            }
            break;
          case "rename":
            store.renameQuestion(step.sid, step.from, step.to);
            quiet.add(step.sid);
            break;
          case "close":
            store.closeQuestion(step.sid, step.id);
            break;
          case "closeSid":
            store.close(step.sid);
            quiet.delete(step.sid);
            break;
          case "open":
            store.open(step.sid);
            break;
        }
        // The host commits every sid a step touched; committing all of them reads what each one
        // publishes now.
        for (const id of SIDS) {
          if (!store.has(id)) continue;
          const before = store.snapshot(id);
          store.commit(id);
          const published = store.snapshot(id)!;
          if (published !== before) quiet.delete(id);
          if (quiet.has(id)) continue;
          expect(published).toStrictEqual(fresh(store, id));
        }
      }
    }),
    { numRuns },
  );
});
