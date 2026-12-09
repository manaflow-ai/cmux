import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { PromptHeads } from "../promptHeads";
import { KeepFrom, type ListShown, SeenRows, olderTurnsLeft } from "./useListClient";

const row = (id: string, more: Partial<AcpmuxRow> = {}) =>
  ({ id, kind: "user", version: 1, text: id, ...more }) as AcpmuxRow;
const rows = ["a", "b", "c", "d"].map((id, index) => row(id, { at: 100 + index }));
const shown = (first: number, last: number, of = rows, sessionId: string | undefined = "chat"): ListShown => ({
  first,
  last,
  rows: of,
  sessionId,
});

describe("the rows on screen", () => {
  test("are told once per range, with none of the rows off screen", () => {
    const seen = new SeenRows();
    expect(seen.next(shown(1, 3))?.map((each) => each.id)).toEqual(["b", "c"]);
    expect(seen.next(shown(1, 3))).toBeUndefined();
    expect(seen.next(shown(1, 4))?.map((each) => each.id)).toEqual(["b", "c", "d"]);
  });

  test("the same range of other rows, or of another chat, is told again", () => {
    const seen = new SeenRows();
    seen.next(shown(0, 2));
    const again = [...rows];
    expect(seen.next(shown(0, 2, again))?.length).toBe(2);
    expect(seen.next(shown(0, 2, again))).toBeUndefined();
    expect(seen.next(shown(0, 2, again, "other"))?.length).toBe(2);
  });

  test("no view, no chat and an empty range tell nothing", () => {
    const seen = new SeenRows();
    expect(seen.next(undefined)).toBeUndefined();
    expect(seen.next(shown(2, 2))).toBeUndefined();
    expect(seen.next({ first: 0, last: 2, rows, sessionId: undefined })).toBeUndefined();
  });
});

describe("the row to keep from", () => {
  test("is the oldest row on screen while the view follows, told once per row", () => {
    const kept = new KeepFrom();
    expect(kept.next(shown(1, 4), true)?.row?.id).toBe("b");
    expect(kept.next(shown(1, 3), true)).toBeUndefined();
    expect(kept.next(shown(2, 4), true)?.row).toEqual(rows[2]);
  });

  test("is none once the view does not follow, told once", () => {
    const kept = new KeepFrom();
    kept.next(shown(1, 4), true);
    expect(kept.next(shown(1, 4), false)).toEqual({ row: undefined });
    expect(kept.next(shown(0, 4), false)).toBeUndefined();
    expect(kept.next(shown(0, 4), true)?.row?.id).toBe("a");
  });

  test("a view with nothing on screen keeps from no row", () => {
    const kept = new KeepFrom();
    expect(kept.next(undefined, true)).toEqual({ row: undefined });
    expect(kept.next(shown(2, 2), true)).toBeUndefined();
  });
});

describe("older turns left to load", () => {
  const view = { rows, canLoadOlder: true, noOlderTurns: false, earlier: undefined, promptCount: undefined };
  const prompts = PromptHeads.of([{ seq: 1, at: 1, text: "p" }]);

  test("none when nothing older loads, or the history left holds no turn", () => {
    expect(olderTurnsLeft({ ...view, canLoadOlder: false })).toBe(false);
    expect(olderTurnsLeft({ ...view, noOlderTurns: true })).toBe(false);
  });

  test("some when earlier prompts are named, or the count is not known", () => {
    expect(olderTurnsLeft({ ...view, earlier: prompts })).toBe(true);
    expect(olderTurnsLeft(view)).toBe(true);
  });

  test("by the prompt count: the held prompts, without steers and prompts not yet sent", () => {
    expect(olderTurnsLeft({ ...view, promptCount: 4 })).toBe(false);
    expect(olderTurnsLeft({ ...view, promptCount: 5 })).toBe(true);
    const some = [
      row("a"),
      row("s", { steer: "landed" }),
      row("p", { pending: true }),
      row("r", { kind: "assistant" }),
    ];
    expect(olderTurnsLeft({ ...view, rows: some, promptCount: 1 })).toBe(false);
    expect(olderTurnsLeft({ ...view, rows: some, promptCount: 2 })).toBe(true);
  });

  test("a chat too long to count has turns left while older history loads", () => {
    const many = Array.from({ length: 65 }, (_, index) => row(`m${index}`));
    expect(olderTurnsLeft({ ...view, rows: many, promptCount: 65 })).toBe(true);
  });
});
