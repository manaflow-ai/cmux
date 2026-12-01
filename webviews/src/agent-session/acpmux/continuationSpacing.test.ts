// l10n-allow-file: transcript geometry fixtures.
import { ROW_METRIC } from "../../chat/transcript/rowMetric";
import { expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { BACKGROUND_TURN } from "../../chat/transcript/conversation/backgroundTurns";
import { SUBAGENT_DONE } from "../../chat/transcript/subagents/subagentRows";
import {
  finalFooterId,
  isOverlayFooter,
  layoutConversation,
  placeRows,
  type AcpmuxRow,
  type RowHeights,
} from "../../chat/transcript/model";
import {
  TRANSCRIPT_BLOCK_GAP,
  TRANSCRIPT_COMPOSER_GAP,
  TRANSCRIPT_FOOTER_CONTROL,
  TRANSCRIPT_FOOTER_GAP,
  TRANSCRIPT_LIVE_STEP_BOX,
  TRANSCRIPT_LIVE_STEP_GAP,
  TRANSCRIPT_LIVE_STEP_HEIGHT,
  TRANSCRIPT_RUN_GAP,
  TRANSCRIPT_TURN_GAP,
  MARK_CARD,
  MARK_FOOTER_ROW,
  MARK_FOOTER,
  rowMark,
  MARK_MESSAGE,
  MARK_PROMPT,
  MARK_STATUS,
  MARK_STEP,
  transcriptGap,
  TRANSCRIPT_LINE_ROW,
} from "../../chat/transcript/transcriptGrid";

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 0,
  ...fields,
});
const answer = row("answer", "assistant", { text: "Done." });
const footer = row("footer", "turnSummary", {
  text: "Done.",
  durationMs: 1000,
  status: "completed",
});
const hidden = row("hidden", "user", { incoming: { kind: "hidden" } });

// A reply's footer is a row of its own, as ChatGPT's (design/transcript-spacing.md "Reply footer";
// Leo, 2026-11-02: "didn't i always say we can do it like chatgpt"): its 32 line of buttons 8 under
// the reply, then the block gap (a prompt's turn gap) to what follows, past bookkeeping that draws
// nothing, never a second gap. Another agent's line there opens the next turn and stands the run gap (16),
// as the next turn's Working for does (transcriptGrid.ts FOOTER_WORKING_GAP_LOOKS; Leo, 2026-11-25: "did we identify
// the cause between the gap here? betwen the copy branch etc buttons and the next working for?").
test("a reply's footer row sits 8 under it, and the next row 24 (a prompt 32, another agent's line 16) under the footer", () => {
  for (const next of [
    row("reply", "assistant", { text: "Next." }),
    row("prompt", "user", { text: "Next." }),
    row("peer", "user", {
      incoming: { kind: "message", message: { name: "peer", text: "Report", raw: "Report" } },
    }),
  ]) {
    const rows = [answer, footer, hidden, next];
    const layout = layoutConversation(rows, 720);
    expect(layout.tops[1]! - layout.heights[0]!).toBe(TRANSCRIPT_FOOTER_GAP);
    expect(layout.heights[1]).toBe(TRANSCRIPT_FOOTER_CONTROL);
    expect(layout.heights[2]).toBe(0);
    const gap =
      next.id === "prompt" ? TRANSCRIPT_TURN_GAP : next.id === "peer" ? TRANSCRIPT_RUN_GAP : TRANSCRIPT_BLOCK_GAP;
    expect(layout.tops[3]! - (layout.tops[1]! + layout.heights[1]!)).toBe(gap);
    const measured = placeRows(layout, (index) => (index === 0 ? 100 : undefined));
    expect(measured.tops[3]).toBe(100 + TRANSCRIPT_FOOTER_GAP + TRANSCRIPT_FOOTER_CONTROL + gap);
  }
});

// A status line the agent's own background work drew after its turn ended ("Background update",
// "Background task finished", "Subagent finished") is that turn's tail: flush under its footer row,
// as Claude Code desktop draws "Message from subagent" right under the actions (Lucas, 2026-11-27),
// and the turn gap to the next prompt. A block gap above and the turn gap below left it floating
// alone in the band (Leo, 2026-11-04). Another agent's line or a tool row there opens the next
// turn: the run gap (16, the test above).
test("a lone status line under a footer row is its turn's tail, flush under it", () => {
  expect(transcriptGap(MARK_FOOTER_ROW, MARK_STATUS)).toBe(0);
  expect(transcriptGap(MARK_FOOTER_ROW, MARK_STEP)).toBe(TRANSCRIPT_RUN_GAP);
  expect(transcriptGap(MARK_STATUS, MARK_PROMPT)).toBe(TRANSCRIPT_TURN_GAP);
  const lone = [
    row("bg", BACKGROUND_TURN, { background: { id: "bg", trigger: "system", running: false, quiet: true } }),
    row("bg-running", BACKGROUND_TURN, { background: { id: "bg2", trigger: "system", running: true } }),
    row("task", "backgroundTask", {}),
    row("subagent", "subagentDone", {}),
  ];
  for (const line of lone) {
    const layout = layoutConversation([answer, footer, hidden, line, row("prompt", "user", { text: "Next." })], 720);
    expect(layout.tops[3]! - (layout.tops[1]! + layout.heights[1]!)).toBe(0);
    expect(layout.tops[4]! - (layout.tops[3]! + layout.heights[3]!)).toBe(TRANSCRIPT_TURN_GAP);
  }
});

// A task's notice ("Background command finished") right under the footer opens the turn it woke as a
// status line does, flush; another agent's message there keeps the run gap (model.ts `noticeUnderFooter`).
test("a task notice under a footer row sits flush; another agent's message keeps the run gap", () => {
  const notice = row("notice", "user", {
    text: "Background command finished",
    incoming: { kind: "notice", text: "Background command finished" },
  });
  const message = row("message", "user", {
    text: "Review passed.",
    incoming: { kind: "message", message: { name: "review-box", text: "Review passed.", raw: "Review passed." } },
  });
  const gapUnder = (line: ReturnType<typeof row>) => {
    const layout = layoutConversation([answer, footer, line], 720);
    return layout.tops[2]! - (layout.tops[1]! + layout.heights[1]!);
  };
  expect(gapUnder(notice)).toBe(0);
  expect(gapUnder(message)).toBe(TRANSCRIPT_RUN_GAP);
});

test("an empty footer still lies over the gap: no height, one gap from the reply to the next row", () => {
  const empty = row("empty", "turnSummary", { durationMs: 1000, status: "completed" });
  const next = row("prompt", "user", { text: "Next." });
  const layout = layoutConversation([answer, empty, next], 720);
  expect(layout.heights[1]).toBe(0);
  expect(layout.tops[2]! - layout.heights[0]!).toBe(TRANSCRIPT_TURN_GAP);
});

test("incremental placement matches fresh placement when a continuation becomes a prompt", () => {
  const known: RowHeights = new WeakMap();
  const rows = [answer, footer, hidden];
  const layout = layoutConversation(rows, 720, undefined, undefined, known);
  const next = [...rows, row("next", "assistant", { text: "Next update." })];
  const continued = layoutConversation(next, 720, undefined, undefined, known, { rows, layout });
  expect(continued).toEqual(layoutConversation(next, 720));
  const changed = [...rows, row("next", "user", { text: "Next task." })];
  expect(
    layoutConversation(changed, 720, undefined, undefined, known, {
      rows: next,
      layout: continued,
    }),
  ).toEqual(layoutConversation(changed, 720));
});

test("failure controls remain content; a reply's footer is a row of its own", () => {
  expect(layoutConversation([footer], 720).totalHeight).toBe(TRANSCRIPT_FOOTER_CONTROL);
  for (const fields of [{ status: "failed", error: "Retry" }, { resumable: true }])
    expect(layoutConversation([{ ...footer, ...fields }], 720).heights[0]).toBeGreaterThan(0);
});

test("measured empty rows do not leave a gap at the beginning or the end", () => {
  const rows = [hidden, answer, footer];
  const estimate = layoutConversation(rows, 720);
  const measured = placeRows(estimate, (index) => (index === 1 ? 40 : index === 2 ? undefined : 0));
  expect([...measured.tops]).toEqual([0, 0, 40 + TRANSCRIPT_FOOTER_GAP]);
  expect(measured.totalHeight).toBe(40 + TRANSCRIPT_FOOTER_GAP + TRANSCRIPT_FOOTER_CONTROL);
});

// Review at 1691838: a placement kept from 100% must not survive a change to 125% Interface Size,
// or its rows keep the 100% gaps while the CSS tokens draw the 125% ones.
test("placed gaps follow an Interface Size change, kept rows included", () => {
  const g = globalThis as { document?: unknown; getComputedStyle?: unknown };
  const saved = { document: g.document, getComputedStyle: g.getComputedStyle };
  let scale = "1";
  g.document ??= { documentElement: {} };
  g.getComputedStyle = () => ({
    getPropertyValue: (name: string) => (name === "--cmux-interface-scale" ? scale : ""),
  });
  try {
    const rows = [
      { id: "a", version: 1, at: 0, kind: "assistant", text: "One." },
      { id: "b", version: 1, at: 1, kind: "assistant", text: "Two." },
    ] as AcpmuxRow[];
    const heightAt = () => 20;
    const estimate = layoutConversation(rows, 720);
    const atOne = placeRows(estimate, heightAt);
    expect(atOne.tops[1]! - atOne.tops[0]!).toBe(20 + 24);
    scale = "1.25";
    const atLarger = placeRows(estimate, heightAt, { layout: atOne, kept: 2 });
    expect(atLarger.tops[1]! - atLarger.tops[0]!).toBe(20 + 30);
    expect(atLarger.scale).toBe(1.25);
    const relaid = layoutConversation(rows, 720, undefined, undefined, undefined, {
      rows,
      layout: estimate,
    });
    expect(relaid.scale).toBe(1.25);
    expect(relaid.gaps?.[1]).toBe(30);
  } finally {
    if (saved.document === undefined) delete g.document;
    else g.document = saved.document;
    if (saved.getComputedStyle === undefined) delete g.getComputedStyle;
    else g.getComputedStyle = saved.getComputedStyle;
  }
});

// Review at b1de39a: row estimates built from grid lengths (the action row) scale with the Interface Size
// like the CSS tokens, so first placement does not jump when rows are measured. A one-line tool row does
// not: `--cv-tool-row-height` is 22px at every Interface Size, and Chromium and WebKit draw a run of two
// shell calls as two 22 px rows at Interface Size 1 and at 1.25 alike (review of #46650).
test("estimated grid rows follow the Interface Size; tool rows keep their drawn line height", () => {
  const g = globalThis as { document?: unknown; getComputedStyle?: unknown };
  const saved = { document: g.document, getComputedStyle: g.getComputedStyle };
  let scale = "1";
  g.document ??= { documentElement: {} };
  g.getComputedStyle = () => ({
    getPropertyValue: (name: string) => (name === "--cmux-interface-scale" ? scale : ""),
  });
  try {
    const received = [
      { id: "r", version: 1, at: 0, kind: "user", text: "Task", received: {} },
    ] as unknown as AcpmuxRow[];
    // Two shell calls: two one-line tool rows, flush.
    const run = [
      {
        id: "run",
        version: 1,
        at: 0,
        kind: "activity",
        items: [
          { id: "one", tool: { kind: "execute", title: "ls" } },
          { id: "two", tool: { kind: "execute", title: "pwd" } },
        ],
      },
    ] as unknown as AcpmuxRow[];
    setExperimentSwitches({ expandedEditsEstimate: true });
    for (const [rows, factor] of [
      [received, 1.25],
      [run, 1],
    ] as const) {
      scale = "1";
      const atOne = layoutConversation(rows, 720).heights[0]!;
      scale = "1.25";
      const atLarger = layoutConversation(rows, 720).heights[0]!;
      expect(atOne).toBeGreaterThan(0);
      expect(atLarger).toBeCloseTo(atOne * factor, 5);
    }
    setExperimentSwitches({});
    scale = "1.25";
    // Expanded Edits Estimate off (the default): tool rows scale with the grid, as before.
    expect(layoutConversation(run, 720).heights[0]).toBeCloseTo(2 * TRANSCRIPT_LINE_ROW * 1.25, 5);
    setExperimentSwitches({ expandedEditsEstimate: true });
    expect(layoutConversation(run, 720).heights[0]).toBe(2 * TRANSCRIPT_LINE_ROW);
  } finally {
    setExperimentSwitches({});
    if (saved.document === undefined) delete g.document;
    else g.document = saved.document;
    if (saved.getComputedStyle === undefined) delete g.getComputedStyle;
    else g.getComputedStyle = saved.getComputedStyle;
  }
});

// The live line under a run takes its box and the gap over it from transcriptGrid.ts (TRANSCRIPT_LIVE_STEP_BOX).
test("the live line takes its run box and gap after activity while activity rows stay flush", () => {
  const run = row("run", "activity", {
    items: [
      {
        kind: "tool",
        text: "",
        tool: { id: "c", title: "ls", kind: "execute", status: "completed" },
      },
    ],
  } as Partial<AcpmuxRow>);
  const next = row("next", "activity", {
    items: [
      {
        kind: "tool",
        text: "",
        tool: { id: "d", title: "cat x", kind: "execute", status: "completed" },
      },
    ],
  } as Partial<AcpmuxRow>);
  const live = row("live", "thinking", { below: true } as Partial<AcpmuxRow>);
  const layout = layoutConversation([run, next, live], 720);
  expect(layout.heights[0]).toBe(TRANSCRIPT_LINE_ROW);
  expect(layout.tops[1]! - layout.tops[0]!).toBe(TRANSCRIPT_LINE_ROW);
  expect(layout.tops[2]! - layout.tops[1]! - layout.heights[1]!).toBe(TRANSCRIPT_LIVE_STEP_GAP);
  expect(layout.heights[2]).toBe(TRANSCRIPT_LIVE_STEP_HEIGHT);
  // The room under it is a row of its box's: the composer gap under a line, the footer slot's under a slot.
  expect(layout.tailGap).toBe(
    TRANSCRIPT_LIVE_STEP_BOX === "slot"
      ? layoutConversation([row("a", "assistant", { text: "Done." }), live], 720).tailGap
      : TRANSCRIPT_COMPOSER_GAP,
  );
  // Under a run and under a reply alike, the footer gap (8) over it and one room from its top to the end, so the row
  // over it switching moves it nothing (Leo, 2026-11-21: "see the space/gap between tool calls and the current
  // shimmer? this isnt great."; transcriptGrid.ts LIVE_GAP_LOOKS).
  expect(TRANSCRIPT_LIVE_STEP_GAP).toBe(TRANSCRIPT_FOOTER_GAP);
  const fromTop = (rows: AcpmuxRow[]) => {
    const placed = layoutConversation(rows, 720);
    const last = rows.length - 1;
    return {
      over: placed.tops[last]! - placed.tops[last - 1]! - placed.heights[last - 1]!,
      room: placed.heights[last]! + placed.tailGap!,
    };
  };
  const underRun = fromTop([run, live]);
  const underReply = fromTop([row("a", "assistant", { text: "Done." }), live]);
  expect(underRun.over).toBe(TRANSCRIPT_FOOTER_GAP);
  expect(underReply.over).toBe(TRANSCRIPT_FOOTER_GAP);
  expect(underRun.room).toBe(underReply.room);
  // The same live line right under its prompt still waits a block gap under it (grid.md 5.5).
  const prompt = row("p", "user", { text: "Go" });
  const waiting = layoutConversation([prompt, live], 720);
  expect(waiting.tops[1]! - waiting.heights[0]!).toBe(TRANSCRIPT_BLOCK_GAP);
});

// A run of one-line rows sits 16 from the prose over and under it, as chatgpt.com draws it
// (design/transcript-spacing.md rule 4; Leo, 2026-11-02: "now there's sometimes too much spacing
// between tool calls"); a prompt keeps its turn gap and the run's own rows stay flush.
test("a run and the reply's prose sit the run gap apart, either way", () => {
  expect(TRANSCRIPT_RUN_GAP).toBe(16);
  expect(transcriptGap(MARK_STEP, MARK_MESSAGE)).toBe(TRANSCRIPT_RUN_GAP);
  expect(transcriptGap(MARK_MESSAGE, MARK_STEP)).toBe(TRANSCRIPT_RUN_GAP);
  expect(transcriptGap(MARK_STATUS, MARK_MESSAGE)).toBe(TRANSCRIPT_RUN_GAP);
  expect(transcriptGap(MARK_MESSAGE, MARK_STATUS)).toBe(TRANSCRIPT_RUN_GAP);
  expect(transcriptGap(MARK_STEP, MARK_STEP)).toBe(0);
  expect(transcriptGap(MARK_STEP, MARK_PROMPT)).toBe(TRANSCRIPT_TURN_GAP);
  expect(transcriptGap(MARK_PROMPT, MARK_STEP)).toBe(TRANSCRIPT_TURN_GAP);
});

test("a finished work disclosure shares the activity rhythm when closed or opened", () => {
  const worked = row("worked", "worked", { durationMs: 17_000 });
  const run = row("run", "activity", {
    items: [
      {
        kind: "tool",
        text: "ls",
        tool: { id: "t", title: "ls", kind: "execute", status: "completed" },
      },
    ],
  });
  for (const rows of [
    [worked, answer],
    [worked, run, answer],
  ]) {
    const layout = layoutConversation(rows, 720);
    // The one-line activity row (TRANSCRIPT_LINE_ROW), 4 to its rule, then 8 to the next row, with no stack gap after it
    // (Lucas, 2026-11-07; Leo, 2026-11-09: "we need to reduce the after").
    expect(layout.heights[0]).toBe(TRANSCRIPT_LINE_ROW + ROW_METRIC.ruleAbove + ROW_METRIC.ruleBelow);
    expect(layout.gaps?.[1]).toBe(0);
    const replyIndex = rows.length - 1;
    // A reply right under the line takes no gap of its own; under the opened fold's rows, the run gap.
    const replyGap = rows.length === 2 ? 0 : TRANSCRIPT_RUN_GAP;
    expect(layout.gaps?.[replyIndex]).toBe(replyGap);
    if (rows.length === 3)
      expect(layout.tops[1]! - layout.tops[0]!).toBe(TRANSCRIPT_LINE_ROW + ROW_METRIC.ruleAbove + ROW_METRIC.ruleBelow);
    const placed = placeRows(layout, () => TRANSCRIPT_LINE_ROW);
    expect(placed.tops[replyIndex]! - placed.tops[replyIndex - 1]! - TRANSCRIPT_LINE_ROW).toBe(replyGap);
  }
  const prompt = row("prompt", "user", { text: "Go" });
  expect(layoutConversation([prompt, worked, answer], 720).gaps?.[1]).toBe(TRANSCRIPT_TURN_GAP);
});

// Status lines ("Scheduled check", "Compacting the conversation…", a background task's end) and
// tool runs in a row sit flush on the 22 pitch, never a block apart (design/transcript-spacing.md
// rule 3; Leo, 2026-11-02, on a Claude chat where they did: "these are all so stupid looking").
test("status rows and step rows in a row sit flush", () => {
  expect(transcriptGap(MARK_STATUS, MARK_STEP)).toBe(0);
  expect(transcriptGap(MARK_STEP, MARK_STATUS)).toBe(0);
  expect(transcriptGap(MARK_STATUS, MARK_STATUS)).toBe(0);
  const lines = [
    row("bg", BACKGROUND_TURN, {
      background: { id: "bg", trigger: "scheduled", running: false, quiet: true },
    }),
    row("run", "activity", {
      items: [
        {
          kind: "tool",
          text: "ls",
          tool: { id: "t", title: "ls", kind: "execute", status: "completed" },
        },
      ],
    }),
    row("compact", "compaction", { compaction: { state: "running" } }),
  ];
  const layout = layoutConversation(lines, 720);
  expect(layout.tops[1]! - layout.tops[0]!).toBe(TRANSCRIPT_LINE_ROW);
  expect(layout.tops[2]! - layout.tops[1]!).toBe(TRANSCRIPT_LINE_ROW);
});

test("a session start draws nothing: no height and no gap, as if it were not there", () => {
  // rows/SessionStartRow.tsx draws nothing (Codex parity); its estimate and its neighbours' gaps must
  // agree, or the row under it jumps 22px when it mounts.
  const prompt = row("prompt", "user", { text: "Fix the test" });
  const start = row("start", "sessionStart", {
    sessionStart: { agent: "claude", version: "2.1.0", model: "Opus 5.5" },
  });
  const run = row("run", "activity", {
    items: [{ kind: "tool", text: "ls", tool: { id: "t", title: "ls", kind: "execute", status: "completed" } }],
  });
  const without = layoutConversation([prompt, run, answer], 720);
  const withStart = layoutConversation([prompt, start, run, answer], 720);
  expect(withStart.heights[1]).toBe(0);
  expect(withStart.tops[2]).toBe(without.tops[1]);
  expect(withStart.tops[3]).toBe(without.tops[2]);
  expect(withStart.totalHeight).toBe(without.totalHeight);
});

// An edited-files card is a bordered card, not a line: under "Subagent finished" or a tool run it
// stands the same run gap as under a reply's prose, never flush (Lucas, 2026-11-08, on a card that
// touched the "Subagent finished" line above it).
test("an edited-files card stands the run gap from the lines and prose around it", () => {
  const card = row("card", "activity", {
    items: [
      {
        kind: "tool",
        text: "Edit",
        tool: { id: "e", title: "Edit", kind: "edit", status: "completed" },
      },
    ],
  });
  const done = row("done", SUBAGENT_DONE, {
    subagents: [{ id: "s", parent: null, name: "s", state: "completed", startedAt: 0, endedAt: 1 }],
  });
  const marks = layoutConversation([done, card, answer], 720).marks!;
  expect([marks[0], marks[1]]).toEqual([MARK_STATUS, MARK_CARD]);
  for (const line of [MARK_STATUS, MARK_STEP, MARK_MESSAGE]) {
    expect(transcriptGap(line, MARK_CARD)).toBe(TRANSCRIPT_RUN_GAP);
    expect(transcriptGap(MARK_CARD, line)).toBe(TRANSCRIPT_RUN_GAP);
  }
  const placed = layoutConversation([done, card], 720);
  expect(placed.tops[1]! - placed.heights[0]!).toBe(TRANSCRIPT_RUN_GAP);
  const underReply = layoutConversation([answer, card], 720);
  expect(underReply.gaps![1]).toBe(placed.gaps![1]!);
  // Toward a footer row and a prompt it keeps a step row's gaps.
  expect(transcriptGap(MARK_CARD, MARK_FOOTER_ROW)).toBe(TRANSCRIPT_FOOTER_GAP);
  expect(transcriptGap(MARK_CARD, MARK_PROMPT)).toBe(TRANSCRIPT_TURN_GAP);
});

for (const status of ["cancelled", "interrupted"])
  test(`${status} resume metadata reserves no Continue-only footer band`, () => {
    const stopped = row("stopped-footer", "turnSummary", { status, durationMs: 5_000, resumable: true });
    const plain = { ...stopped, resumable: undefined };
    expect(isOverlayFooter(stopped)).toBe(true);
    expect(finalFooterId([stopped])).toBeUndefined();
    expect(rowMark(stopped)).toBe(MARK_FOOTER);
    expect(layoutConversation([stopped], 720).heights[0]).toBe(0);
    expect(layoutConversation([stopped], 720)).toEqual(layoutConversation([plain], 720));
    expect(stopped.resumable).toBe(true);
    const withReply = { ...stopped, text: "A partial reply." };
    expect(rowMark(withReply)).toBe(MARK_FOOTER_ROW);
    expect(layoutConversation([withReply], 720)).toEqual(
      layoutConversation([{ ...withReply, resumable: undefined }], 720),
    );
  });

test("failed continuable recovery keeps its existing footer geometry", () => {
  const failed = row("failed-footer", "turnSummary", { status: "failed", error: "Overloaded", continuable: true });
  expect(isOverlayFooter(failed)).toBe(false);
  expect(layoutConversation([failed], 720).heights[0]).toBeGreaterThan(0);
  expect(layoutConversation([{ ...failed, resumable: true }], 720)).toEqual(layoutConversation([failed], 720));
});
