// l10n-allow-file: test fixture text, not shipped UI.
// A stretch the agent runs on its own after its prompt's turn ended (a wake, a background task's end,
// another agent's message) draws "Working for" over its work while it runs, as a prompt's turn does,
// and its end swaps that row's words to "Worked for" in place (Leo, 2026-11-30: "this isn't showing a
// Working for?", over "Running 3 commands" with no header).
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { turnView } from "../../../chat/transcript/conversation/turns";

const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});
const call = (id: string, at: number, status: string, extra: Partial<AcpmuxRow> = {}) =>
  row(id, "activity", at, {
    items: [
      {
        kind: "tool",
        text: id,
        tool: { id: `t-${id}`, kind: "execute", title: id, command: `echo ${id}`, status, startedAt: at },
      },
    ],
    ...extra,
  });
const prompted = [
  row("prompt", "user", 0, { text: "Coordinate the lanes", sender: { kind: "person" } } as Partial<AcpmuxRow>),
  call("first", 500, "completed"),
  row("reply", "assistant", 1_000, { text: "Started." }),
  row("summary", "turnSummary", 2_000, { status: "completed", durationMs: 2_000 }),
];
const running = (bg: string | undefined) => {
  const extra = bg ? { inBackground: bg } : {};
  return [
    call("inbox", 30_000, "completed", extra),
    call("lanes", 31_000, "completed", extra),
    call("grep", 32_000, "in_progress", extra),
  ];
};
const tails: Record<string, AcpmuxRow[]> = {
  "a background turn (wake)": [
    row("backgroundTurn-b1", "backgroundTurn", 29_000, {
      background: { id: "b1", trigger: "scheduled", running: true },
    }),
    ...running("b1"),
  ],
  "a harness-started stretch (task notification)": running(undefined),
};

const header = (rows: readonly AcpmuxRow[]) =>
  rows.find((each) => each.kind === "worked" && each.turnPhase === "running");

for (const [name, tail] of Object.entries(tails))
  test(`${name}: running work after the turn ended draws "Working for"`, () => {
    const rows = turnView([...prompted, ...tail], new Set(), { now: 40_000, agentFamily: "claude", working: true });
    expect(header(rows)).toBeDefined();
  });

test('a background turn\'s "Working for" becomes its "Worked for" in the same row', () => {
  const live = turnView([...prompted, ...tails["a background turn (wake)"]!], new Set(), {
    now: 40_000,
    agentFamily: "claude",
    working: true,
  });
  const ended = [
    ...prompted,
    row("backgroundTurn-b1", "backgroundTurn", 29_000, {
      background: { id: "b1", trigger: "scheduled", running: false, quiet: false, hasRows: true },
    }),
    ...running("b1").map((each) =>
      each.id === "grep" ? call("grep", 32_000, "completed", { inBackground: "b1" }) : each,
    ),
    row("woken", "assistant", 35_000, { text: "Two lanes still running.", inBackground: "b1" }),
    row("woken-end", "turnSummary", 36_000, { status: "completed", durationMs: 7_000, turnId: "woken-turn" }),
  ];
  const done = turnView(ended, new Set(), { now: 40_000, agentFamily: "claude", working: false });
  const running_ = header(live)!;
  const worked = done.find((each) => each.id === running_.id);
  expect(worked?.kind).toBe("worked");
  expect(worked?.turnPhase).not.toBe("running");
});
