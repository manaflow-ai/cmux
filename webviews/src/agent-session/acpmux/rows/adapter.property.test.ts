// Invalidation property for the ChatAdapter caches (#83585 reuses a whole projection while the
// snapshot keeps its `rows` and `apart` arrays; the per-row cache keeps an unchanged row's view rows):
// after ANY sequence of windows, row ops, patches, streamed text, queue and harness changes, the kept
// adapter's view deep-equals a fresh adapter's view of the same snapshot, and the projection's array
// is reused only when the snapshot's row arrays are.
//
// Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".
// FC_NUM_RUNS raises the run count (PR CI: 200; the scheduled job sets more).
import { expect, test } from "bun:test";
import fc from "fast-check";
import { adaptChat, ChatAdapter, type AdaptedChat, type ChatRowsContext } from "./adapter";
import { ChatRowStore, type ChatRowsSnapshot } from "./store";
import type { ChatQueueItem, ChatRow } from "./wire";

const numRuns = Number(process.env.FC_NUM_RUNS ?? 200) || 200;
const SID = "c";

const rowId = fc.integer({ min: 1, max: 12 });
const chatRow: fc.Arbitrary<ChatRow> = fc
  .record({
    id: rowId,
    rev: fc.integer({ min: 1, max: 4 }),
    kind: fc.constantFrom("text", "notice", "user", "group"),
    turn: fc.constantFrom(undefined, 1, 2),
    group: fc.constantFrom(undefined, 1, 2, 3),
    open: fc.boolean(),
    text: fc.constantFrom("a", "b", "edited"),
  })
  .map(({ id, rev, kind, turn, group, open, text }) => {
    const row: ChatRow = { id, rev, kind, at: 1794480726 + id, open, body: { text }, est: 1 };
    if (turn !== undefined) row.turn = turn;
    if (group !== undefined && group !== id) row.group = group;
    return row;
  });
const queueItem: fc.Arbitrary<ChatQueueItem> = fc.record({
  id: fc.constantFrom("p1", "p2"),
  text: fc.constantFrom("short", "cut"),
  len: fc.constant(5),
  at: fc.constant(1),
});

type Step =
  | { kind: "window"; rows: ChatRow[]; hasBefore: boolean; hasAfter: boolean; replaces: boolean }
  | { kind: "row"; row: ChatRow }
  | { kind: "patch"; row: ChatRow }
  | { kind: "text"; rowId: number; text: string }
  | { kind: "queue"; entry?: ChatQueueItem; removed?: string }
  | { kind: "page"; rows: ChatRow[]; hasBefore: boolean }
  | { kind: "harness"; harness: string | undefined }
  | { kind: "same" };

const step: fc.Arbitrary<Step> = fc.oneof(
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("window" as const),
      rows: fc.uniqueArray(chatRow, { selector: (row) => row.id, maxLength: 8 }),
      hasBefore: fc.boolean(),
      hasAfter: fc.boolean(),
      replaces: fc.boolean(),
    }),
  },
  { weight: 4, arbitrary: fc.record({ kind: fc.constant("row" as const), row: chatRow }) },
  { weight: 3, arbitrary: fc.record({ kind: fc.constant("patch" as const), row: chatRow }) },
  { weight: 3, arbitrary: fc.record({ kind: fc.constant("text" as const), rowId, text: fc.constantFrom("x", "y") }) },
  {
    weight: 3,
    arbitrary: fc.record(
      { kind: fc.constant("queue" as const), entry: queueItem, removed: fc.constantFrom("p1", "p2") },
      { requiredKeys: ["kind"] },
    ),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("page" as const),
      rows: fc.uniqueArray(chatRow, { selector: (row) => row.id, maxLength: 4 }),
      hasBefore: fc.boolean(),
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("harness" as const),
      harness: fc.constantFrom(undefined, "claude", "codex"),
    }),
  },
  { weight: 2, arbitrary: fc.constant({ kind: "same" as const }) },
);

let seq = 10;
function changeOf(item: Step, store: ChatRowStore): unknown[] {
  seq += 1;
  switch (item.kind) {
    case "window":
      return [
        {
          kind: "chatWindow",
          replaces: item.replaces,
          window: {
            sid: SID,
            cursor: seq,
            edition: 1,
            rows: [...item.rows].sort((a, b) => a.id - b.id),
            hasBefore: item.hasBefore,
            hasAfter: item.hasAfter,
            queue: { entries: [], count: 0 },
          },
        },
      ];
    case "row":
      return [{ kind: "chatOp", sid: SID, replay: false, op: { op: "row", seq, row: item.row } }];
    case "patch":
      return [{ kind: "chatOp", sid: SID, replay: false, op: { op: "patch", seq, row: item.row } }];
    case "text":
      return [{ kind: "chatOp", sid: SID, replay: false, op: { op: "text", seq, rowId: item.rowId, text: item.text } }];
    case "queue":
      return [
        {
          kind: "chatOp",
          sid: SID,
          replay: false,
          op: {
            op: "queue",
            seq,
            count: 1,
            ...(item.entry ? { entry: item.entry } : {}),
            ...(item.removed ? { removed: item.removed } : {}),
          },
        },
      ];
    case "page": {
      const edge = store.edge(SID, "before");
      if (edge === null) return [];
      store.pageAsked(SID, "before", edge);
      return [
        {
          kind: "chatPage",
          page: {
            sid: SID,
            edition: 1,
            rows: item.rows.filter((row) => row.id < edge).sort((a, b) => a.id - b.id),
            hasBefore: item.hasBefore,
            hasAfter: true,
          },
        },
      ];
    }
    case "harness":
    case "same":
      return [];
  }
}

test("a kept ChatAdapter's view equals a fresh adapter's view of every snapshot", () => {
  fc.assert(
    fc.property(
      fc.array(chatRow, { maxLength: 6 }),
      fc.array(step, { minLength: 1, maxLength: 40 }),
      (first, steps) => {
        const store = new ChatRowStore();
        store.open(SID);
        store.applyBatch([
          {
            kind: "chatWindow",
            replaces: true,
            window: {
              sid: SID,
              cursor: 10,
              edition: 1,
              rows: [...new Map(first.map((row) => [row.id, row])).values()].sort((a, b) => a.id - b.id),
              hasBefore: false,
              hasAfter: false,
              queue: { entries: [], count: 0 },
            },
          },
        ] as never);
        // The page's context reads the harness live (direct.ts), so a kept adapter sees it change.
        let harness: string | undefined;
        const context: ChatRowsContext = {
          sessionId: "s1",
          get harness() {
            return harness;
          },
        };
        const adapter = new ChatAdapter(context);
        let previous: { snapshot: ChatRowsSnapshot; view: AdaptedChat; harness: string | undefined } | undefined;
        for (const item of steps) {
          if (item.kind === "harness") harness = item.harness;
          const changes = changeOf(item, store);
          if (changes.length) store.applyBatch(changes as never);
          const snapshot = store.snapshot(SID)!;
          const view = adapter.adapt(snapshot);
          expect(view).toStrictEqual(adaptChat(snapshot, { sessionId: "s1", harness }));
          if (
            previous &&
            previous.harness === harness &&
            previous.snapshot.rows === snapshot.rows &&
            previous.snapshot.apart === snapshot.apart
          )
            expect(view.rows).toBe(previous.view.rows);
          previous = { snapshot, view, harness };
        }
      },
    ),
    { numRuns },
  );
});
