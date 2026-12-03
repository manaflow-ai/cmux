// l10n-allow-file: test fixtures, not shipped UI.
// Regression check 5 (before-you-ship item 19): the renderer matrix. Every ask a chat can hold, in
// every view and at every moment, is drawn by exactly one visible renderer: the transcript's
// NextStepCard (a pinned card is that same card, lifted above the composer), the composer hat, or
// the card under the hat. cmux#72431 drew a tagged ask twice in Transcript view (cause cmux#37698:
// Messages view's hat rule leaked into Transcript view). Pure functions, no browser; the count is
// the one a person sees: transcript cards plus the hat's questions the stack does not already hold.
import { expect, test } from "bun:test";
import { NEXT_STEP, turnView, turnViewFrom, waitingAsks } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { hatQuestions } from "./hatModel";
import { hatQuestionsShown, stackCardKeys } from "./hatSeen";

type View = "transcript" | "messages";
let at = 0;
const line = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}) =>
  ({ id, version: 1, at: (at += 1000), kind, ...extra }) as AcpmuxRow;
const done = (id: string) => line(id, "turnSummary", { status: "completed" });
const peer = (id: string) =>
  line(id, "user", {
    text: "Pushed abc123.",
    untyped: true,
    incoming: { kind: "message", message: { name: "helper", text: "Pushed abc123.", raw: "Pushed abc123." } },
  } as Partial<AcpmuxRow>);
const tagged = "Ready.\n\n[taste] Is 32 px right for the live line?\nIf yes, it merges at 32.";
const wrapUpRow = line("w1", "activity", {
  items: [
    {
      id: "w1-call",
      tool: {
        id: "w1-call",
        title: "mcp__acpmux__wrap_up",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ ask: "Add it to harnessModes.ts?", actions: ["Add it", "Leave it"] }),
      },
    },
  ],
} as unknown as Partial<AcpmuxRow>);

/** How many places draw the chat's open asks, as a person counts them. */
function renderers(rows: AcpmuxRow[], view: View, opts: { working?: boolean } = {}): number {
  const messages = view === "messages";
  const shaped = messages ? rows : turnView(rows, new Set(), opts);
  const pinned = messages ? [] : waitingAsks(turnViewFrom(rows, new Set(), opts));
  const hat = hatQuestions({
    sessionId: "chat",
    nextStepOwner: "chat",
    messages,
    rows: shaped,
    sessions: [],
    asks: [],
  });
  const inHat = hatQuestionsShown(hat, new Set(), stackCardKeys(pinned, undefined)).filter((q) => !q.onCard).length;
  const cards = messages ? 0 : shaped.filter((row) => row.kind === NEXT_STEP && row.nextStep?.ask.question).length;
  return cards + inHat;
}

const states: { name: string; rows: AcpmuxRow[]; working?: boolean; expected: Record<View, number> }[] = [
  {
    name: "a tagged ask, the turn's last row",
    rows: [line("p1", "user", { text: "Ship it." }), line("a1", "assistant", { text: tagged }), done("s1")],
    expected: { transcript: 1, messages: 1 },
  },
  {
    name: "a tagged ask, then a helper's turn (pinned)",
    rows: [
      line("p1", "user", { text: "Ship it." }),
      line("a1", "assistant", { text: tagged }),
      done("s1"),
      peer("m1"),
      line("a2", "assistant", { text: "Noted." }),
      done("s2"),
    ],
    // Messages view's hat lets go of the ask once another turn ended (relevance fade).
    expected: { transcript: 1, messages: 0 },
  },
  {
    name: "a wrap-up ask while its turn runs",
    rows: [line("p1", "user", { text: "Why?" }), line("a1", "assistant", { text: "Drift." }), wrapUpRow],
    working: true,
    expected: { transcript: 1, messages: 0 },
  },
  {
    name: "a wrap-up ask after its turn ended",
    rows: [line("p1", "user", { text: "Why?" }), line("a1", "assistant", { text: "Drift." }), wrapUpRow, done("s1")],
    expected: { transcript: 1, messages: 0 },
  },
  {
    name: "no ask",
    rows: [line("p1", "user", { text: "Hi." }), line("a1", "assistant", { text: "Hello." }), done("s1")],
    expected: { transcript: 0, messages: 0 },
  },
];

for (const state of states)
  for (const view of ["transcript", "messages"] as const)
    test(`${state.name}: ${view} view draws it ${state.expected[view]} time(s), never twice`, () => {
      const count = renderers(state.rows, view, { working: state.working });
      expect(count).toBeLessThanOrEqual(1);
      expect(count).toBe(state.expected[view]);
    });
