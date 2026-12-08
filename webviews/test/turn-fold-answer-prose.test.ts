// l10n-allow-file: test fixture prompts, replies and calls, not shipped UI.
// A closed "Worked for" may hide calls and narration, never the turn's answer prose (Leo: "bro the
// text getting overly hidden bug is here again"). His shape: a Claude turn wrote a bulleted answer,
// sent it on with one SendMessage, then said one short sentence; once it ended, the closed "Worked
// for 16s" swallowed the answer and only the short sentence stayed beside it. #42279 fixed this
// first; #47642 made "final answer only" the default arm and folded it again. Each case below runs
// under every turnFoldReplies arm, so a later default flip cannot fold the answer silently.
// Gallery: agent-pane.substantive-answer-fold.
import { afterEach, expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { isSubstantiveReply, turnViewFrom, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import { activity, assistant, summary, tool, user } from "../src/gallery/fixtures/acpmux";

const ANSWER =
  "Prism could use drumsd's approach, though not its CRIU part. This is from reading drumsd's design notes, not from running it.\n\n" +
  "- **The relevant part is how it gives each environment its own files.** Every environment gets a cheap private top layer over one shared read-only base.\n" +
  "- **The less likely part is forking a warm process.** drumsd can freeze a running environment and start copies of it.\n" +
  "- **What to skip:** drumsd itself and its tenant isolation.\n\n" +
  "I'm passing this to the helper switching Prism views on by default.";
const RECEIPT =
  "I've sent the Prism helper the comparison. It's an extra measurement and doesn't hold up landing prism#40.";

const send = (minutes: number) =>
  activity(
    [
      tool("SendMessage", "other", "completed", {
        inputSummary: JSON.stringify({
          to: "prism-views-default",
          message: "An extra input for prism#40 (P3 mounts).",
        }),
      }),
    ],
    minutes,
  );
const bash = (minutes: number) =>
  activity([tool("rg drumsd docs/", "execute", "completed", { command: "rg drumsd docs/" })], minutes);

const turn = (said: string, work: AcpmuxRow, last = RECEIPT): AcpmuxRow[] => [
  user("ok, and this is pretty kosher with tos?", 30),
  assistant(said, 28),
  work,
  assistant(last, 27),
  summary(26, { durationMs: 16_000, toolCount: 1, status: "completed" }),
];

const ARMS = ["answer", "groups", "runs", "replies"] as const;
const withArm = (arm: string) => {
  globalThis.cmuxExperiments = { "turn-fold-replies": arm } as typeof globalThis.cmuxExperiments;
};
afterEach(() => {
  delete globalThis.cmuxExperiments;
});

function closed(rows: AcpmuxRow[]) {
  return turnViewFrom(rows, new Set(), { now: Date.now(), agentFamily: "claude" }).rows;
}
const texts = (rows: AcpmuxRow[]) => rows.filter((row) => row.kind === "assistant").map((row) => row.text);
const callIds = (rows: AcpmuxRow[]) => rows.flatMap((row) => row.items ?? []).flatMap((item) => item.tool?.id ?? []);

for (const arm of ARMS) {
  test(`${arm}: Leo's shape keeps the bulleted answer beside the closed fold, the SendMessage under it`, () => {
    withArm(arm);
    const rows = closed(turn(ANSWER, send(27.5)));
    expect(rows.some((row) => row.kind === WORKED && !row.foldOpen)).toBe(true);
    expect(texts(rows)).toEqual([ANSWER, RECEIPT]);
    // The answer draws once, after the fold's line and before the receipt.
    const worked = rows.findIndex((row) => row.kind === WORKED);
    const answer = rows.findIndex((row) => row.text === ANSWER);
    expect(worked).toBeLessThan(answer);
  });

  test(`${arm}: a one-line answer sent on by SendMessage stays beside the fold too`, () => {
    withArm(arm);
    const short = "Small is slower because startup dominates.";
    expect(texts(closed(turn(short, send(27.5), "I sent the question.")))).toEqual([short, "I sent the question."]);
  });

  test(`${arm}: a table answer before any call stays beside the fold on non-answer arms and collapses under answer`, () => {
    withArm(arm);
    const table = "Small is slower.\n\n| lane | time |\n| --- | ---: |\n| small | 14s |\n| huge | 3s |";
    if (arm === "answer") {
      expect(texts(closed(turn(table, bash(27.5), "Done.")))).toEqual(["Done."]);
    } else {
      expect(texts(closed(turn(table, bash(27.5), "Done.")))).toContain(table);
    }
  });
}

test("answer arm: short narration before work still folds (Lawrence)", () => {
  withArm("answer");
  const rows = closed(turn("Let me check the docs.", bash(27.5), "drumsd keeps one shared base."));
  expect(texts(rows)).toEqual(["drumsd keeps one shared base."]);
  expect(callIds(rows)).toEqual([]);
});

test("isSubstantiveReply reads structure and length, not narration", () => {
  const reply = (text: string) => assistant(text, 1);
  expect(isSubstantiveReply(reply(ANSWER))).toBe(true);
  expect(isSubstantiveReply(reply("## Result\nIt works."))).toBe(true);
  expect(isSubstantiveReply(reply("1. first\n2. second"))).toBe(true);
  expect(isSubstantiveReply(reply("x".repeat(400)))).toBe(true);
  expect(isSubstantiveReply(reply("Let me check the logs."))).toBe(false);
  expect(isSubstantiveReply(reply("Small is slower because startup dominates."))).toBe(false);
});
