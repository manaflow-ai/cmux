import { expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "./model";
import { drewThoughts, liveThought, paneShowsThoughts, thoughtOnly } from "./liveThought";
import { markOneRowChange } from "./rowChanges";
import { WORKED, turnHeaderId, turnView } from "./conversation/turns";

const snapshot = (rows: AcpmuxRow[]): AcpmuxSnapshot => ({ rows }) as AcpmuxSnapshot;

const row = (id: string, thought: AcpmuxActivity, version: number): AcpmuxRow => ({
  id,
  version,
  at: 1,
  kind: "activity",
  items: [thought],
  streaming: true,
});

test("thought fast path accepts an equivalent shaped transcript item", () => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: "Read the helper", endedAt: 3 };
  const previousRow = row("activity-shaped", beforeThought, 1);
  const nextRow = row("activity-shaped", afterThought, 2);
  const previous = snapshot([previousRow]);
  const next = snapshot([nextRow]);
  markOneRowChange(next.rows, previous.rows, 0);

  // `withoutQuietThoughts`/`turns.ts` may hand the transcript a value-equivalent clone.
  drewThoughts([row("activity-shaped", { ...beforeThought }, 9)]);

  expect(thoughtOnly(previous, next)).toEqual({ id: nextRow.id, before: beforeThought, after: afterThought });
});

test("thought fast path accepts a value-equivalent settled projection", () => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: "Read the helper", endedAt: 3 };
  const previous = {
    ...snapshot([row("settled-projection", beforeThought, 1)]),
    settled: { lastSeq: 9, forkSeqs: [4, 7] },
  };
  const next = {
    ...snapshot([row("settled-projection", afterThought, 2)]),
    settled: { lastSeq: 9, forkSeqs: [4, 7] },
  };
  markOneRowChange(next.rows, previous.rows, 0);
  drewThoughts([row("settled-projection", { ...beforeThought }, 9)]);

  expect(thoughtOnly(previous, next)).toEqual({ id: next.rows[0]!.id, before: beforeThought, after: afterThought });
});

test("thought fast path keeps the baseline after a shaped first update", () => {
  const first: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const second: AcpmuxActivity = { ...first, text: "Read the helper", endedAt: 3 };
  const third: AcpmuxActivity = { ...second, text: "Read the helper before editing", endedAt: 4 };
  const previous = snapshot([row("activity-shaped-next", first, 1)]);
  const next = snapshot([row("activity-shaped-next", second, 2)]);
  markOneRowChange(next.rows, previous.rows, 0);
  drewThoughts([row("activity-shaped-next", { ...first }, 9)]);

  const change = thoughtOnly(previous, next);
  expect(change).toBeDefined();
  liveThought.set(change!.id, change!.before, change!.after);

  const later = snapshot([row("activity-shaped-next", third, 3)]);
  markOneRowChange(later.rows, next.rows, 0);
  expect(thoughtOnly(next, later)).toEqual({ id: next.rows[0]!.id, before: second, after: third });
});

test("thought fast path rejects a shaped item with different text", () => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: "Read the helper", endedAt: 3 };
  const previous = snapshot([row("activity-shaped-different", beforeThought, 1)]);
  const next = snapshot([row("activity-shaped-different", afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 0);
  drewThoughts([row("activity-shaped-different", { ...beforeThought, text: "Merged earlier thought\n\nRead" }, 9)]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

const prompt: AcpmuxRow = { id: "user-1", version: 1, at: 1, kind: "user" };
const header = (foldOpen: boolean): AcpmuxRow => ({
  id: "worked-user-1",
  version: 1,
  at: 1,
  kind: "worked",
  turnPhase: "running",
  foldOpen,
});
const line: AcpmuxRow = { id: "thinking-live", version: 1, at: 1, kind: "thinking" };

const hiddenChange = (tail: AcpmuxRow[] = []) => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: "Read the helper", endedAt: 3 };
  const previous = snapshot([prompt, row("activity-folded", beforeThought, 1), ...tail]);
  const next = snapshot([prompt, row("activity-folded", afterThought, 2), ...tail]);
  markOneRowChange(next.rows, previous.rows, 1);
  return { previous, next, beforeThought, afterThought };
};

test("thought fast path takes a thought the running turn's closed Working for hides", () => {
  const { previous, next, beforeThought, afterThought } = hiddenChange();
  drewThoughts([prompt, header(false), line]);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-folded", before: beforeThought, after: afterThought });
});

test("thought fast path draws the pane for a hidden thought once the fold is open", () => {
  const { previous, next } = hiddenChange();
  drewThoughts([prompt, header(true), line]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path keeps a quiet hidden thought under a closed Working for with nothing to open", () => {
  const { previous, next, beforeThought, afterThought } = hiddenChange();
  drewThoughts([prompt, { ...header(false), foldEmpty: true }, line]);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-folded", before: beforeThought, after: afterThought });
});

test("thought fast path draws the pane once a hidden thought gives an empty Working for work to open", () => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  // Long enough that it is no longer quiet (thoughts.ts `isQuietThought`): the fold now holds it.
  const afterThought: AcpmuxActivity = { ...beforeThought, text: `Read ${"the helper ".repeat(20)}`, endedAt: 3 };
  const previous = snapshot([prompt, row("activity-folded", beforeThought, 1)]);
  const next = snapshot([prompt, row("activity-folded", afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  drewThoughts([prompt, { ...header(false), foldEmpty: true }, line]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path keeps the chunks after a thought left the quiet rule on its row, under a fold still marked empty", () => {
  // The header can stay `foldEmpty` after the pane drew for the crossing chunk; the next chunks of a
  // thought already past the rule change nothing the header shows, so they draw no pane each.
  const beforeThought: AcpmuxActivity = {
    kind: "thought",
    text: `Read ${"the helper ".repeat(20)}`,
    startedAt: 1,
    endedAt: 2,
  };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: `${beforeThought.text} and its test`, endedAt: 3 };
  const previous = snapshot([prompt, row("activity-folded", beforeThought, 1)]);
  const next = snapshot([prompt, row("activity-folded", afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  drewThoughts([prompt, { ...header(false), foldEmpty: true }, line]);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-folded", before: beforeThought, after: afterThought });
});

test("thought fast path keeps a thought the open read found under an empty Working for", () => {
  // A chat opened while a thought streams: the open read marks it (`readAtOpen`), and the running turn
  // leaves it out until the turn ends (turns.ts `withoutReadWork`), however long it grows. Its fold
  // stays empty, so its chunks give the header nothing to open: each drew the whole pane, about one a
  // chunk (agent-pane-stream-renders.test.ts thought case, 92 to 115 pane renders a run).
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: `Read ${"the helper ".repeat(20)}`, endedAt: 3_000 };
  const read = (thought: AcpmuxActivity, version: number): AcpmuxRow => ({
    ...row("activity-read", thought, version),
    readAtOpen: 1,
  });
  const previous = snapshot([prompt, read(beforeThought, 1)]);
  const next = snapshot([prompt, read(afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  const shaped = turnView(next.rows, new Set(), { now: 5_000, working: true });
  const running = shaped.find((shapedRow) => shapedRow.kind === WORKED && shapedRow.turnPhase === "running")!;
  expect(running.foldEmpty).toBe(true);
  expect(shaped.some((shapedRow) => shapedRow.id === "activity-read")).toBe(false);
  drewThoughts(shaped);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-read", before: beforeThought, after: afterThought });
});

test("thought fast path draws the pane for a hidden row of an earlier turn", () => {
  const steer: AcpmuxRow = { id: "user-2", version: 1, at: 2, kind: "user" };
  const { previous, next } = hiddenChange([steer]);
  drewThoughts([prompt, header(false), line]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path draws the pane for a row the closed fold still draws with an older thought", () => {
  const { previous, next } = hiddenChange();
  const stale: AcpmuxActivity = { kind: "thought", text: "Re", startedAt: 1, endedAt: 1 };
  drewThoughts([prompt, header(false), row("activity-folded", stale, 9), line]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path keeps a thought the open read found with the running fold open", () => {
  // The open read marks a streaming thought (`readAtOpen`); with the fold open the running turn still
  // leaves it out until the turn ends (turns.ts `withoutReadWork`), so its chunks draw nothing. Each
  // drew the whole pane (`thought:notdrawn`, 581 of 1328 pane renders, replay-under-load RENDERS=1).
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: `Read ${"the helper ".repeat(20)}`, endedAt: 3_000 };
  const read = (thought: AcpmuxActivity, version: number): AcpmuxRow => ({
    ...row("activity-read-open", thought, version),
    readAtOpen: 1,
  });
  const previous = snapshot([prompt, read(beforeThought, 1)]);
  const next = snapshot([prompt, read(afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  drewThoughts([prompt, header(true), line]);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-read-open", before: beforeThought, after: afterThought });
});

test("thought fast path still redraws an open-turn thought the transcript should draw but did not", () => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Read", startedAt: 1, endedAt: 2 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: `Read ${"the helper ".repeat(20)}`, endedAt: 3_000 };
  const previous = snapshot([prompt, row("activity-unread", beforeThought, 1)]);
  const next = snapshot([prompt, row("activity-unread", afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  drewThoughts([prompt, header(true), line]);

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

// A running row that ran a command and now thinks: the live transcript leaves the thought out while
// it is quiet (turns.ts `codexRuns`, thoughts.ts `isQuietThought`: under 40 characters and a second).
const ran: AcpmuxActivity = {
  kind: "tool",
  text: "",
  startedAt: 1,
  endedAt: 2,
  tool: { id: "call-1", kind: "execute", title: "ls", status: "completed", command: "ls", output: "a" },
} as AcpmuxActivity;
const ranThenThought = (id: string, thought: AcpmuxActivity, version: number): AcpmuxRow => ({
  id,
  version,
  at: 1,
  kind: "activity",
  items: [ran, thought],
  streaming: true,
});
const openFold = new Set([turnHeaderId("user-1")]);
const quietChange = (afterText: string, afterEnd: number) => {
  const beforeThought: AcpmuxActivity = { kind: "thought", text: "Lo", startedAt: 3, endedAt: 3 };
  const afterThought: AcpmuxActivity = { ...beforeThought, text: afterText, endedAt: afterEnd };
  const previous = snapshot([prompt, ranThenThought("activity-ran", beforeThought, 1)]);
  const next = snapshot([prompt, ranThenThought("activity-ran", afterThought, 2)]);
  markOneRowChange(next.rows, previous.rows, 1);
  return { previous, next, beforeThought, afterThought };
};

test("thought fast path keeps a quiet thought the running row leaves out after its call", () => {
  // Each chunk of such a thought drew the whole pane: 490 of 1188 pane renders a replay window under
  // load (bench replay-under-load RENDERS=1 on a fleet Mac, `thought:notdrawn(activity:tool:execute…)`).
  const { previous, next, beforeThought, afterThought } = quietChange("Looking at", 50);
  const shaped = turnView(previous.rows, openFold, { now: 100, working: true });
  const drawnRow = shaped.find((shapedRow) => shapedRow.id === "activity-ran");
  expect(drawnRow?.items?.includes(beforeThought)).toBe(false);
  expect(drawnRow?.items?.at(-1)?.tool?.kind).toBe("execute");
  drewThoughts(shaped);

  expect(thoughtOnly(previous, next)).toEqual({ id: "activity-ran", before: beforeThought, after: afterThought });
});

test("thought fast path draws the pane once the left-out thought is no longer quiet", () => {
  const { previous, next } = quietChange(`Looking ${"at the helper ".repeat(5)}`, 50);
  drewThoughts(turnView(previous.rows, openFold, { now: 100, working: true }));

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path draws the pane once the left-out thought has run a second", () => {
  const { previous, next } = quietChange("Looking at", 1_500);
  drewThoughts(turnView(previous.rows, openFold, { now: 2_000, working: true }));

  expect(thoughtOnly(previous, next)).toBeUndefined();
});

// A self-run turn's thoughts after the prompt's turn ended, at the Normal level (no thoughts drawn):
// the pane's rows leave each one out (thoughts.ts `withoutThoughts`), so its chunks draw nothing. Each
// drew the whole pane: 517 of 1149 pane renders a replay window under load (replay-under-load
// RENDERS=1, `thought:notdrawn(activity:tool:execute…)`).
const hiddenLevelChange = (live: boolean | undefined, working: boolean) => {
  const beforeThought: AcpmuxActivity = {
    kind: "thought",
    text: `Check ${"the logs ".repeat(10)}`,
    startedAt: 3,
    endedAt: 3_000,
  };
  const afterThought: AcpmuxActivity = {
    ...beforeThought,
    text: `${beforeThought.text} again`,
    endedAt: 3_500,
  };
  const at = (thought: AcpmuxActivity, version: number): AcpmuxRow => ({
    ...ranThenThought("activity-bg", thought, version),
    ...(live !== undefined && { live }),
  });
  const previous = {
    ...snapshot([prompt, at(beforeThought, 1)]),
    isWorking: working,
  };
  const next = {
    ...snapshot([prompt, at(afterThought, 2)]),
    isWorking: working,
  };
  markOneRowChange(next.rows, previous.rows, 1);
  // The transcript drew the row's call alone.
  drewThoughts([prompt, { ...at(beforeThought, 1), items: [ran] }]);
  return { previous, next, beforeThought, afterThought };
};

test("thought fast path keeps a thought the Normal level leaves out of an idle chat", () => {
  paneShowsThoughts(false);
  try {
    const { previous, next, beforeThought, afterThought } = hiddenLevelChange(undefined, false);
    expect(thoughtOnly(previous, next)).toEqual({
      id: "activity-bg",
      before: beforeThought,
      after: afterThought,
    });
  } finally {
    paneShowsThoughts(true);
  }
});

test("thought fast path draws the pane for a left-out thought at a level that draws thoughts", () => {
  paneShowsThoughts(true);
  const { previous, next } = hiddenLevelChange(undefined, false);
  expect(thoughtOnly(previous, next)).toBeUndefined();
});

test("thought fast path draws the pane for a thought Normal keeps streaming", () => {
  paneShowsThoughts(false);
  try {
    expect(thoughtOnly(hiddenLevelChange(true, false).previous, hiddenLevelChange(true, false).next)).toBeUndefined();
    const working = hiddenLevelChange(undefined, true);
    expect(thoughtOnly(working.previous, working.next)).toBeUndefined();
  } finally {
    paneShowsThoughts(true);
  }
});
