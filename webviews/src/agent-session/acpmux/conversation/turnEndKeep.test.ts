// l10n-allow-file: test fixture text, not shipped UI.
// A turn's end takes nothing out from under a reader at the latest row (Leo, 2026-12-09: "thinking..
// then you stream your text response. and it completes. then your thinking disappears. then your
// response's icons appear. ok. There's layout shift. we need to prevent layout shifts on all manner
// of completions."). The Normal level drew the live turn's thought while the chat worked and dropped
// it in the commit that ended the turn (thoughts.ts `keepLast`), so the reply under it jumped up by
// the thought's height. These pin the model half: the ended turn draws the same rows the live turn
// drew, at the same height, until they are off screen; the browser half is
// test/completion-no-shift.browser.test.ts.
import { expect, test } from "bun:test";
import { drewRunningTurn } from "../drawnRows";
import { layoutConversation, type AcpmuxRow } from "../model";
import { shapeThoughts, withTurnEndKept } from "./thoughts";
import {
  cutCalls,
  forgetUndrawn,
  liveCallRows,
  liveThoughtCounts,
  liveThoughtRows,
  stoppedFoldClosed,
  TurnEndKeep,
  withoutTurnEndHidden,
} from "./turnEndKeep";

const THOUGHT =
  "The user wants the jump gone. The thought stays where it was drawn until it leaves the screen, so nothing under it moves.";

const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});
const thinking = (live: boolean) =>
  row("think", "activity", 1_000, {
    items: [{ kind: "thought", text: THOUGHT, startedAt: 1_000, endedAt: 4_000 }],
    ...(live ? { live: true } : {}),
  });
const prompt = row("p1", "user", 0, { text: "Fix the jump" });
const reply = row("a1", "assistant", 5_000, { text: "Fixed: the end moves nothing now." });
const summary = row("s1", "turnSummary", 6_000, { status: "completed", durationMs: 6_000 });

/// The rows the pane draws at the Normal level (no thoughts) for one pass, as App.tsx shapes them.
const pass = (keep: TurnEndKeep, rows: AcpmuxRow[], working: boolean) =>
  shapeThoughts(withTurnEndKept(rows, keep.keptFor("chat", working, rows)), working, false);

const ids = (rows: readonly AcpmuxRow[]) => rows.map((each) => each.id);
const thoughtsIn = (rows: readonly AcpmuxRow[]) =>
  rows.flatMap((each) => (each.items ?? []).filter((item) => item.kind === "thought").map((item) => item.text));

test("the live turn's thought rows are the last row and the rows marked live, back to the prompt", () => {
  expect([...liveThoughtRows([prompt, thinking(true), reply])]).toEqual(["think"]);
  expect([...liveThoughtRows([prompt, thinking(false)])]).toEqual(["think"]);
  expect([...liveThoughtRows([thinking(true), prompt, reply])]).toEqual([]);
});

test("base: Normal drops the live thought in the commit that ends the turn", () => {
  const live = shapeThoughts([prompt, thinking(true), reply], true, false);
  const ended = shapeThoughts([prompt, thinking(false), reply, summary], false, false);
  expect(thoughtsIn(live)).toEqual([THOUGHT]);
  expect(thoughtsIn(ended)).toEqual([]);
  // The detector: what the old end took out from under the reply, in layout height.
  const above = (rows: AcpmuxRow[]) => layoutConversation(rows, 720).tops[rows.findIndex((each) => each.id === "a1")]!;
  expect(above(live) - above(ended)).toBeGreaterThan(0);
});

test("the turn's end keeps the thought and the reply's top while the thought is on screen", () => {
  const keep = new TurnEndKeep();
  const live = pass(keep, [prompt, thinking(true), reply], true);
  const ended = pass(keep, [prompt, thinking(false), reply, summary], false);
  expect(thoughtsIn(ended)).toEqual([THOUGHT]);
  expect(ids(ended).slice(0, 3)).toEqual(ids(live).slice(0, 3));
  const top = (rows: AcpmuxRow[]) => layoutConversation(rows, 720).tops[rows.findIndex((each) => each.id === "a1")]!;
  expect(top(ended)).toBe(top(live));
  // Still on screen: kept, pass after pass.
  expect(keep.release(["think", "a1", "s1"])).toBe(false);
  expect(thoughtsIn(pass(keep, [prompt, thinking(false), reply, summary], false))).toEqual([THOUGHT]);
});

test("the kept thought goes once it is off screen, and only then", () => {
  const keep = new TurnEndKeep();
  pass(keep, [prompt, thinking(true), reply], true);
  pass(keep, [prompt, thinking(false), reply, summary], false);
  expect(keep.release(null)).toBe(false);
  // The kept footer on screen holds it too: it keeps the live line's slot.
  expect(keep.release(["a1", "s1"])).toBe(false);
  // The next turn scrolled the ended one off screen.
  expect(keep.release(["p2", "b1"])).toBe(true);
  expect(keep.holding).toBe(false);
  expect(thoughtsIn(pass(keep, [prompt, thinking(false), reply, summary], false))).toEqual([]);
});

test("a fold the end held open for the followed reader goes with its rows off screen", () => {
  const keep = new TurnEndKeep();
  pass(keep, [prompt, thinking(true), reply], true);
  pass(keep, [prompt, thinking(false), reply, summary], false);
  expect(keep.takeEnded()).toBe(true);
  expect(keep.takeEnded()).toBe(false);
  keep.hold(["worked-t1"], ["call-1"]);
  expect(keep.release(["call-1", "a1"])).toBe(false);
  expect([...keep.folds]).toEqual(["worked-t1"]);
  expect(keep.release(["p2", "b1"])).toBe(true);
  expect([...keep.folds]).toEqual([]);
});

test("another chat shown lets go of what the last one kept", () => {
  const keep = new TurnEndKeep();
  pass(keep, [prompt, thinking(true), reply], true);
  pass(keep, [prompt, thinking(false), reply, summary], false);
  expect(keep.keptFor("other", false, [prompt]).size).toBe(0);
  expect(keep.holding).toBe(false);
});

test("a turn that ends with nothing to copy keeps the live line's slot until it is off screen", () => {
  const keep = new TurnEndKeep();
  const cancelled = row("s2", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  pass(keep, [prompt, thinking(true)], true);
  const ended = pass(keep, [prompt, thinking(false), cancelled], false);
  const height = (rows: AcpmuxRow[]) => {
    const layout = layoutConversation(rows, 720);
    return layout.heights[rows.findIndex((each) => each.id === "s2")]!;
  };
  // Base: the empty footer takes no height, so the bottom lost the live line's slot at the end.
  expect(height([prompt, cancelled])).toBe(0);
  expect(ended.find((each) => each.id === "s2")?.turnEndKept).toBe(true);
  expect(height(ended)).toBeGreaterThan(0);
  expect(keep.release(["think", "s2"])).toBe(false);
  expect(keep.release(["p0"])).toBe(true);
  expect(
    pass(keep, [prompt, thinking(false), cancelled], false).find((each) => each.id === "s2")?.turnEndKept,
  ).toBeUndefined();
});

test("a stopped turn keeps its fold closed, as the live turn drew it, until its footer is off screen", () => {
  const stopped = row("s9", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  expect(stoppedFoldClosed([prompt, reply, stopped])).toBe("closed:worked-p1");
  expect(stoppedFoldClosed([prompt, reply, summary])).toBeUndefined();
  const keep = new TurnEndKeep();
  pass(keep, [prompt, thinking(true), reply], true);
  pass(keep, [prompt, thinking(false), reply, stopped], false);
  expect([...keep.folds]).toEqual(["closed:worked-p1"]);
  expect(keep.release(["a1", "s9"])).toBe(false);
  expect(keep.release(["p2"])).toBe(true);
  expect([...keep.folds]).toEqual([]);
});

test("the turn's end keeps its calls on their own lines, as the live turn drew them, until off screen", () => {
  const call = (id: string, at: number) =>
    row(id, "activity", at, {
      toolCount: 1,
      items: [{ kind: "tool", text: id, tool: { id, kind: "execute", title: id, status: "completed" } }],
    });
  const live = [prompt, call("c1", 1_000), call("c2", 2_000), reply];
  expect([...liveCallRows(live)].sort()).toEqual(["c1", "c2"]);
  expect([...liveCallRows([call("c0", 0), prompt, reply])]).toEqual([]);
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, live);
  const kept = keep.keptFor("chat", false, [...live, summary]);
  expect([...kept].sort()).toEqual(["c1", "c2", "s1"]);
  expect(keep.release(["c2", "a1"])).toBe(false);
  expect(keep.release(["p2"])).toBe(true);
});

test("the end draws no work row the live turn never drew, until what was on screen is off it", () => {
  // As the live app runs a turn: its work folds under "Working for", so the reader saw the prompt,
  // the call and the reply, never the thought; the end's "Worked for" would open the thought over it.
  const call = row("c1", "activity", 2_000, {
    items: [{ kind: "tool", text: "Read", tool: { id: "c1", kind: "read", title: "Read", status: "completed" } }],
  });
  const done = row("think", "activity", 1_000, {
    items: [{ kind: "thought", text: THOUGHT, startedAt: 1_000, endedAt: 1_900 }],
  });
  const keep = new TurnEndKeep();
  const live = [prompt, done, call, reply];
  keep.keptFor("chat", true, live, ["p1", "c1", "a1"]);
  const end = [...live, summary];
  keep.keptFor("chat", false, end, ["p1", "c1", "a1"]);
  expect([...keep.hidden]).toEqual(["think"]);
  expect(ids(withoutTurnEndHidden(end, keep.hidden).filter((each) => !each.turnEndHidden))).toEqual([
    "p1",
    "c1",
    "a1",
    "s1",
  ]);
  // Still on screen: held. Off screen: let go, and the thought draws again.
  expect(keep.release(["a1", "s1"])).toBe(false);
  expect(keep.release(["later"])).toBe(true);
  expect(keep.hidden.size).toBe(0);
});

test("with no rows on screen to read, the end hides nothing", () => {
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, [prompt, thinking(false), reply]);
  keep.keptFor("chat", false, [prompt, thinking(false), reply, summary]);
  expect(keep.hidden.size).toBe(0);
});

test("a Stop over work the live turn never drew holds it at zero height in its turn, which keeps the fold's header", () => {
  // As the live app runs a turn stopped mid-call: the reader saw the prompt and "Working for" over the
  // live line, never the thought or the call. Dropping both would leave the fold empty and take its
  // header off the screen; held in the turn at zero height, they keep the fold, and draw nothing.
  const run = (status: string) =>
    row("c4", "activity", 2_000, {
      items: [{ kind: "tool", text: "Run", tool: { id: "c4", kind: "execute", title: "Run", status } }],
    });
  const stopped = row("s1", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, [prompt, thinking(false), run("in_progress")], ["p1"]);
  const end = [prompt, thinking(false), run("failed"), stopped];
  keep.keptFor("chat", false, end, ["p1"]);
  expect(keep.hidden.has("c4")).toBe(true);
  const drawn = withoutTurnEndHidden(end, keep.hidden, keep.cut);
  expect(ids(drawn)).toEqual(ids(end));
  expect(drawn.find((each) => each.id === "c4")?.turnEndHidden).toBe(true);
  expect([...keep.folds]).toEqual(["closed:worked-p1"]);
});

test("a Stop mid-call draws the cut call as the live turn did, in no line, until it is off screen", () => {
  // As acpmux sends it to the live app: the thought and the call it runs in one row, the call left
  // in_progress under the cancelled turn end. The live line named the call; no row drew it.
  const turn = row("a51", "activity", 1_000, {
    items: [
      { kind: "thought", text: THOUGHT },
      {
        kind: "tool",
        text: "Run cargo test",
        tool: { id: "c5", kind: "execute", title: "Run cargo test", status: "in_progress" },
      },
    ],
  });
  const stopped = row("s1", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  expect([...cutCalls([prompt, turn, stopped])]).toEqual(["c5"]);
  expect(cutCalls([prompt, thinking(false), summary]).size).toBe(0);
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, [prompt, turn], ["p1", "a51"]);
  keep.keptFor("chat", false, [prompt, turn, stopped], ["p1", "a51"]);
  expect([...keep.cut]).toEqual(["c5"]);
  const drawn = withoutTurnEndHidden([prompt, turn, stopped], keep.hidden, keep.cut);
  const items = drawn.find((each) => each.id === "a51")?.items ?? [];
  expect(items.map((item) => item.kind)).toEqual(["thought"]);
  // A new version, so the memoized row draws the shorter row, and the whole one once it lets go.
  expect(drawn.find((each) => each.id === "a51")?.version).not.toBe(turn.version);
  // A row of nothing but cut calls keeps them: dropping it could empty its turn's fold.
  const lone = row("c9", "activity", 2_000, {
    items: [{ kind: "tool", text: "Run", tool: { id: "c9", kind: "execute", title: "Run", status: "in_progress" } }],
  });
  expect(withoutTurnEndHidden([prompt, lone], new Set(), new Set(["c9"]))[1]).toBe(lone);
  expect(keep.release(["s1"])).toBe(false);
  expect(keep.release(["later"])).toBe(true);
  expect(keep.cut.size).toBe(0);
});

test("a live row the reader never saw drawn is not kept: at Normal the live line drew its thought", () => {
  const turn = row("a51", "activity", 1_000, {
    items: [
      { kind: "thought", text: THOUGHT },
      {
        kind: "tool",
        text: "Run cargo test",
        tool: { id: "c5", kind: "execute", title: "Run cargo test", status: "in_progress" },
      },
    ],
  });
  const stopped = row("s1", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, [prompt, turn], ["p1", "thinking-live"]);
  const kept = keep.keptFor("chat", false, [prompt, turn, stopped], ["p1", "thinking-live"]);
  expect(kept.has("a51")).toBe(false);
  expect(kept.has("s1")).toBe(true);
});

test("a thought that reaches the pane only with the end stays out of the row the reader saw without it", () => {
  // As a DEV build drew it in 1 run of 3 (Thinking): the row that holds the turn's thought and its
  // call was the call alone (32 px) while the turn ran; the thought came with the end and opened the
  // row to 84 px over the reply.
  const call = { kind: "tool", text: "Read", tool: { id: "c6", kind: "read", title: "Read", status: "completed" } };
  const work = (items: NonNullable<AcpmuxRow["items"]>, version: number) =>
    row("a60", "activity", 1_000, { items, version });
  const late = { kind: "thought", text: THOUGHT, startedAt: 1_000, endedAt: 1_400 };
  const keep = new TurnEndKeep();
  keep.keptFor("chat", true, [prompt, work([call], 1), reply], ["p1", "a60", "a1"]);
  const end = [prompt, work([late, call], 2), reply, summary];
  keep.keptFor("chat", false, end, ["p1", "a60", "a1"]);
  expect([...keep.late]).toEqual([["a60", 0]]);
  const drawn = withoutTurnEndHidden(end, keep.hidden, keep.cut, keep.late);
  const shown = drawn.find((each) => each.id === "a60")!;
  expect(shown.items?.map((item) => item.kind)).toEqual(["tool"]);
  expect(shown.version).not.toBe(2);
  // Its words past the quiet rule, late: the live turn drew the quiet thought as nothing.
  const quiet = new TurnEndKeep();
  const short = { ...late, text: "Let me look", endedAt: 1_100 };
  quiet.keptFor("chat", true, [prompt, work([short, call], 1), reply], ["p1", "a60", "a1"]);
  quiet.keptFor("chat", false, end, ["p1", "a60", "a1"]);
  expect([...quiet.late]).toEqual([["a60", 0]]);
  // A thought the live turn drew stays; a row the reader never saw is not held for its thought.
  const drew = new TurnEndKeep();
  drew.keptFor("chat", true, [prompt, work([late, call], 1), reply], ["p1", "a60", "a1"]);
  drew.keptFor("chat", false, end, ["p1", "a60", "a1"]);
  expect(drew.late.size).toBe(0);
  const unseen = new TurnEndKeep();
  unseen.keptFor("chat", true, [prompt, work([call], 1), reply], ["p1", "a1"]);
  unseen.keptFor("chat", false, end, ["p1", "a1"]);
  expect(unseen.late.size).toBe(0);
  // It lets go once the row is off screen.
  expect(keep.release(["a60"])).toBe(false);
  expect(keep.release(["later"])).toBe(true);
  expect(keep.late.size).toBe(0);
});

test("a thought the live transcript never drew is held out of its row at the end, though the data held it", () => {
  // The live app, a chat opened mid-turn: the open read found the turn's thought (`readAtOpen`), so
  // the running turn drew its row as the call alone (32 px, turns.ts `withoutReadWork`), while the
  // row's data held the thought. The end drew it (84 px) over the reply.
  const call = { kind: "tool", text: "Read", tool: { id: "c8", kind: "read", title: "Read", status: "completed" } };
  const late = { kind: "thought", text: THOUGHT, startedAt: 1_000, endedAt: 1_400 };
  const work = (items: NonNullable<AcpmuxRow["items"]>, version: number) =>
    row("a80", "activity", 1_000, { items, version });
  const live = [prompt, work([late, call], 1), reply];
  expect(liveThoughtCounts(live, new Map()).get("a80")).toBe(1);
  expect(liveThoughtCounts(live, new Map([["a80", 0]])).get("a80")).toBe(0);
  try {
    drewRunningTurn([prompt, work([call], 1), reply]);
    const keep = new TurnEndKeep();
    keep.keptFor("chat", true, live, ["p1", "a80", "a1"]);
    const end = [prompt, work([late, call], 2), reply, summary];
    keep.keptFor("chat", false, end, ["p1", "a80", "a1"]);
    expect([...keep.late]).toEqual([["a80", 0]]);
    const shown = withoutTurnEndHidden(end, keep.hidden, keep.cut, keep.late).find((each) => each.id === "a80")!;
    expect(shown.items?.map((item) => item.kind)).toEqual(["tool"]);
    // A thought the transcript drew is kept as drawn.
    drewRunningTurn(live);
    const drew = new TurnEndKeep();
    drew.keptFor("chat", true, live, ["p1", "a80", "a1"]);
    drew.keptFor("chat", false, end, ["p1", "a80", "a1"]);
    expect(drew.late.size).toBe(0);
  } finally {
    drewRunningTurn(undefined);
  }
});

test("a row the live turn drew once and then no more is held out at the end, as the live turn last drew it", () => {
  // Normal, a DEV build (2 Stops of 10): the thought drew as its own row (32 px) before its call came
  // out; the call took the row into the live line; the Stop drew the row back under the reader.
  const thought = { kind: "thought", text: THOUGHT, startedAt: 1_000, endedAt: 1_400 };
  const call = { kind: "tool", text: "Run", tool: { id: "c9", kind: "execute", title: "Run", status: "in_progress" } };
  const think = row("a70", "activity", 1_000, { items: [thought] });
  const run = row("a70", "activity", 1_000, { version: 2, items: [thought, call] });
  const stopped = row("s2", "turnSummary", 6_000, { status: "cancelled", durationMs: 6_000 });
  const drawn = new Set(["p1", "a70", "older"]);
  forgetUndrawn(drawn, [prompt, run], new Set(["p1"]));
  expect([...drawn]).toEqual(["p1", "older"]);
  forgetUndrawn(drawn, [prompt, run], undefined);
  expect([...drawn]).toEqual(["p1", "older"]);
  try {
    const keep = new TurnEndKeep();
    drewRunningTurn([prompt, think]);
    keep.keptFor("chat", true, [prompt, think], ["p1", "a70"]);
    drewRunningTurn([prompt]);
    keep.keptFor("chat", true, [prompt, run], ["p1"]);
    keep.keptFor("chat", false, [prompt, run, stopped], ["p1"]);
    expect(keep.hidden.has("a70")).toBe(true);
    // A row the last draw still drew is the reader's: not held out.
    const shown = new TurnEndKeep();
    drewRunningTurn([prompt, think]);
    shown.keptFor("chat", true, [prompt, think], ["p1", "a70"]);
    shown.keptFor("chat", false, [prompt, think, stopped], ["p1", "a70"]);
    expect(shown.hidden.has("a70")).toBe(false);
  } finally {
    drewRunningTurn(undefined);
  }
});
