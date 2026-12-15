// l10n-allow-file: test fixture replies, not shipped UI.
// A turn's footer under its answer (TurnRows.tsx TurnFooter). Leo, 2026-10-21, on a footer reading
// "Worked for 0s · pin · now" that took a full line: "IF WE 0 SECONDS THEN IT DOESNT NEED TO TAKE
// UP SPACE". A turn under a second says no "Worked for", and a footer left with only its hover
// controls (Pin, Fork) takes no line: the row is its turn gap alone. The row draws no time at its
// end, so no "Worked for" tooltip (Lawrence and Lucas, 2026-11-11 standup: no time on hover).
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { AcpmuxRow } from "../model";
import { layoutConversation } from "../model";
import { translate, type Translate } from "../i18n";
import { footerLabel, isEmptyFooter, turnView } from "./turns";
import {
  MARK_FOOTER_ROW,
  MARK_STEP,
  MARK_WORKED,
  TRANSCRIPT_FOOTER_CONTROL,
  TRANSCRIPT_FOOTER_GAP,
  rowMark,
  transcriptGap,
} from "../transcriptGrid";
import { TurnFooter, WorkedFor } from "./TurnRows";
import { CapacityWaitContext } from "../capacityWait";

const t: Translate = (key, values) => translate(key, values, "en");

const footer = (fields: Partial<AcpmuxRow>): AcpmuxRow => ({
  id: "summary",
  version: 1,
  at: 1_000,
  kind: "turnSummary",
  status: "completed",
  ...fields,
});

test("a turn under a second says no Worked for", () => {
  for (const durationMs of [0, 1, 999]) {
    const row = footer({ durationMs });
    expect(footerLabel(t, row)).toBeUndefined();
    expect(renderToStaticMarkup(<TurnFooter row={row} />)).not.toContain("Worked for");
  }
});

test("a 5 s turn draws no Worked for in its footer row and its age only after the buttons", () => {
  // Leo, 2026-11-02: "this should not be placed in front of the copy/whatever buttons. those buttons
  // should always just be there left aligned". Lawrence, 2026-11-11 standup: "when I hover, the time
  // shows up on the right, which I don't think is good".
  const row = footer({
    durationMs: 5_000,
    text: "Done.",
    tokens: { output: 359, input: 1_000, cacheRead: 327_800, cacheWrite: 0 },
  });
  expect(footerLabel(t, row)).toBe("Worked for 5s");
  const markup = renderToStaticMarkup(<TurnFooter row={row} />);
  expect(markup).not.toContain("cv-turn-summary");
  expect(markup).toMatch(/<span class="cv-message-footer-row cv-turn-footer-row"><span class="cv-turn-action-group">/);
  // Its age at the row's end, shown on hover (Leo, 2026-11-22, over Lawrence's 2026-11-11 no-time footer: "you hover and you get the timing"), with no tooltip of Worked for and the token rows.
  expect(markup.indexOf("cv-turn-time")).toBeGreaterThan(markup.indexOf("cv-turn-action-group"));
  expect(markup).not.toContain("data-tooltip-detail");
  expect(markup).not.toContain("Worked for");
});

// Leo, 2026-11-02, on "Worked for" drawn in front of Copy: "this should not be placed in front of
// the copy/whatever buttons. those buttons should always just be there left aligned". The time and
// its Worked for tooltip went (Lawrence and Lucas, 2026-11-11 standup); the age came back after the
// buttons, shown on hover (Leo, 2026-11-22, over Lawrence's 2026-11-11 no-time footer: "you hover and you get the timing").
test("the buttons lead the footer row, then its age, with no Worked for", () => {
  const markup = renderToStaticMarkup(<TurnFooter row={footer({ durationMs: 5_000, text: "Done." })} />);
  const group = markup.indexOf("cv-turn-action-group");
  expect(group).toBeGreaterThan(-1);
  expect(markup.indexOf("Copy")).toBeGreaterThan(group);
  expect(markup.indexOf("cv-turn-time")).toBeGreaterThan(markup.indexOf("Copy"));
  expect(markup).not.toContain("Worked for");
});

test("a turn stopped within a second still says it stopped", () => {
  expect(footerLabel(t, footer({ durationMs: 400, status: "cancelled", stopCause: "person" }))).toBe(
    "You stopped after 0s",
  );
});

test("a turn whose work folds under Worked for says nothing in its footer", () => {
  expect(footerLabel(t, footer({ durationMs: 5_000, folded: true }))).toBeUndefined();
});

test("a footer with only hover controls is empty; one with an answer or a failure is not", () => {
  expect(isEmptyFooter(footer({ durationMs: 0 }))).toBe(true);
  expect(isEmptyFooter(footer({ durationMs: 5_000, folded: true }))).toBe(true);
  expect(isEmptyFooter(footer({ durationMs: 0, text: "Done." }))).toBe(false);
  // Its Worked for is the time's tooltip now, so it no longer keeps the line.
  expect(isEmptyFooter(footer({ durationMs: 5_000 }))).toBe(true);
  expect(isEmptyFooter(footer({ durationMs: 0, status: "failed", error: "boom" }))).toBe(false);
  expect(renderToStaticMarkup(<TurnFooter row={footer({ durationMs: 0 })} />)).toContain("cv-turn-actions--empty");
  expect(renderToStaticMarkup(<TurnFooter row={footer({ durationMs: 0, text: "Done." })} />)).not.toContain(
    "cv-turn-actions--empty",
  );
});

const prompt = (id: string): AcpmuxRow => ({ id, version: 1, at: 0, kind: "user", text: "Next" });

test("an empty footer adds no line; a footer with an answer is its 32 line of buttons", () => {
  // An empty footer's hover controls lie over the gap: no height, between two prompts or at the end.
  expect(layoutConversation([prompt("p"), footer({ durationMs: 0 }), prompt("q")], 720).heights[1]).toBe(0);
  expect(layoutConversation([prompt("p"), footer({ durationMs: 0 })], 720).heights[1]).toBe(0);
  // A footer with an answer to copy is a row of its own, ChatGPT's 32 buttons (design/transcript-spacing.md).
  expect(layoutConversation([prompt("p"), footer({ durationMs: 0, text: "Done." }), prompt("q")], 720).heights[1]).toBe(
    TRANSCRIPT_FOOTER_CONTROL,
  );
});

// Leo, 2026-11-02: "this spacing would be good + the latest copy buttons auto showing when the turn
// is done like chatgpt". The chat's last turn that spoke and then ended on a run of commands drew an
// empty footer: no buttons, a blank band where they go. Its row is a real 32 line now, 8 under the
// run, whose Copy copies the turn; an earlier such turn keeps its hover-only footer.
test("the chat's last turn that ended on work has a row of its own, 8 under the run", () => {
  const rows = [
    { id: "p", version: 1, at: 0, kind: "user", text: "Check what's installed" },
    { id: "a", version: 1, at: 1, kind: "assistant", text: "I'll check the installed apps." },
    {
      id: "w",
      version: 1,
      at: 2,
      kind: "activity",
      items: [
        { kind: "tool", text: "", tool: { toolCallId: "t1", title: "ls", kind: "execute", status: "completed" } },
      ],
    },
    { id: "s", version: 1, at: 3, kind: "turnSummary", status: "completed", durationMs: 5_000, toolCount: 1 },
  ] as AcpmuxRow[];
  const drawn = turnView(rows, new Set(), { agentFamily: "claude", now: 10_000 });
  const at = drawn.findIndex((row) => row.kind === "turnSummary");
  const last = drawn[at]!;
  expect(last.text).toBeUndefined();
  expect(last.turnCopy?.length).toBeGreaterThan(0);
  expect(isEmptyFooter(last)).toBe(false);
  expect(rowMark(last)).toBe(MARK_FOOTER_ROW);
  expect(renderToStaticMarkup(<TurnFooter row={last} />)).not.toContain("cv-turn-actions--empty");
  const layout = layoutConversation(drawn, 720);
  expect(layout.heights[at]).toBe(TRANSCRIPT_FOOTER_CONTROL);
  const above = at - 1;
  // The run folds under "Worked for": its own 8 under its rule stands in for the 8, as over a reply
  // (transcriptGrid.ts MARK_WORKED), so the stack adds no gap; under an open run's last line, the 8.
  expect(drawn[above]!.kind).toBe("worked");
  expect(layout.tops[at]! - (layout.tops[above]! + layout.heights[above]!)).toBe(0);
  expect(transcriptGap(MARK_WORKED, MARK_FOOTER_ROW)).toBe(0);
  expect(transcriptGap(MARK_STEP, MARK_FOOTER_ROW)).toBe(TRANSCRIPT_FOOTER_GAP);
  // Once a prompt follows, the turn keeps its row: it never collapses and shifts the transcript (Leo,
  // 2026-11-14: "the copy sometimes disappears entirely? which causes big shifts").
  const later = turnView(
    [...rows, { id: "q", version: 1, at: 4, kind: "user", text: "Next" } as AcpmuxRow],
    new Set(),
    {
      agentFamily: "claude",
      now: 10_000,
    },
  );
  const kept = later.findIndex((row) => row.kind === "turnSummary");
  expect(isEmptyFooter(later[kept]!)).toBe(false);
  expect(layoutConversation(later, 720).heights[kept]).toBe(TRANSCRIPT_FOOTER_CONTROL);
});

// Leo, 2026-11-14: "the copy sometimes disappears entirely? which causes big shifts. it happens often
// when scrolling up and stuff loads". A finished turn paged in from history without its prompt (the
// page starts mid-turn) drew acpmux's bare summary, which has no answer, so its action row was
// missing until the older page brought the prompt and the row appeared, pushing everything below.
test("a finished turn paged in without its prompt has its action row, at the height it has live", () => {
  const work = (id: string, at: number) =>
    ({
      id,
      version: 1,
      at,
      kind: "activity",
      items: [{ kind: "tool", text: "", tool: { id, title: "ls", kind: "execute", status: "completed" } }],
    }) as AcpmuxRow;
  const reply = (id: string, at: number, text: string) =>
    ({ id, version: 1, at, kind: "assistant", text }) as AcpmuxRow;
  const summary = (id: string, at: number) =>
    ({ id, version: 1, at, kind: "turnSummary", status: "completed", durationMs: 5_000, toolCount: 1 }) as AcpmuxRow;
  const next = { id: "q", version: 1, at: 100, kind: "user", text: "Next" } as AcpmuxRow;
  const options = { agentFamily: "claude" as const, now: 10_000 };
  for (const body of [
    // Ends on its answer.
    [reply("a", 2, "Looking."), work("w", 3), reply("b", 4, "All set."), summary("s", 5)],
    // Spoke, then ended on work.
    [reply("a", 2, "I'll check the installed apps."), work("w", 3), summary("s", 5)],
  ]) {
    const whole = [{ id: "p", version: 1, at: 1, kind: "user", text: "Check" } as AcpmuxRow, ...body, next];
    // The page starts after the prompt: the turn's rows and the next prompt, its own prompt not yet in.
    const paged = [...body, next];
    const footerHeight = (rows: AcpmuxRow[]) => {
      const drawn = turnView(rows, new Set(), options);
      const at = drawn.findIndex((row) => row.id === "s");
      const markup = renderToStaticMarkup(<TurnFooter row={drawn[at]!} />);
      expect(markup).toContain("cv-turn-actions");
      expect(markup).not.toContain("cv-turn-actions--empty");
      expect(markup).toContain("cv-turn-footer-row");
      return layoutConversation(drawn, 720).heights[at];
    };
    expect(footerHeight(paged)).toBe(TRANSCRIPT_FOOTER_CONTROL);
    expect(footerHeight(paged)).toBe(footerHeight(whole));
  }
});

test("the retry hint only marks a completed edit with a known non-empty patch", () => {
  const prompt = { id: "p", version: 1, at: 0, kind: "user", text: "Update the file" } as AcpmuxRow;
  const summary = { id: "s", version: 1, at: 3, kind: "turnSummary", status: "completed" } as AcpmuxRow;
  const edit = (
    status: string,
    oldText?: string,
    newText = "after",
    fragment?: true,
    canonical?: string,
    path = "/repo/file.ts",
  ): AcpmuxRow => ({
    id: `edit-${status}-${oldText ?? "unknown"}`,
    version: 1,
    at: 2,
    kind: "activity",
    items: [
      {
        kind: "tool",
        text: "",
        tool: {
          id: "tool",
          title: "Edit file.ts",
          kind: "edit",
          status,
          diffs: [
            {
              path,
              ...(oldText === undefined ? {} : { oldText }),
              newText,
              ...(fragment && { fragment }),
              ...(canonical && { canonical }),
            },
          ],
        },
      },
    ],
  });
  const changed = turnView([prompt, edit("completed", "before"), summary], new Set(), { now: 10_000 }).find(
    (row) => row.kind === "turnSummary",
  );
  expect(changed?.changedFiles).toBe(true);

  for (const row of [
    turnView([prompt, edit("completed", "same", "same"), summary], new Set()).find(
      (item) => item.kind === "turnSummary",
    ),
    turnView([prompt, edit("failed", "before"), summary], new Set()).find((item) => item.kind === "turnSummary"),
    turnView([prompt, edit("pending", "before"), summary], new Set()).find((item) => item.kind === "turnSummary"),
    turnView([prompt, edit("completed", undefined, "new file"), summary], new Set()).find(
      (item) => item.kind === "turnSummary",
    ),
    turnView(
      [prompt, edit("completed", "before", "after"), edit("completed", "after", "before"), summary],
      new Set(),
    ).find((item) => item.kind === "turnSummary"),
    turnView(
      [prompt, edit("completed", "before", "after"), edit("completed", undefined, "before"), summary],
      new Set(),
    ).find((item) => item.kind === "turnSummary"),
    turnView(
      [prompt, edit("completed", undefined, "after"), edit("completed", "after", "before"), summary],
      new Set(),
    ).find((item) => item.kind === "turnSummary"),
    turnView(
      [prompt, edit("completed", "before", "after"), edit("completed", "after", "before", true), summary],
      new Set(),
    ).find((item) => item.kind === "turnSummary"),
    turnView(
      [
        prompt,
        edit("completed", "before", "after", undefined, undefined, "file.ts"),
        edit("completed", "after", "before", undefined, "/repo/file.ts", "file.ts"),
        summary,
      ],
      new Set(),
    ).find((item) => item.kind === "turnSummary"),
    turnView([prompt, edit("completed", undefined, "partial", true), summary], new Set()).find(
      (item) => item.kind === "turnSummary",
    ),
  ])
    expect(row?.changedFiles).toBeUndefined();
});

test("a work-only turn that said nothing has nothing to copy and stays empty; one that spoke keeps its row", () => {
  expect(isEmptyFooter(footer({ retryable: true }))).toBe(true);
  expect(isEmptyFooter(footer({}))).toBe(true);
  expect(isEmptyFooter(footer({ retryable: true, turnCopy: [{ text: "I'll check." }] }))).toBe(false);
  // Not the chat's last turn any more: the row stays, so nothing above it moves.
  expect(isEmptyFooter(footer({ turnCopy: [{ text: "I'll check." }] }))).toBe(false);
  expect(rowMark(footer({ turnCopy: [{ text: "I'll check." }] }))).toBe(MARK_FOOTER_ROW);
});

test("a held summary carries its daemon turn id onto the worked header", () => {
  const rows = turnView(
    [
      { id: "prompt", version: 1, at: 0, kind: "user", text: "Run it" },
      {
        id: "summary",
        version: 1,
        at: 1,
        kind: "turnSummary",
        status: "failed",
        turnId: "held-turn",
        durationMs: 2_000,
      },
    ] as AcpmuxRow[],
    new Set(),
    { agentFamily: "claude", now: 2_000 },
  );
  expect(rows.find((row) => row.kind === "turnSummary")?.turnId).toBe("held-turn");
});

test("a turn held for capacity marks its footer waiting, so the last reply's rest rule skips it", () => {
  // conversation.css shows the chat's last footer at rest (`acpmux-row--final-footer`) except
  // `cv-turn-actions--waiting`: the calm wait card stays alone (Lucas, 2026-11-26).
  const row = footer({ status: "failed", turnId: "turn-1", error: "overloaded" });
  const markup = renderToStaticMarkup(
    <CapacityWaitContext.Provider value={{ reason: "capacity", turnId: "turn-1" }}>
      <TurnFooter row={row} />
    </CapacityWaitContext.Provider>,
  );
  expect(markup).toContain("cv-turn-actions cv-turn-actions--waiting");
  expect(markup).not.toContain("cv-turn-actions--failed");
  // Another turn's wait leaves this failed footer as it was.
  const other = renderToStaticMarkup(
    <CapacityWaitContext.Provider value={{ reason: "capacity", turnId: "turn-2" }}>
      <TurnFooter row={row} />
    </CapacityWaitContext.Provider>,
  );
  expect(other).toContain("cv-turn-actions--failed");
  expect(other).not.toContain("cv-turn-actions--waiting");
});

// A stored failure is still useful history; the daemon's exact turn id is what makes it a hold.
test("a capacity-only turn stays calm even with the old off appearance override", () => {
  const previous = globalThis.cmuxExperiments;
  globalThis.cmuxExperiments = { ...previous, "capacity-wait": "off" };
  try {
    const row = footer({
      status: "failed",
      turnId: "held",
      durationMs: 1_583_000,
      error: "429 capacity exhausted",
    });
    for (const groupedHelpers of [false, true]) {
      const markup = renderToStaticMarkup(
        <CapacityWaitContext.Provider value={{ reason: "capacity", turnId: "held", groupedHelpers }}>
          <WorkedFor row={row} expanded={false} onToggle={() => {}} />
          <TurnFooter row={row} />
        </CapacityWaitContext.Provider>,
      );
      expect(markup).not.toContain("Failed after");
      expect(markup).toContain("Worked for");
      expect(markup).not.toContain("cv-turn-error__icon");
      expect(markup).not.toContain("cv-turn-actions--failed");
      expect(markup.includes("cv-capacity-wait__line")).toBe(!groupedHelpers);
    }
    const other = renderToStaticMarkup(
      <CapacityWaitContext.Provider value={{ reason: "capacity", turnId: "different", groupedHelpers: true }}>
        <WorkedFor row={row} expanded={false} onToggle={() => {}} />
        <TurnFooter row={row} />
      </CapacityWaitContext.Provider>,
    );
    expect(other).toContain("Failed after");
    expect(other).toContain("cv-turn-error__icon");
  } finally {
    if (previous === undefined) delete globalThis.cmuxExperiments;
    else globalThis.cmuxExperiments = previous;
  }
});

// Leo, 2026-11-30 (ask-8789813421), on a failed turn whose error card went once the chat went on,
// leaving a bare Fork glyph in its own line: "EITHER KEEP THE RENDER OR REMOVE THE SPACE IT AND ITS
// ICONS WOULDVE TAKEN UP".
test("a failed turn that said nothing draws no footer once its card is gone", () => {
  const failedRow = footer({ status: "failed", error: "boom", seq: 4, toolCount: 0 });
  const live = renderToStaticMarkup(<TurnFooter row={failedRow} />);
  expect(live).toContain("cv-turn-actions--failed");
  expect(renderToStaticMarkup(<TurnFooter row={{ ...failedRow, recovered: true }} />)).toBe("");
  // One that spoke keeps its row (Copy) after its card goes.
  const spoke = renderToStaticMarkup(<TurnFooter row={{ ...failedRow, text: "Half an answer", recovered: true }} />);
  expect(spoke).toContain("cv-turn-actions");
});

// Leo, 2026-12-01 (ask-0242614a7c), on Fork buttons left standing under turns that failed
// mid-work once their error cards expired: "these errant fork buttons need to go. i assume errors
// occured in teh middle, and then they expired, but the space reserved for them and the fork buttons
// shold also leav eif they expired."
test("a failed turn that did work goes back to a hover-only footer of no height once its card expired", () => {
  const midWork = footer({
    status: "failed",
    error: "stream timed out",
    seq: 4,
    toolCount: 3,
    turnCopy: [{ kind: "tool", text: "Read a.ts" }] as never,
  });
  // Live: the card and the failed line, always shown.
  expect(renderToStaticMarkup(<TurnFooter row={midWork} />)).toContain("cv-turn-actions--failed");
  expect(isEmptyFooter(midWork)).toBe(false);
  // Expired: no failed line, and the footer lays over the turn gap (no reserved line).
  const expired = { ...midWork, recovered: true as const };
  const markup = renderToStaticMarkup(<TurnFooter row={expired} />);
  expect(markup).not.toContain("cv-turn-actions--failed");
  expect(markup).toContain("cv-turn-actions--empty");
  expect(isEmptyFooter(expired)).toBe(true);
  // An expired one that answered keeps its Copy row, hover-only like any answer's.
  const answered = { ...expired, text: "Half an answer" };
  const spoke = renderToStaticMarkup(<TurnFooter row={answered} />);
  expect(spoke).not.toContain("cv-turn-actions--failed");
  expect(spoke).not.toContain("cv-turn-actions--empty");
  expect(isEmptyFooter(answered)).toBe(false);
});
