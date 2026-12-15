import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  filterTurns,
  minimapTurns,
  railShowsOffered,
  type MinimapTurns,
  type RowsChange,
} from "../src/agent-session/acpmux/threadMinimap/model";

// filterTurns and railShowsOffered cache what they read per turns list, so a streamed token rereads only
// the live turn. minimapTurns writes changed turns into a spare list in place, and React can render with
// newer rows, drop that render and render again from the same committed read: the retry rewrites the
// same spare list. Each cache must notice that rewrite and not answer with what the dropped render held.

const user = (id: string, text: string, at: number, fromAgent = false) =>
  ({
    id,
    kind: "user",
    text,
    version: 1,
    at,
    ...(fromAgent ? { incoming: { kind: "message", message: { name: "worker-1" } } } : {}),
  }) as unknown as AcpmuxRow;
const reply = (id: string, text: string, at: number, version = 1) =>
  ({ id, kind: "assistant", text, version, at }) as unknown as AcpmuxRow;
const failed = (id: string, at: number) =>
  ({ id, kind: "turnSummary", failed: true, failure: "boom", version: 1, at }) as unknown as AcpmuxRow;

/// `rows` with its last row replaced by `last`, and the change from `rows`.
function streamed(rows: readonly AcpmuxRow[], last: AcpmuxRow): { rows: AcpmuxRow[]; change: RowsChange } {
  const next = rows.slice();
  next[next.length - 1] = last;
  return { rows: next, change: { base: rows, rows: next, from: next.length - 1 } };
}

/// The turns `filter` keeps, read straight from the ticks.
const expectedKept = (read: MinimapTurns, filter: "mine" | "agents") =>
  read.turns.filter((_, at) => (read.ticks[at]!.others === true) === (filter === "agents"));

function chat(session: string) {
  const rows0 = [
    user("u-0", "mine first", 1),
    reply("a-0", "ok", 2),
    user("u-1", "from worker", 3, true),
    reply("a-1", "a", 4),
  ];
  const read0 = minimapTurns(rows0, session);
  const step1 = streamed(rows0, reply("a-1", "ab", 4, 2));
  const committed = minimapTurns(step1.rows, session, read0, step1.change);
  return { rows: step1.rows, committed };
}

describe("thread minimap filter caches", () => {
  for (const filter of ["agents", "mine"] as const) {
    test(`a dropped render's ${filter} rail is not reused when the retry rewrites the same list`, () => {
      const session = `drop-${filter}`;
      const { rows, committed } = chat(session);
      expect(committed.ticks.some((tick) => tick.others)).toBe(true);
      const shown = filterTurns(committed.turns, committed.ticks, 0, filter);
      expect([...shown.turns]).toEqual(expectedKept(committed, filter));

      // A render with "abc" that React drops.
      const dropped = streamed(rows, reply("a-1", "abc", 4, 3));
      const droppedRead = minimapTurns(dropped.rows, session, committed, dropped.change);
      filterTurns(droppedRead.turns, droppedRead.ticks, 0, filter);

      // The retry from the same committed read, now with the final reply.
      const retry = streamed(rows, reply("a-1", "abcd final", 4, 4));
      const retryRead = minimapTurns(retry.rows, session, committed, retry.change);
      // The precondition the bug needs: the retry wrote into the very list the dropped render returned.
      expect(retryRead.turns).toBe(droppedRead.turns);
      expect(retryRead.ticks).toBe(droppedRead.ticks);

      const filtered = filterTurns(retryRead.turns, retryRead.ticks, 0, filter);
      const want = expectedKept(retryRead, filter);
      expect(filtered.turns.length).toBe(want.length);
      for (let at = 0; at < want.length; at += 1) expect(filtered.turns[at]).toBe(want[at]!);
      if (filter === "agents") expect(JSON.stringify(filtered.turns[0]!.reply)).toContain("abcd final");
    });
  }

  test("a dropped render's offered choices are not reused when the retry rewrites the same list", () => {
    const session = "drop-offered";
    const { rows, committed } = chat(session);
    expect(railShowsOffered(committed.turns, committed.ticks).has("errors")).toBe(false);

    const dropped = streamed(rows, reply("a-1", "abc", 4, 3));
    const droppedRead = minimapTurns(dropped.rows, session, committed, dropped.change);
    expect(railShowsOffered(droppedRead.turns, droppedRead.ticks).has("errors")).toBe(false);

    // The retry's turn ends failed: same turn count, same list object, but now it offers errors.
    const next = [...rows, failed("s-1", 5)];
    const retryRead = minimapTurns(next, session, committed, { base: rows, rows: next, from: rows.length });
    expect(retryRead.turns).toBe(droppedRead.turns);
    expect(railShowsOffered(retryRead.turns, retryRead.ticks).has("errors")).toBe(true);
  });

  test("streamed tokens keep the filtered ticks and the offered set", () => {
    const session = "stream";
    let { rows, committed: read } = chat(session);
    const firstTicks = filterTurns(read.turns, read.ticks, 0, "agents").ticks;
    const firstOffered = railShowsOffered(read.turns, read.ticks);
    for (let token = 0; token < 20; token += 1) {
      const step = streamed(rows, reply("a-1", `ab tok ${token}`, 4, token + 5));
      read = minimapTurns(step.rows, session, read, step.change);
      rows = step.rows;
      const filtered = filterTurns(read.turns, read.ticks, 0, "agents");
      expect(filtered.ticks).toBe(firstTicks);
      expect([...filtered.turns]).toEqual(expectedKept(read, "agents"));
      expect(railShowsOffered(read.turns, read.ticks)).toBe(firstOffered);
    }
  });

  test("railShowsOffered drops choices when the turn list shrinks", () => {
    const rows = [user("u-0", "first", 1), reply("a-0", "ok", 2), user("u-1", "second", 3), failed("s-1", 4)];
    const full = minimapTurns(rows, "shrink-pane");
    expect(railShowsOffered(full.turns, full.ticks).has("errors")).toBe(true);
    const trimmed = minimapTurns(rows.slice(0, 2), "shrink-pane", full);
    expect(railShowsOffered(trimmed.turns, trimmed.ticks).has("errors")).toBe(false);
  });
});
