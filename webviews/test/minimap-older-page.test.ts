// An older page landing above a long chat reads only its own rows and the first kept turn's
// (threadMinimap/model.ts `olderPage`): the turns and ticks are what a whole read gives, and the kept ticks are the same objects.
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { minimapTurns, type MinimapTurns } from "../src/agent-session/acpmux/threadMinimap/model";

let made = 0;
const row = (seq: number, kind: string, text: string): AcpmuxRow => ({
  id: `${kind}-${seq}`,
  version: 1,
  at: seq,
  seq,
  kind,
  text,
});

/// Rows `from` to `to`: a prompt every `every` rows, its reply, then tool rows. `lead` assistant rows first, so a page's last turn runs into them.
function chat(from: number, to: number, every = 4, lead = 0): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let seq = from; seq < from + lead; seq += 1) rows.push(row(seq, "assistant", `still going ${seq}`));
  for (let seq = from + lead; seq < to; seq += 1) {
    const k = (seq - from - lead) % every;
    rows.push(
      k === 0
        ? row(seq, "user", `Prompt ${seq}`)
        : k === 1
          ? row(seq, "assistant", `Reply ${seq}`)
          : row(seq, "tool", `ran ${seq}`),
    );
  }
  made += 1;
  return rows;
}

/// The turns and ticks as plain data, so a read is compared by what it says, not by its objects.
const shape = (read: MinimapTurns) => ({
  turns: read.turns.map(({ index, id, key, prompt, reply, replyAt, from, others, metadata }) => ({
    index,
    id,
    key,
    prompt,
    reply,
    replyAt,
    from,
    others,
    metadata,
  })),
  ticks: read.ticks.map((tick) => ({ ...tick })),
});
/// A read of the same rows, as copies no memo has seen.
const whole = (rows: readonly AcpmuxRow[], session: string) =>
  shape(
    minimapTurns(
      rows.map((r) => ({ ...r })),
      session,
    ),
  );

describe("an older page above the minimap's turns", () => {
  test("reads like the whole chat and keeps the kept ticks", () => {
    const base = chat(1000, 1400);
    const before = minimapTurns(base, "page");
    const rows = [...chat(800, 1000), ...base];
    const after = minimapTurns(rows, "page", before, { base, rows, from: 0 });
    expect(shape(after)).toEqual(whole(rows, "page"));
    // The page's 50 turns come first; every kept tick after the re-read first one is the same object.
    expect(after.ticks.length).toBe(before.ticks.length + 50);
    for (let at = 1; at < before.ticks.length; at += 1) expect(after.ticks[50 + at]).toBe(before.ticks[at]!);
  });

  test("a page whose last turn runs into the rows below it", () => {
    const base = chat(1000, 1400, 4, 3);
    const before = minimapTurns(base, "lead");
    const rows = [...chat(800, 1000), ...base];
    const after = minimapTurns(rows, "lead", before, { base, rows, from: 0 });
    expect(shape(after)).toEqual(whole(rows, "lead"));
  });

  test("pages in a row, then a streamed token, read like the whole chat", () => {
    let rows = chat(2000, 2400);
    let read = minimapTurns(rows, "many");
    for (let page = 1; page <= 4; page += 1) {
      const base = rows;
      rows = [...chat(2000 - page * 200, 2000 - (page - 1) * 200), ...base];
      read = minimapTurns(rows, "many", read, { base, rows, from: 0 });
      expect(shape(read)).toEqual(whole(rows, "many"));
    }
    const last = rows.at(-1)!;
    const base = rows;
    rows = [...rows.slice(0, -1), { ...last, version: 2, text: `${last.text} more` }];
    const streamed = minimapTurns(rows, "many", read, { base, rows, from: rows.length - 1 });
    expect(shape(streamed)).toEqual(whole(rows, "many"));
    // The token re-read only the live turn: the earlier turns are the same objects.
    expect(streamed.turns[0]).toBe(read.turns[0]!);
    expect(made).toBeGreaterThan(0);
  });
});
