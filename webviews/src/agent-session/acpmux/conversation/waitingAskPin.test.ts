// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// https://github.com/manaflow-ai/cmux/issues/38964: a question the agent asked waits on the person
// above the composer in one place. In Transcript view the composer hat never holds it (hatModel.ts);
// once a prompt of any kind follows it, it pins under "Needs your input" (PendingAsks.tsx), with its
// Dismiss. Whether a prompt followed is read from the turns (turns.ts `markLater`), not the drawn
// rows, which can hide it: another agent's message steered into the asking turn draws no prompt row
// after the card. Before, that left the question in neither place: not in the hat, not pinned. The
// other cases (a folded Codex turn, a batch of messages, a failed send) guard the same rule.
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { hatQuestions } from "../question/hatModel";
import { turnViewFrom, waitingAsks } from "./turns";
import { askKey, shownAsks } from "./waitingAskStore";

let at = 0;
const line = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
  ({ id, version: 1, at: (at += 1000), kind, ...extra }) as AcpmuxRow;
const ASK = "Read the lock path.\n\n[taste] Do you mean computer use, still working while the Mac is locked?";
const QUESTION = "Do you mean computer use, still working while the Mac is locked?";
const asked = () => [
  line("p1", "user", { text: "Why does capture stop on lock?" }),
  line("a1", "assistant", { text: ASK }),
  line("s1", "turnSummary", { status: "completed" }),
];
const peer = (id: string, text: string) =>
  line(id, "user", {
    text,
    untyped: true,
    incoming: { kind: "message", message: { name: "ci-lane", text, raw: text } },
  } as Partial<AcpmuxRow>);
const questionOf = (card: AcpmuxRow) => card.nextStep?.ask.question;

/// Where the question shows above the composer: pinned (PendingAsks.tsx) and in the Transcript hat.
const surfaces = (
  rows: readonly AcpmuxRow[],
  working = false,
  { agentFamily, open }: { agentFamily?: string; open?: string } = {},
) => {
  const view = turnViewFrom(rows, new Set(open ? [open] : []), { working, ...(agentFamily && { agentFamily }) });
  const hat = hatQuestions({ sessionId: "chat", nextStepOwner: "chat", rows: view.rows, sessions: [], asks: [] });
  return { hat: hat.map((question) => question.prompt), pinned: waitingAsks(view).map(questionOf) };
};

describe("a waiting question pins above the composer once any prompt follows it", () => {
  test("the chat's last row: not pinned (the card under the reply is the last thing drawn)", () => {
    expect(surfaces(asked())).toEqual({ hat: [], pinned: [] });
  });

  test("another agent's message opened a turn after it: pinned, while that turn runs and after", () => {
    const opened = [...asked(), peer("m1", "Pushed abc123; the focused checks are running.")];
    expect(surfaces([...opened, line("a2", "assistant", { text: "Reading" })], true)).toEqual({
      hat: [],
      pinned: [QUESTION],
    });
    const ended = [
      ...opened,
      line("a2", "assistant", { text: "Noted." }),
      line("s2", "turnSummary", { status: "completed" }),
    ];
    expect(surfaces(ended)).toEqual({ hat: [], pinned: [QUESTION] });
  });

  test("two other agents' messages after it, which draw as one line: pinned", () => {
    const rows = [
      ...asked(),
      peer("m1", "Pushed abc123."),
      peer("m2", "The focused checks are green."),
      line("a2", "assistant", { text: "Noted." }),
      line("s2", "turnSummary", { status: "completed" }),
    ];
    expect(surfaces(rows)).toEqual({ hat: [], pinned: [QUESTION] });
  });

  test("a Codex turn another agent started: pinned while it runs and after, its Worked for open or closed", () => {
    const opened = [
      ...asked(),
      peer("m1", "Pushed abc123."),
      line("t1", "activity", { items: [] } as Partial<AcpmuxRow>),
    ];
    const codex = { agentFamily: "codex" };
    expect(surfaces([...opened, line("a2", "assistant", { text: "Reading" })], true, codex)).toEqual({
      hat: [],
      pinned: [QUESTION],
    });
    const ended = [
      ...opened,
      line("a2", "assistant", { text: "Noted." }),
      line("s2", "turnSummary", { status: "completed" }),
    ];
    // Closed, the Worked for folds the other agent's prompt in: no prompt row is drawn after the card.
    expect(surfaces(ended, false, codex)).toEqual({ hat: [], pinned: [QUESTION] });
    expect(surfaces(ended, false, { ...codex, open: "worked-m1" })).toEqual({ hat: [], pinned: [QUESTION] });
  });

  // Review of https://github.com/manaflow-ai/cmux/pull/38994 (F1): acpmux steered another agent's
  // message into the turn that asked; it neither opens a turn nor is unsent.
  test("another agent's message steered into the asking turn: pinned", () => {
    const rows = [
      line("p1", "user", { text: "Why does capture stop on lock?" }),
      line("a1", "assistant", { text: ASK }),
      { ...peer("m1", "Pushed abc123; CI is running."), steer: "landed" } as AcpmuxRow,
      line("a2", "assistant", { text: "Noted, CI is running." }),
      line("s1", "turnSummary", { status: "completed" }),
    ];
    expect(surfaces(rows)).toEqual({ hat: [], pinned: [QUESTION] });
  });

  // A wrap-up card is drawn under the turn's last reply (over the live line while it runs): the chat's
  // last row, so pinning it would show the question twice (cmux#38964's report).
  test("another agent's message steered in after a wrap-up call, then answered: the card is the last row, not pinned", () => {
    const wrapUp = () =>
      line("w1", "activity", {
        items: [
          {
            id: "w1-call",
            tool: {
              id: "w1-call",
              title: "mcp__acpmux__wrap_up",
              kind: "other",
              status: "completed",
              inputSummary: JSON.stringify({ recap: "Read the lock path.", ask: QUESTION, actions: ["Yes", "No"] }),
            },
          },
        ],
      } as unknown as Partial<AcpmuxRow>);
    const rows = [
      line("p1", "user", { text: "Why does capture stop on lock?" }),
      line("a1", "assistant", { text: "Read the lock path." }),
      wrapUp(),
      { ...peer("m1", "Pushed abc123; CI is running."), steer: "landed" } as AcpmuxRow,
      line("a2", "assistant", { text: "Noted, CI is running." }),
    ];
    expect(surfaces(rows, true)).toEqual({ hat: [], pinned: [] });
    const ended = [...rows, line("s1", "turnSummary", { status: "completed" })];
    const drawn = turnViewFrom(ended, new Set()).rows.filter((row) => row.kind !== "turnSummary");
    expect(drawn.at(-1)?.nextStep?.ask.question).toBe(QUESTION);
    expect(surfaces(ended)).toEqual({ hat: [], pinned: [] });
  });

  // An activity row's time is when its first item started: a message steered in after a Bash call
  // and before the wrap-up call that joined the same row came before the question.
  test("another agent's message steered in before the wrap-up call in the same activity row: not pinned", () => {
    const p1 = line("p1", "user", { text: "Why does capture stop on lock?" });
    const w1 = line("w1", "activity");
    const m1 = { ...peer("m1", "Pushed abc123; CI is running."), steer: "landed" } as AcpmuxRow;
    const call = (id: string, title: string, startedAt: number, inputSummary?: string) => ({
      id,
      kind: "tool",
      tool: { id, title, kind: "other", status: "completed", startedAt, ...(inputSummary && { inputSummary }) },
    });
    const asking = {
      ...w1,
      items: [
        call("w1-ls", "ls", w1.at),
        call(
          "w1-call",
          "mcp__acpmux__wrap_up",
          m1.at + 500,
          JSON.stringify({ recap: "Read the lock path.", ask: QUESTION, actions: ["Yes", "No"] }),
        ),
      ],
    } as unknown as AcpmuxRow;
    const rows = [p1, asking, m1, line("a2", "assistant", { text: "Read the lock path." })];
    expect(surfaces(rows, true)).toEqual({ hat: [], pinned: [] });
    expect(surfaces([...rows, line("s1", "turnSummary", { status: "completed" })])).toEqual({ hat: [], pinned: [] });
  });

  // A cmux_exec script's wrap-up is read from its call log once the script ends: a message steered in
  // while the script still ran other work came before the question.
  test("another agent's message steered in while a cmux_exec script ran, before it wrapped up: not pinned", () => {
    const p1 = line("p1", "user", { text: "Why does capture stop on lock?" });
    const w1 = line("w1", "activity");
    const m1 = { ...peer("m1", "Pushed abc123; CI is running."), steer: "landed" } as AcpmuxRow;
    const shown = { recap: "Read the lock path.", ask: QUESTION, actions: ["Yes", "No"] };
    const script = {
      ...w1,
      items: [
        {
          id: "w1-exec",
          kind: "tool",
          tool: {
            id: "w1-exec",
            title: "mcp__cmux__cmux_exec",
            kind: "other",
            status: "completed",
            startedAt: w1.at,
            endedAt: m1.at + 500,
            inputSummary: JSON.stringify({ script: "await cmux.terminal_wait({}); await cmux.acpmux_wrap_up({})" }),
            output: JSON.stringify({
              calls: 2,
              call_log: [
                { name: "terminal_wait", ok: true },
                { name: "acpmux_wrap_up", ok: true, shown },
              ],
            }),
          },
        },
      ],
    } as unknown as AcpmuxRow;
    const rows = [p1, script, m1, line("a2", "assistant", { text: "Read the lock path." })];
    expect(surfaces(rows, true)).toEqual({ hat: [], pinned: [] });
    expect(surfaces([...rows, line("s1", "turnSummary", { status: "completed" })])).toEqual({ hat: [], pinned: [] });
  });

  test("a hidden bookkeeping notice steered into the asking turn: still the last row, not pinned", () => {
    const rows = [
      line("p1", "user", { text: "Why does capture stop on lock?" }),
      line("a1", "assistant", { text: ASK }),
      line("h1", "user", { text: "", incoming: { kind: "hidden" }, steer: "landed" } as Partial<AcpmuxRow>),
      line("s1", "turnSummary", { status: "completed" }),
    ];
    expect(surfaces(rows)).toEqual({ hat: [], pinned: [] });
  });

  test("a send that failed after it: pinned, still answerable", () => {
    expect(surfaces([...asked(), line("p2", "user", { text: "Yes", failed: true })])).toEqual({
      hat: [],
      pinned: [QUESTION],
    });
  });

  test("a bookkeeping turn that draws nothing after it: still the last row, not pinned", () => {
    const blank = [...asked(), line("b1", "user", { text: "" }), line("s2", "turnSummary", { status: "completed" })];
    expect(surfaces(blank)).toEqual({ hat: [], pinned: [] });
  });

  test("the person's reply after it: not pinned", () => {
    expect(surfaces([...asked(), line("p2", "user", { text: "Not yet" })])).toEqual({ hat: [], pinned: [] });
  });

  test("Dismiss hides the pinned question, and nothing else above the composer holds it", () => {
    const view = turnViewFrom(
      [...asked(), peer("m1", "Pushed abc123."), line("a2", "assistant", { text: "Ok." })],
      new Set(),
    );
    const [pinned] = waitingAsks(view);
    expect(pinned && questionOf(pinned)).toBe(QUESTION);
    expect(shownAsks(waitingAsks(view), new Set([askKey(pinned!)]))).toEqual([]);
  });
});
