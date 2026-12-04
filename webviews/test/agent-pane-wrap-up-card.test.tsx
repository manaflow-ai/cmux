// l10n-allow-file: test fixture prompts and agent answers, not shipped UI.
// The agent's own wrap-up call (acpmux's `wrap_up` tool, conversation/wrapUp.ts) draws as the
// next-step box at the end of the turn when the turn leaves a decision: the question with its
// answers. The recap is not drawn (the agent writes it in its answer): a recap alone is a card with
// no question, which draws nothing but still takes back an earlier question. The call's row goes. Leo, 2026-11-03, watching Claude Code Desktop: "yo
// wtf i want this kind of feature in cmux-next too".
import { describe, expect, test } from "bun:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { activity, assistant, summary, tool, user } from "../src/gallery/fixtures/acpmux";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { NEXT_STEP, turnView } from "../src/agent-session/acpmux/conversation/turns";
import { NextStepCard } from "../src/agent-session/acpmux/conversation/NextStepCard";
import { execWrapUp, isWrapUp, shownQuestion, wrapUpAsk } from "../src/agent-session/acpmux/conversation/wrapUp";
import { answerPrompt, pickedAnswer } from "../src/agent-session/acpmux/conversation/nextStepAsk";
import { nextStepCardHeight } from "../src/agent-session/acpmux/permissions/cardHeight";

const RECAP = "The grid reserves a 4:5 box while images load, so it no longer shifts. All 14 tests pass.";
const call = (input: Record<string, unknown>, title = "mcp__acpmux__wrap_up", status = "completed") =>
  tool(title, "other", status, { inputSummary: JSON.stringify(input) });

const turn = (input: Record<string, unknown>, fields: { status?: string; title?: string; answer?: boolean } = {}) =>
  [
    user("Fix the layout shift on the product grid", 6),
    ...(fields.answer === false ? [] : [assistant("Done.", 5)]),
    activity([call(input, fields.title)], 5),
    summary(5, { status: fields.status ?? "completed" }),
  ] as AcpmuxRow[];

const nextSteps = (rows: readonly AcpmuxRow[]) => rows.filter((row) => row.kind === NEXT_STEP);
const hasWrapUpRow = (rows: readonly AcpmuxRow[]) =>
  rows.some((row) => row.kind === "activity" && row.items?.some((item) => isWrapUp(item.tool)));

describe("wrapUpAsk", () => {
  test("reads the question and its answers under every name a harness gives the tool, not the recap", () => {
    const input = { recap: RECAP, ask: "Should I open a PR for this?", actions: ["Yes, open PR", "Not now"] };
    for (const title of ["mcp__acpmux__wrap_up", "mcp__cmux__acpmux_wrap_up"]) {
      const ask = wrapUpAsk(call(input, title).tool!);
      expect(ask && "recap" in ask).toBe(false);
      expect(ask?.question).toBe("Should I open a PR for this?");
      expect(ask?.options.map((option) => option.label)).toEqual(["Yes, open PR", "Not now"]);
    }
    // Codex: `{server, tool, arguments}`.
    const codex = tool("acpmux.wrap_up", "other", "completed", {
      inputSummary: JSON.stringify({ server: "acpmux", tool: "wrap_up", arguments: input }),
    });
    expect(wrapUpAsk(codex.tool!)?.question).toBe("Should I open a PR for this?");
  });

  test("a question with no answers gets Yes and Not now; a recap alone is a card with no question", () => {
    expect(wrapUpAsk(call({ recap: RECAP, ask: "Fix the cart too?" }).tool!)?.options.map((o) => o.key)).toEqual([
      "recap.yes",
      "recap.notNow",
    ]);
    expect(wrapUpAsk(call({ recap: RECAP }).tool!)).toEqual({ tag: "wrap_up", question: "", options: [], rest: "" });
  });

  // Leo, 2026-11-19, on a pinned "[trust] Trust ~/fun/cmux for the new sub-session?": "odd looking".
  test("a leading bracket word leaves the question and rides on the ask as its label", () => {
    const ask = wrapUpAsk(
      call({ recap: RECAP, ask: "[trust] Trust ~/fun/cmux for the new sub-session?", actions: ["Trust it"] }).tool!,
    );
    expect(ask?.tag).toBe("wrap_up");
    expect(ask?.label).toBe("trust");
    expect(shownQuestion(ask!)).toBe("Trust ~/fun/cmux for the new sub-session?");
    // The ask keeps the question as asked: an answer sent before the tag drew as a chip quotes it
    // whole, and still reads as this ask's answer (`answerOf`), under the same key (`askKey`).
    expect(ask?.question).toBe("[trust] Trust ~/fun/cmux for the new sub-session?");
    const saved = answerPrompt("[trust] Trust ~/fun/cmux for the new sub-session?", "Trust it", "Claude Code");
    expect(pickedAnswer(ask!, saved)).toBe("Trust it");
    // Any word counts, any case, a colon after it too; the question's first letter is capitalized.
    const outward = wrapUpAsk(call({ ask: "[Outward]: post it to the PR?" }).tool!);
    expect(outward?.label).toBe("outward");
    expect(shownQuestion(outward!)).toBe("Post it to the PR?");
    // Brackets later in the question, or a tag with nothing after it, stay as written.
    const later = wrapUpAsk(call({ ask: "Merge [trust] now?" }).tool!);
    expect(later?.label).toBeUndefined();
    expect(shownQuestion(later!)).toBe("Merge [trust] now?");
    expect(shownQuestion(wrapUpAsk(call({ ask: "[trust]" }).tool!)!)).toBe("[trust]");
    // A reference in brackets is not a tag.
    expect(wrapUpAsk(call({ ask: "[#43627] Merge it now?" }).tool!)?.label).toBeUndefined();
    // Drawn as a chip before the question, not as raw text.
    const html = renderToStaticMarkup(createElement(NextStepCard, { ask: ask!, onAnswer: () => Promise.resolve() }));
    expect(html).toContain('<span class="acpmux-next-step__tag">Trust</span>');
    expect(html).not.toContain("[trust]");
  });

  test("an empty or failed call, and other tools, are not a wrap-up", () => {
    expect(wrapUpAsk(call({}).tool!)).toBeUndefined();
    expect(wrapUpAsk(call({ recap: RECAP }, "mcp__acpmux__wrap_up", "failed").tool!)).toBeUndefined();
    expect(isWrapUp(tool("mcp__acpmux__send", "other", "completed", { inputSummary: "{}" }).tool)).toBe(false);
    expect(isWrapUp(tool("Bash", "execute", "completed", { command: "echo wrap_up" }).tool)).toBe(false);
  });
});

describe("a wrap-up in the transcript", () => {
  const input = { recap: RECAP, ask: "Should I open a PR for this?", actions: ["Yes, open PR", "Not now"] };

  test("draws the box under the answer, waiting, and drops the call's row", () => {
    const drawn = turnView(turn(input), new Set());
    const [card] = nextSteps(drawn);
    expect(card?.nextStep?.ask.question).toBe("Should I open a PR for this?");
    expect(card?.nextStep?.answer).toBeUndefined();
    expect(hasWrapUpRow(drawn)).toBe(false);
    const kinds = drawn.map((row) => row.kind);
    expect(kinds.indexOf(NEXT_STEP)).toBe(kinds.indexOf("assistant") + 1);
    expect(drawn.find((row) => row.kind === "assistant")?.text).toBe("Done.");
  });

  test("a click's prompt folds it to the answer", () => {
    const drawn = turnView([...turn(input), user("Yes, open PR", 1)], new Set());
    expect(nextSteps(drawn)[0]?.nextStep).toMatchObject({
      answer: "Yes, open PR",
      ask: { question: "Should I open a PR for this?" },
    });
  });

  test("a recap alone draws nothing: no tool row, no text, no height", () => {
    for (const rows of [turn({ recap: RECAP }), [...turn({ recap: RECAP }), user("thanks", 1)]]) {
      const drawn = turnView(rows, new Set());
      expect(hasWrapUpRow(drawn)).toBe(false);
      expect(drawn.find((row) => row.kind === "assistant")?.text).toBe("Done.");
      const steps = nextSteps(drawn);
      expect(steps.map((row) => row.nextStep?.ask.question)).toEqual([""]);
      expect(renderToStaticMarkup(createElement(NextStepCard, { ask: steps[0]!.nextStep!.ask }))).toBe("");
      expect(nextStepCardHeight(steps[0]!.nextStep!.ask, 640)).toBe(0);
      expect(JSON.stringify(drawn)).not.toContain(RECAP);
    }
  });

  test("a recap alone after a question in the same turn takes the question back", () => {
    const rows = turn(input);
    rows.splice(3, 0, activity([call({ recap: RECAP })], 5));
    const steps = nextSteps(turnView(rows, new Set()));
    expect(steps.map((row) => row.nextStep?.ask.question)).toEqual([""]);
  });

  test("a later turn's recap alone settles an older card the person moved past", () => {
    const rows = [
      ...turn(input),
      user("I opened it myself", 3),
      assistant("Noted.", 2),
      activity([call({ recap: RECAP })], 2),
      summary(2, { status: "completed" }),
    ] as AcpmuxRow[];
    const [older] = nextSteps(turnView(rows, new Set()));
    expect(older?.nextStep?.ask.question).toBe("Should I open a PR for this?");
    expect(older?.nextStep?.superseded).toBe(true);
  });

  // Leo, 2026-11-06: another agent's message answers nothing; the question stays the person's.
  test("another agent's notice after it keeps the question", () => {
    const drawn = turnView(
      [...turn(input), user("Report from a helper", 1, { incoming: { kind: "notice", text: "Done" } })],
      new Set(),
    );
    const step = nextSteps(drawn)[0]?.nextStep;
    expect(step?.ask.question).toBe("Should I open a PR for this?");
    expect(step?.answer).toBeUndefined();
  });

  test("a turn with no answer text still gets the box, after its last row", () => {
    const drawn = turnView(turn(input, { answer: false }), new Set());
    const kinds = drawn.map((row) => row.kind);
    expect(kinds.indexOf(NEXT_STEP)).toBeGreaterThanOrEqual(0);
    expect(kinds.indexOf("turnSummary")).toBeGreaterThan(kinds.indexOf(NEXT_STEP));
  });

  test("a failed or still-running wrap-up call keeps its row", () => {
    for (const status of ["failed", "in_progress"]) {
      const rows = turn(input);
      const item = call(input, "mcp__acpmux__wrap_up", status);
      rows[2] = activity([item], 5);
      expect(JSON.stringify(turnView(rows, new Set()))).toContain(item.tool!.id);
    }
  });

  test("a stopped or failed turn draws no box", () => {
    for (const status of ["cancelled", "failed"])
      expect(nextSteps(turnView(turn(input, { status }), new Set()))).toHaveLength(0);
  });

  test("goes before a tagged ask in the prose", () => {
    const rows = turn(input);
    rows[1] = assistant("Done.\n\n[outward] Post the release notes?\n- Yes\n- No", 5);
    expect(nextSteps(turnView(rows, new Set()))[0]?.nextStep?.ask.question).toBe("Should I open a PR for this?");
  });
});

describe("a wrap-up from a code-mode script", () => {
  // Default chats see only `cmux_exec`; the agent calls `cmux.acpmux_wrap_up(...)` from a script,
  // and code_mode.rs keeps what it showed in the call_log record as `shown`.
  const shown = input();
  const exec = (log: Record<string, unknown>[], script = "await cmux.acpmux_wrap_up({...})") =>
    tool("mcp__cmux__cmux_exec", "other", "completed", {
      inputSummary: JSON.stringify({ script }),
      output: JSON.stringify({ calls: log.length, call_log: log }),
    });
  const wrapped = { name: "acpmux_wrap_up", ok: true, shown };

  test("reads the card from the call_log and drops a script that only wrapped up", () => {
    const only = exec([wrapped]);
    expect(wrapUpAsk(only.tool!)?.question).toBe("Should I open a PR for this?");
    expect(execWrapUp(only.tool)?.only).toBe(true);
    const drawn = turnView(
      [
        user("Fix it", 6),
        assistant("Done.", 5),
        activity([only], 5),
        summary(5, { status: "completed" }),
      ] as AcpmuxRow[],
      new Set(),
    );
    expect(nextSteps(drawn)[0]?.nextStep?.ask.question).toBe("Should I open a PR for this?");
    expect(JSON.stringify(drawn)).not.toContain(only.tool!.id);
  });

  test("a script that wrapped up and then failed keeps its row", () => {
    const failed = exec([wrapped]);
    failed.tool = { ...failed.tool!, status: "failed" };
    const drawn = turnView(
      [
        user("Fix it", 6),
        assistant("Done.", 5),
        activity([failed], 5),
        summary(5, { status: "completed" }),
      ] as AcpmuxRow[],
      new Set(),
    );
    expect(JSON.stringify(drawn)).toContain(failed.tool.id);
  });

  test("a script that did other work keeps its row and still draws the box", () => {
    const mixed = exec([{ name: "workspace_list", ok: true }, wrapped]);
    expect(execWrapUp(mixed.tool)?.only).toBe(false);
    const drawn = turnView(
      [
        user("Fix it", 6),
        assistant("Done.", 5),
        activity([mixed], 5),
        summary(5, { status: "completed" }),
      ] as AcpmuxRow[],
      new Set(),
    );
    expect(nextSteps(drawn)).toHaveLength(1);
    // A finished turn folds its work rows; the script is still in them.
    expect(JSON.stringify(drawn)).toContain(mixed.tool!.id);
  });

  test("a failed wrap-up call, or a script that never called it, is no box", () => {
    expect(execWrapUp(exec([{ name: "acpmux_wrap_up", ok: false }]).tool)).toBeUndefined();
    expect(
      execWrapUp(exec([{ name: "workspace_list", ok: true }], "await cmux.workspace_list()").tool),
    ).toBeUndefined();
  });
});

describe("NextStepCard for a wrap-up", () => {
  test("waiting: the question and the answers, no recap", () => {
    const ask = wrapUpAsk(call(input()).tool!)!;
    const html = renderToStaticMarkup(
      createElement(NextStepCard, { ask, onAnswer: async () => undefined, registerKey: () => () => undefined }),
    );
    expect(html).not.toContain(RECAP);
    expect(html).toContain("acpmux-next-step__question");
    expect(html.match(/acpmux-next-step__answer\b/g)).toHaveLength(2);
  });

  test("an ask with no question draws nothing", () => {
    const html = renderToStaticMarkup(
      createElement(NextStepCard, {
        ask: { tag: "wrap_up", question: "", options: [], rest: "" },
        onAnswer: async () => undefined,
      }),
    );
    expect(html).toBe("");
  });
});

function input() {
  return { recap: RECAP, ask: "Should I open a PR for this?", actions: ["Yes, open PR", "Not now"] };
}
