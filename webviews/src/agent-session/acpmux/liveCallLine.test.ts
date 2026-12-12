// l10n-allow-file: test fixtures.
// A quiet call under the running turn's closed "Working for" moves only the live line: the pane
// keeps its snapshot and the line hears the call (liveCallLine.ts). Anything the line cannot tell
// from that one call, or a pass that draws the pane's older rows, redraws the pane.
import { afterEach, beforeEach, expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "./model";
import { LIVE_THINKING, WORKED, turnView } from "./conversation/turns";
import {
  callOnly,
  callOnlyMiss,
  drewLiveLine,
  lineCalledNow,
  liveCallLine,
  liveCallLineHeard,
  setLiveLine,
  setOpenRows,
} from "./liveCallLine";
import { drewThoughts } from "./liveThought";
import { markOneRowChange } from "./rowChanges";
import { withoutHeldCalls } from "./conversation/turnEndHold";
import { withSubagentLines, type DoneLineCache } from "./subagents/runningTray";
import { SUBAGENTS, type Subagent } from "./subagents/subagentFold";

const snapshot = (rows: AcpmuxRow[]): AcpmuxSnapshot => ({ rows, connection: "tool_call" }) as AcpmuxSnapshot;

const read = (id: string, status: string, kind = "read"): AcpmuxActivity => ({
  kind: "tool",
  text: `Read src/${id}.ts`,
  tool: {
    id,
    title: `Read src/${id}.ts`,
    kind,
    status,
    locations: [{ path: `/mock/src/${id}.ts` }],
    startedAt: 3_000,
    ...(status === "completed" ? { endedAt: 3_100, output: "export {}" } : {}),
  },
});

const prompt: AcpmuxRow = { id: "p1", version: 1, at: 1_000, kind: "user", text: "Read the helpers" };
const reply: AcpmuxRow = { id: "m1", version: 1, at: 2_000, kind: "assistant", text: "Looking." } as AcpmuxRow;
const work = (version: number, items: AcpmuxActivity[]): AcpmuxRow =>
  ({ id: "a1", version, at: 2_500, kind: "activity", items }) as AcpmuxRow;

const options = { now: 10_000, working: true };

/// The pane draws `snapshot`: the transcript shapes and draws its rows (VirtualTranscript).
function paneDraws(snap: AcpmuxSnapshot, expanded = new Set<string>()): AcpmuxRow[] {
  liveCallLine.redraw(snap);
  return transcriptDraws(snap, expanded);
}

function transcriptDraws(snap: AcpmuxSnapshot, expanded = new Set<string>()): AcpmuxRow[] {
  const view = turnView(snap.rows as AcpmuxRow[], expanded, options);
  drewThoughts(view);
  drewLiveLine(view);
  return view;
}

/// `next` after `previous`, its one changed row at `index`, as the client marks it.
function after(previous: AcpmuxSnapshot, rows: AcpmuxRow[], index: number): AcpmuxSnapshot {
  const next = snapshot(rows);
  markOneRowChange(next.rows, previous.rows, index);
  return next;
}

const line = (rows: readonly AcpmuxRow[]) => rows.find((row) => row.id === LIVE_THINKING);

let flushes = 0;
beforeEach(() => {
  liveCallLine.reset();
  flushes = 0;
  liveCallLine.onFlush(() => (flushes += 1));
});
afterEach(() => {
  liveCallLine.reset();
  drewThoughts(undefined);
});

test("a hidden call's start names it on the line and its end returns the line to Thinking", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  const drawn = paneDraws(first);
  const drawnLine = line(drawn)!;
  expect(drawnLine.doing).toBeUndefined();

  const started = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  const start = callOnly(first, started);
  expect(start).toBeDefined();
  // The line the pane would draw from the newer snapshot, without the pane.
  const fresh = line(turnView(started.rows as AcpmuxRow[], new Set(), options))!;
  expect(start!.line!.doing).toBe(fresh.doing);
  expect(start!.line!.doing).toBeDefined();
  setLiveLine(start!.line!);
  expect(lineCalledNow(drawnLine)).toBe(start!.line!);
  // The transcript draws its rows again (a scroll): the same line, still ahead, no redraw.
  drewLiveLine(drawn);
  expect(flushes).toBe(0);

  const ended = after(started, [prompt, reply, work(3, [read("r1", "completed"), read("r2", "completed")])], 2);
  const end = callOnly(started, ended);
  expect(end).toBeDefined();
  expect(end!.line!.doing).toBeUndefined();
  expect(end!.line!.doing).toBe(line(turnView(ended.rows as AcpmuxRow[], new Set(), options))!.doing);
  setLiveLine(end!.line!);
  expect(lineCalledNow(drawnLine)).toBe(end!.line!);
});

test("an open fold redraws the pane: its rows show the calls", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first, new Set([`${WORKED}-${prompt.id}`]));
  const started = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  expect(callOnly(first, started)).toBeUndefined();
});

test("opening the fold while the line is ahead draws the newest snapshot at once", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first);
  const started = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  setLiveLine(callOnly(first, started)!.line!);
  // The fold opens: the transcript draws the pane's older rows, without r2.
  transcriptDraws(first, new Set([`${WORKED}-${prompt.id}`]));
  expect(flushes).toBe(1);
  // The pane drew the newest; the next call is told from it.
  paneDraws(started);
  expect(lineCalledNow(line(turnView(started.rows as AcpmuxRow[], new Set(), options))!)).toBeDefined();
});

test("a call of an earlier turn, under a later prompt, redraws the pane", () => {
  const later: AcpmuxRow = { id: "p2", version: 1, at: 5_000, kind: "user", text: "And the tests" };
  const first = snapshot([prompt, work(1, [read("r1", "in_progress")]), later]);
  paneDraws(first);
  const ended = after(first, [prompt, work(2, [read("r1", "completed")]), later], 1);
  expect(callOnly(first, ended)).toBeUndefined();
});

test("a stale drawn line redraws the pane", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  transcriptDraws(first);
  // The pane drew another snapshot since the transcript shaped this one.
  liveCallLine.redraw(first);
  const started = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  expect(callOnly(first, started)).toBeUndefined();
  // A snapshot the bypass did not see in between.
  paneDraws(first);
  const other = snapshot(first.rows as AcpmuxRow[]);
  expect(callOnly(other, after(other, started.rows as AcpmuxRow[], 2))).toBeUndefined();
});

test("a call the line does not draw alone (a shell, an edit) redraws the pane", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first);
  const shell = after(
    first,
    [prompt, reply, work(2, [read("r1", "completed"), read("s1", "in_progress", "execute")])],
    2,
  );
  expect(callOnly(first, shell)).toBeUndefined();
  const edit = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("e1", "in_progress", "edit")])], 2);
  expect(callOnly(first, edit)).toBeUndefined();
});

test("another bypass between calls moves the turn's rows on with it", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first);
  const replied = after(first, [prompt, { ...reply, version: 2, text: "Looking now." }, first.rows[2]!], 1);
  liveCallLine.follow(first, replied);
  const started = after(
    replied,
    [prompt, replied.rows[1]!, work(2, [read("r1", "completed"), read("r2", "in_progress")])],
    2,
  );
  const start = callOnly(replied, started);
  expect(start).toBeDefined();
  expect(start!.line!.doing).toBe(line(turnView(started.rows as AcpmuxRow[], new Set(), options))!.doing);
});

test("the activity row's own running flag and call count move with its calls, as the client sends them", () => {
  const counted = (version: number, items: AcpmuxActivity[]): AcpmuxRow =>
    ({
      ...work(version, items),
      toolCount: items.length,
      streaming: items.some((item) => item.tool?.status !== "completed"),
    }) as AcpmuxRow;
  const first = snapshot([prompt, reply, counted(1, [read("r1", "completed")])]);
  paneDraws(first);
  const started = after(first, [prompt, reply, counted(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  const start = callOnly(first, started);
  expect(start).toBeDefined();
  expect(start!.line!.doing).toBe(line(turnView(started.rows as AcpmuxRow[], new Set(), options))!.doing);
  setLiveLine(start!.line!);
  const ended = after(started, [prompt, reply, counted(3, [read("r1", "completed"), read("r2", "completed")])], 2);
  expect(callOnly(started, ended)).toBeDefined();
});

test("a hidden call that leaves the line's look as it is tells the line nothing new", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  const drawnLine = line(paneDraws(first))!;
  const started = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])], 2);
  const start = callOnly(first, started)!;
  let heard = 0;
  const stop = liveCallLineHeard.subscribe(() => (heard += 1));
  try {
    setLiveLine(start.line!);
    expect(heard).toBe(1);
    // The same line at a later version (a call's status only, under one that runs on): no render.
    const same = { ...start.line, version: start.line!.version + 1 } as AcpmuxRow;
    setLiveLine(same);
    expect(heard).toBe(1);
    // The line still reads the newest one at its next render.
    expect(lineCalledNow(drawnLine)).toBe(same);
    // A line that draws differently is heard.
    setLiveLine({ ...same, doing: "Reading src/r9.ts" } as AcpmuxRow);
    expect(heard).toBe(2);
  } finally {
    stop();
  }
});

test("once the pane's readers follow the rows store, a hidden shell's start moves only the line; an edit still redraws", () => {
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first);
  const shell = after(
    first,
    [prompt, reply, work(2, [read("r1", "completed"), read("s1", "in_progress", "execute")])],
    2,
  );
  const start = callOnly(first, shell, true);
  expect(start).toBeDefined();
  expect(start!.line!.doing).toBe(line(turnView(shell.rows as AcpmuxRow[], new Set(), options))!.doing);
  paneDraws(first);
  const edit = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("e1", "in_progress", "edit")])], 2);
  expect(callOnly(first, edit, true)).toBeUndefined();
});

test("with followed readers, a command's end under the turn's open fold moves only the row it changed", () => {
  const expanded = new Set([`${WORKED}-${prompt.id}`]);
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed"), read("s1", "in_progress", "execute")])]);
  const drew = paneDraws(first, expanded);
  const ended = after(
    first,
    [prompt, reply, work(2, [read("r1", "completed"), read("s1", "completed", "execute")])],
    2,
  );
  const call = callOnly(first, ended, true);
  expect(call).toBeDefined();
  const shaped = turnView(ended.rows as AcpmuxRow[], expanded, options);
  expect(call!.rows.length).toBeGreaterThan(0);
  for (const [from, to] of call!.rows) {
    expect(drew).toContain(from);
    expect(to).toEqual(shaped.find((row) => row.id === to.id)!);
  }
  setOpenRows(call!.rows);
  setLiveLine(call!.line!);
  // The transcript told again of the rows it drew keeps them: those rows read the newer ones.
  drewLiveLine(drew);
  expect(flushes).toBe(0);
  // A pass that shapes the pane's older rows again draws the newest snapshot at once.
  transcriptDraws(first, expanded);
  expect(flushes).toBe(1);
});

test("with followed readers, a call under the turn's open fold moves only the rows it changed", () => {
  const expanded = new Set([`${WORKED}-${prompt.id}`]);
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  const drew = paneDraws(first, expanded);
  const ended = after(first, [prompt, reply, work(2, [read("r1", "completed"), read("r2", "completed")])], 2);
  const call = callOnly(first, ended, true);
  const shaped = turnView(ended.rows as AcpmuxRow[], expanded, options);
  if (!call) {
    // The call drew a row of its own: the turn's rows change in number, so the pane draws them.
    expect(shaped.length).not.toBe(drew.length);
    return;
  }
  for (const [from, to] of call.rows) {
    expect(drew).toContain(from);
    expect(shaped.find((row) => row.id === to.id)).toEqual(to);
  }
  expect(call.rows.length).toBeGreaterThan(0);
  // Unfollowed readers still redraw the pane for it.
  paneDraws(first, expanded);
  expect(callOnly(first, ended)).toBeUndefined();
});

test("with followed readers, a call into the last turn after it ended moves only the rows it changed", () => {
  // The chat is not working: the turn's own pass notes its idle shape (turns.ts `shapedTurn`). Before,
  // the bypass compared the turn's last running shape and each call redrew the pane.
  const idle = { now: 10_000, working: false };
  const summary = {
    id: "s1",
    version: 1,
    at: 2_400,
    kind: "turnSummary",
    status: "completed",
    durationMs: 1_400,
  } as AcpmuxRow;
  const late = (version: number, items: AcpmuxActivity[]): AcpmuxRow =>
    ({ id: "a2", version, at: 3_000, kind: "activity", items }) as AcpmuxRow;
  const expanded = new Set<string>();
  const first = snapshot([prompt, reply, summary, late(1, [read("r1", "in_progress", "execute")])]);
  liveCallLine.redraw(first);
  const drew = turnView(first.rows as AcpmuxRow[], expanded, idle);
  drewThoughts(drew);
  drewLiveLine(drew);
  const ended = after(first, [prompt, reply, summary, late(2, [read("r1", "completed", "execute")])], 3);
  const call = callOnly(first, ended, true);
  expect(call).toBeDefined();
  expect(call!.line).toBeUndefined();
  const shaped = turnView(ended.rows as AcpmuxRow[], expanded, idle);
  for (const [from, to] of call!.rows) {
    expect(drew).toContain(from);
    expect(shaped.find((row) => row.id === to.id)).toEqual(to);
  }
});

test("with followed readers, a call into an ended turn whose open fold draws a reply twice moves only the rows it changed", () => {
  // The agent wrote the answer under one id twice (a part, then the whole): opened, the fold holds the
  // earlier one (`settled`, `foldedReply`) and the answer draws beside it, both by that id. Before, the
  // transcript's rows kept one row an id and the bypass let the turn go, so each call redrew the pane
  // (replay-under-load RENDERS=1, `drewShaped/differs:assistant@settled-,foldedReply-`).
  const idle = { now: 10_000, working: false };
  const run = (id: string, at: number) =>
    ({ id, version: 1, at, kind: "activity", items: [read(`${id}r`, "completed")] }) as AcpmuxRow;
  const part = { id: "m2", version: 1, at: 3_000, kind: "assistant", text: "Done part." } as AcpmuxRow;
  const whole = { id: "m2", version: 2, at: 5_000, kind: "assistant", text: "Done." } as AcpmuxRow;
  const summary = {
    id: "s1",
    version: 1,
    at: 6_000,
    kind: "turnSummary",
    status: "completed",
    durationMs: 5_000,
  } as AcpmuxRow;
  const late = (version: number, items: AcpmuxActivity[]): AcpmuxRow =>
    ({ id: "a3", version, at: 7_000, kind: "activity", items }) as AcpmuxRow;
  const expanded = new Set([`${WORKED}-${prompt.id}`]);
  const turn = [prompt, run("a1", 2_000), part, run("a2", 4_000), whole, summary];
  const first = snapshot([...turn, late(1, [read("r1", "in_progress", "execute")])]);
  liveCallLine.redraw(first);
  const drew = turnView(first.rows as AcpmuxRow[], expanded, idle);
  expect(drew.filter((row) => row.id === "m2")).toHaveLength(2);
  drewThoughts(drew);
  drewLiveLine(drew);
  const ended = after(first, [...turn, late(2, [read("r1", "completed", "execute")])], turn.length);
  const call = callOnly(first, ended, true);
  expect(call).toBeDefined();
  const shaped = turnView(ended.rows as AcpmuxRow[], expanded, idle);
  for (const [from, to] of call!.rows) {
    expect(drew).toContain(from);
    expect(shaped.find((row) => row.id === to.id)).toEqual(to);
  }
});

/// A running turn that started a subagent: its group draws as a start line and, the agent done, a
/// done line (runningTray.ts `withSubagentLines`), so the transcript's rows are not all the snapshot's.
const helper = (state: Subagent["state"]): Subagent => ({
  id: "chat/toolu_helper",
  parent: null,
  name: "general-purpose",
  task: "Look around",
  state,
  startedAt: 1_500,
  ...(state === "completed" ? { endedAt: 1_800 } : {}),
});
const group = (state: Subagent["state"]): AcpmuxRow =>
  ({
    id: "g1",
    version: state === "completed" ? 2 : 1,
    at: 1_500,
    kind: SUBAGENTS,
    subagents: [helper(state)],
  }) as AcpmuxRow;

/// The pane draws `snap` as the chat does: its subagent lines first, its held calls left out
/// (pane/useTurnActions.ts), then the turns.
function chatDraws(snap: AcpmuxSnapshot, cache: DoneLineCache, held: ReadonlySet<string> = new Set()): AcpmuxRow[] {
  liveCallLine.redraw(snap);
  const view = turnView(withoutHeldCalls(withSubagentLines(snap.rows, cache), held) as AcpmuxRow[], new Set(), options);
  drewThoughts(view);
  drewLiveLine(view);
  return view;
}

test("a hidden call of a running turn with a subagent's start and done lines moves only the line", () => {
  // Before, the start and done lines were rows of no snapshot, so the turn never counted as the
  // pane's own and each call redrew the pane (replay-under-load RENDERS=1, `nodrawn(open:open:turnOf)`).
  const cache: DoneLineCache = new Map();
  const first = snapshot([prompt, group("completed"), reply, work(1, [read("r1", "completed")])]);
  const drawn = chatDraws(first, cache);
  expect(drawn.some((row) => row.kind === "subagentStarted")).toBe(true);
  expect(drawn.some((row) => row.kind === "subagentDone")).toBe(true);
  const rows = [prompt, group("completed"), reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])];
  rows[1] = first.rows[1]!;
  const started = after(first, rows, 3);
  const start = callOnly(first, started);
  expect(start).toBeDefined();
  const fresh = line(turnView(withSubagentLines(started.rows, cache) as AcpmuxRow[], new Set(), options))!;
  expect(start!.line!.doing).toBe(fresh.doing);
});

test("a hidden call of a running turn with a held call moves only the line", () => {
  // The line let go of a call and holds it out of its run: the run draws a copy of its row
  // (turnEndHold.ts `withoutHeldCalls`), which stands for the row the snapshot has.
  const cache: DoneLineCache = new Map();
  const shell = read("s1", "in_progress", "execute");
  const held = new Set(["s1"]);
  const other = (version: number, items: AcpmuxActivity[]): AcpmuxRow =>
    ({ id: "a2", version, at: 2_700, kind: "activity", items }) as AcpmuxRow;
  const ran = {
    id: "a0",
    version: 1,
    at: 1_900,
    kind: "activity",
    items: [read("r0", "completed"), shell],
  } as AcpmuxRow;
  const first = snapshot([prompt, ran, reply, other(1, [read("r1", "completed")])]);
  chatDraws(first, cache, held);
  const started = after(first, [prompt, ran, reply, other(2, [read("r1", "completed"), read("r2", "in_progress")])], 3);
  expect(callOnly(first, started)).toBeDefined();
});

test("a subagent group's change under a turn that draws its lines lets the turn go", () => {
  const cache: DoneLineCache = new Map();
  const first = snapshot([prompt, group("running"), reply, work(1, [read("r1", "completed")])]);
  chatDraws(first, cache);
  // Another bypass moved the group on (the agent ended): its lines are older than the snapshot's.
  const moved = after(first, [prompt, group("completed"), reply, first.rows[3]!], 1);
  liveCallLine.follow(first, moved);
  const started = after(
    moved,
    [prompt, moved.rows[1]!, reply, work(2, [read("r1", "completed"), read("r2", "in_progress")])],
    3,
  );
  expect(callOnly(moved, started)).toBeUndefined();
  expect(callOnlyMiss()).toContain("follow-copied");
});

test("after a bypass let the turn go, a pass that drew the bypassed rows makes them the pane's own again", () => {
  // The transcript's next pass drew the rows the bypasses moved on (a thought's row reads its own
  // store), not the redraw's. Before, the turn was checked against the redraw's rows only, found its
  // activity row stale, and each later call redrew the pane (replay-under-load RENDERS=1,
  // `nodrawn(open:open:turnOf/user:activity:own:stale)`).
  const first = snapshot([prompt, reply, work(1, [read("r1", "completed")])]);
  paneDraws(first);
  const later = { ...reply, version: 2, text: "Looking closer." } as AcpmuxRow;
  const moved = snapshot([prompt, later, work(2, [read("r1", "completed"), read("r2", "completed")])]);
  liveCallLine.follow(first, moved);
  transcriptDraws(moved);
  const started = after(
    moved,
    [prompt, later, work(3, [read("r1", "completed"), read("r2", "completed"), read("r3", "in_progress")])],
    2,
  );
  expect(callOnly(moved, started)).toBeDefined();
});
