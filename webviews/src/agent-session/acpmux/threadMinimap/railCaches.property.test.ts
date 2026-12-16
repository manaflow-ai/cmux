// l10n-allow-file: property test fixtures.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import {
  filterTurns,
  minimapTurns,
  railShowsOffered,
  type MinimapTurns,
  type RailFilter,
  type RowsChange,
} from "./model";

// Each cache in model.ts (filterTurns' kept-turn plans, railShowsOffered's runs) must answer exactly
// what a fresh read would, after any sequence of edits: an appended turn, a streamed token (the spare
// list rewritten in place), a render React drops and retries from the same committed read, a filter
// change, and a truncated chat. Two chats interleave so the caches hold more than one entry.
// FC_NUM_RUNS sets the runs (default 200); a failure prints its seed.

const RUNS = Number(process.env.FC_NUM_RUNS ?? 200);
const STEPS = 30;

/// mulberry32: a seeded generator, so a failing seed replays.
function generator(seed: number) {
  let state = seed >>> 0;
  const next = () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  return {
    next,
    int: (n: number) => Math.floor(next() * n),
    pick: <T>(items: readonly T[]) => items[Math.floor(next() * items.length)]!,
  };
}
type Random = ReturnType<typeof generator>;

const FILTERS: readonly RailFilter[] = ["all", "mine", "agents"];

/// The filter's turns and ticks read straight from the lists, as filterTurns did before its caches.
function freshFilter(
  turns: MinimapTurns["turns"],
  ticks: MinimapTurns["ticks"],
  loadedStart: number,
  filter: RailFilter,
) {
  if (filter === "all") return { turns, ticks, loadedStart };
  if (filter === "mine" && !ticks.some((tick) => tick.others)) return { turns, ticks, loadedStart };
  const kept = {
    turns: [] as MinimapTurns["turns"][number][],
    ticks: [] as MinimapTurns["ticks"][number][],
    loadedStart: 0,
  };
  for (let at = 0; at < ticks.length; at += 1) {
    if ((ticks[at]!.others === true) !== (filter === "agents")) continue;
    if (at < loadedStart) kept.loadedStart += 1;
    kept.turns.push(turns[at]!);
    kept.ticks.push(ticks[at]!);
  }
  return kept;
}

/// The cached answers for a read, each against a fresh one.
function check(read: MinimapTurns, random: Random, where: string) {
  const order = [...FILTERS].sort(() => random.next() - 0.5);
  for (const filter of order) {
    const loadedStart = random.int(3);
    const cached = filterTurns(read.turns, read.ticks, loadedStart, filter);
    const fresh = freshFilter(read.turns, read.ticks, loadedStart, filter);
    expect({ where, filter, length: cached.turns.length }).toEqual({ where, filter, length: fresh.turns.length });
    for (let at = 0; at < fresh.turns.length; at += 1)
      if (cached.turns[at] !== fresh.turns[at])
        expect({ where, filter, at, turn: cached.turns[at] }).toEqual({ where, filter, at, turn: fresh.turns[at] });
    expect([...cached.ticks]).toEqual([...fresh.ticks]);
    expect(cached.loadedStart).toBe(fresh.loadedStart);
  }
  const offered = [...railShowsOffered(read.turns, read.ticks)].sort();
  // Copies carry no history in any cache: railShowsOffered reads them whole.
  const fresh = [...railShowsOffered(read.turns.slice(), read.ticks.slice())].sort();
  expect({ where, offered }).toEqual({ where, offered: fresh });
}

type Chat = { session: string; rows: AcpmuxRow[]; read: MinimapTurns; serial: number };

function rowsOf(chat: Chat, random: Random, turns: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let at = 0; at < turns; at += 1) rows.push(...turnRows(chat, random));
  return rows;
}

function turnRows(chat: Chat, random: Random): AcpmuxRow[] {
  const n = (chat.serial += 1);
  const others = random.next() < 0.3;
  const rows = [
    {
      id: `u-${n}`,
      kind: "user",
      text: `prompt ${n}`,
      version: 1,
      at: n * 10,
      ...(others ? { incoming: { kind: "message", message: { name: "worker-1" } } } : {}),
    } as unknown as AcpmuxRow,
    { id: `a-${n}`, kind: "assistant", text: "r", version: 1, at: n * 10 + 1 } as unknown as AcpmuxRow,
  ];
  if (random.next() < 0.15)
    rows.push({
      id: `s-${n}`,
      kind: "turnSummary",
      failed: true,
      failure: "boom",
      version: 1,
      at: n * 10 + 2,
    } as unknown as AcpmuxRow);
  return rows;
}

/// The rows after one random edit, and the change from the committed rows when it is one.
function edit(chat: Chat, random: Random): { rows: AcpmuxRow[]; change?: RowsChange; kind: string } {
  const rows = chat.rows;
  const kind = random.pick(["append", "token", "token", "token", "truncate", "fail"]);
  if (kind === "append" || rows.length === 0) {
    const next = [...rows, ...turnRows(chat, random)];
    return { rows: next, change: { base: rows, rows: next, from: rows.length }, kind: "append" };
  }
  if (kind === "truncate") return { rows: rows.slice(0, random.int(rows.length)), kind };
  if (kind === "fail") {
    const next = [
      ...rows,
      {
        id: `s-x${(chat.serial += 1)}`,
        kind: "turnSummary",
        failed: true,
        failure: "late",
        version: 1,
        at: chat.serial * 10,
      } as unknown as AcpmuxRow,
    ];
    return { rows: next, change: { base: rows, rows: next, from: rows.length }, kind };
  }
  // A streamed token into a reply: the last one mostly, sometimes an earlier one.
  const replies = rows.flatMap((row, at) => (row.kind === "assistant" ? [at] : []));
  if (replies.length === 0) return { rows: rows.slice(0, 0), kind: "truncate" };
  const at = random.next() < 0.8 ? replies[replies.length - 1]! : random.pick(replies);
  const row = rows[at] as AcpmuxRow & { text: string; version: number };
  const next = rows.slice();
  next[at] = {
    ...row,
    text: `${row.text}${random.pick(["a", "b", " c", "\n\nd"])}`,
    version: row.version + 1,
  } as AcpmuxRow;
  return { rows: next, change: { base: rows, rows: next, from: at }, kind: "token" };
}

function newChat(session: string, random: Random): Chat {
  const chat: Chat = { session, rows: [], read: undefined as unknown as MinimapTurns, serial: 0 };
  chat.rows = rowsOf(chat, random, 1 + random.int(12));
  chat.read = minimapTurns(chat.rows, session);
  return chat;
}

test("rail caches answer like a fresh read after any edits, dropped renders and filter changes", () => {
  for (let run = 0; run < RUNS; run += 1) {
    const seed = 0x5eed0000 + run;
    const random = generator(seed);
    const chats = [newChat(`p${seed}-a`, random), newChat(`p${seed}-b`, random)];
    for (const chat of chats) check(chat.read, random, `seed ${seed} start`);
    for (let step = 0; step < STEPS; step += 1) {
      const chat = random.pick(chats);
      const where = `seed ${seed} step ${step} ${chat.session}`;
      if (random.next() < 0.3) {
        // A render React drops, then the retry from the same committed read.
        const dropped = edit(chat, random);
        const droppedRead = minimapTurns(dropped.rows, chat.session, chat.read, dropped.change);
        check(droppedRead, random, `${where} dropped ${dropped.kind}`);
      }
      const next = edit(chat, random);
      const read = minimapTurns(next.rows, chat.session, chat.read, next.change);
      check(read, random, `${where} ${next.kind}`);
      // A filter change, or a rerender with the same read: asked again.
      if (random.next() < 0.3) check(read, random, `${where} again`);
      chat.rows = next.rows;
      chat.read = read;
    }
  }
});
