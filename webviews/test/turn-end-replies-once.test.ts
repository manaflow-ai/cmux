// l10n-allow-file: test fixture text, not shipped UI.
// A turn's end draws each of its replies once (cmux#86064, with a recording: the turn's short
// replies between its calls drew twice under its "Worked for", then the answer). A reader scrolled
// up as the turn ends has its "Worked for" held open (useTurnActions.ts `heldWorked`) and the
// turn's calls, which the live turn drew as no row, held out (turnEndHold.ts `rowsToHold`): the
// open fold held only replies. `shapeTurn` drew them in the open fold as folded replies, and again
// beside it, where a turn of only replies draws them as it ran (`dialogue`); #86066 lets the fold draw
// them once. These pin it through the pane's own pass, scrolled up as the turn ends.
import { afterAll, beforeAll, expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { shapeThoughts, withTurnEndKept } from "../src/agent-session/acpmux/conversation/thoughts";
import { TurnEndKeep, withoutTurnEndHidden } from "../src/agent-session/acpmux/conversation/turnEndKeep";
import { turnViewFrom } from "../src/agent-session/acpmux/conversation/turns";
import type { Folds } from "../src/agent-session/acpmux/conversation/viewFolds";
import { turnRowsShownFrom, type TurnRowsShownDeps } from "../src/agent-session/acpmux/pane/useTurnActions";

const before = globalThis.cmuxExperiments;
beforeAll(() => {
  // The default arm, named: the live turn draws its replies and folds its calls.
  globalThis.cmuxExperiments = { ...before, "live-turn-work": "folded" };
});
afterAll(() => {
  globalThis.cmuxExperiments = before;
});

const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});
const call = (id: string, at: number, status = "completed"): AcpmuxRow =>
  row(id, "activity", at, {
    items: [{ kind: "tool", text: "", tool: { id, kind: "execute", title: "ls", command: "ls -la", status } }],
  });
const SAID = [
  "If the watch isn't a factor, my case is mostly gone.",
  "It's doable. I'll bring over just the active ones.",
  "The workspace appeared, but it isn't linked yet.",
  "The open command is the real route.",
];
const prompt = row("p1", "user", 1_000, { text: "Can you port my workspaces?" });
const final = row("final", "assistant", 90_000, { text: "Partly: one chat is in your left bar now." });
const summary = row("s1", "turnSummary", 91_000, { status: "completed", durationMs: 90_000 });

/// The turn's records as the pane reads them, one snapshot per record: each step's reply, then its call.
function snapshots(): AcpmuxRow[][] {
  const rows: AcpmuxRow[] = [prompt];
  const out: AcpmuxRow[][] = [[...rows]];
  SAID.forEach((text, index) => {
    const at = 2_000 + index * 20_000;
    rows.push(row(`a${index}`, "assistant", at, { text }));
    out.push([...rows]);
    rows.push(call(`c${index}`, at + 1_000, "in_progress"));
    out.push([...rows]);
    rows[rows.length - 1] = call(`c${index}`, at + 1_000);
    out.push([...rows]);
  });
  rows.push(final);
  out.push([...rows]);
  return out;
}

/// A pane as AcpmuxPane drives `turnRowsShownFrom` (App.tsx: TurnEndKeep, then the Normal level's
/// thoughts), with the reader following the latest row or scrolled to `view`.
function pane() {
  const keep = { current: new TurnEndKeep() };
  const lastTurns: TurnRowsShownDeps["lastTurns"] = { current: undefined };
  const foldsSeen: TurnRowsShownDeps["foldsSeen"] = { current: {} };
  let view: string[] | null = null;
  let screen: string[] | null = null;
  const held = <T>(keys: Set<T>) => ({ current: { session: "s", keys } });
  const heldCalls = held(new Set<string>());
  const heldRuns = held(new Set<string>());
  const heldWorked = held(new Set<string>());
  const heldFolds = held(new Set<string>());
  // The reader's folds: one object while they toggle nothing (a new one is their own change).
  const folds: Folds = new Set<string>();
  return {
    scrollTo(ids: string[]) {
      view = ids;
      screen = ids;
    },
    shown(source: AcpmuxRow[], isWorking: boolean): AcpmuxRow[] {
      const ending = keep.current;
      const kept = ending.keptFor("s", isWorking, source, screen);
      const rows = shapeThoughts(withTurnEndKept(withoutTurnEndHidden(source, ending.hidden), kept), isWorking, false);
      const out = turnRowsShownFrom({
        chatPresentation: "transcript" as TurnRowsShownDeps["chatPresentation"],
        chatThoughts: false,
        chatHooks: false,
        childRows: undefined,
        sourceRows: rows,
        panelAsks: new Set(),
        started: [],
        startedCache: { current: new Map() },
        doneLines: { current: new Map() },
        workflowLabsEnabled: false,
        lastTurns,
        shownSessionId: "s",
        heldCalls,
        callRelease: 0,
        transcriptInView: { current: () => view },
        heldRuns,
        heldWorked,
        heldWorkedClosing: { current: false },
        turnEndKeep: keep,
        transcriptOnScreen: { current: () => screen },
        snapshot: {
          isWorking,
          canLoadNewer: false,
          clockOffsetMs: 0,
          turnStartedAtMs: 1_000,
          waitingSteers: [],
          summary: { family: "claude" },
        },
        messageBreaks: [],
        supersededReplyIds: undefined,
        foldsSeen,
        folds,
        heldFolds,
        chatShellRuns: [],
      });
      if (!view) screen = out.slice(-6).map((each) => each.id);
      return out;
    },
  };
}

const ids = (rows: readonly AcpmuxRow[]) => rows.map((each) => each.id);
const twice = (rows: readonly AcpmuxRow[]) => ids(rows).filter((id, index, all) => all.indexOf(id) !== index);

test("a reader scrolled up onto the replies as the turn ends sees each reply once", () => {
  const view = pane();
  let live: AcpmuxRow[] = [];
  for (const rows of snapshots()) live = view.shown(rows, true);
  expect(ids(live)).toContain("a0");
  // Up on the turn's replies, the turn ends.
  view.scrollTo(["a1", "a2", "a3"]);
  const ended = view.shown([...snapshots().at(-1)!, summary], false);
  expect(twice(ended)).toEqual([]);
  // Every reply still draws, and the answer is last but the footer.
  for (const id of ["a0", "a1", "a2", "a3", "final"]) expect(ids(ended)).toContain(id);
  expect(ids(ended).slice(-2)).toEqual(["final", "s1"]);
});

test("an open Worked for over replies alone draws each reply once", () => {
  const open: Folds = new Set(["worked-p1"]);
  const replies = SAID.map((text, index) => row(`a${index}`, "assistant", 2_000 + index * 20_000, { text }));
  const shown = turnViewFrom([prompt, ...replies, final, summary], open, {
    working: false,
    agentFamily: "claude",
    now: 100_000,
  }).rows;
  expect(twice(shown)).toEqual([]);
  expect(ids(shown).filter((id) => id.startsWith("a"))).toEqual(["a0", "a1", "a2", "a3"]);
});

test("the same open Worked for with its calls draws each reply once (control)", () => {
  const open: Folds = new Set(["worked-p1"]);
  const rows = snapshots().at(-1)!;
  const shown = turnViewFrom([...rows, summary], open, { working: false, agentFamily: "claude", now: 100_000 }).rows;
  expect(twice(shown)).toEqual([]);
  expect(ids(shown)).toContain("c0");
});
