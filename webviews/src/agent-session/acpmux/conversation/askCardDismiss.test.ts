// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// An answered ask card leaves (turns.ts `settleNextSteps`). Leo, 2026-11-29, on a "Needs your
// input" card he had answered by typing: why is this card still showing.
//
// His chat: the coordinator asked decision d-7ba2b722d3 at the end of one turn; another agent's
// message opened a second turn, which asked it again in other words ("Still waiting on you: ...");
// Leo's typed answer, queued behind that turn, quoted the first asking and picked an answer.
// Before: the typed answer's quote was not the second asking's question, so it picked nothing and
// the second card stayed a waiting "Needs your input" card; the first asking, which only another
// agent's turn followed, stayed one too.
import { beforeEach, describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { decisionOf, pickedAnswer } from "../../../chat/transcript/conversation/nextStepAsk";
import { NEXT_STEP, turnView, turnViewFrom, waitingAsks } from "../../../chat/transcript/conversation/turns";
import { resetAnswerClaims } from "../../../chat/transcript/conversation/waitingAskStore";

beforeEach(() => {
  globalThis.localStorage?.clear();
  resetAnswerClaims();
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
  ({ id, version: 1, at: (at += 1000), kind, ...extra }) as AcpmuxRow;
const prompt = (id: string, text: string) => row(id, "user", { text });
const reply = (id: string, text: string) => row(id, "assistant", { text });
const done = (id: string) => row(id, "turnSummary", { status: "completed" });
const inbound = (id: string, text: string) =>
  row(id, "user", {
    text,
    untyped: true,
    incoming: { kind: "message", message: { name: "lane-a", text, raw: text } },
  } as Partial<AcpmuxRow>);

const APPROVE = "Approve the dedicated route and client grant · d-7ba2b722d3";
const KEEP = "Keep dispatch disabled · d-7ba2b722d3";
const FIRST_Q = "Next one is d-7ba2b722d3. Should lane-b get its own grant to start the cloud click canary workflow?";
const AGAIN_Q = "Still waiting on you: should lane-b get its own grant to start the cloud click canary?";
const asking = (question: string) =>
  `Status.\n\n**[irreversible]** ${question} Only that workflow.\n- ${APPROVE}\n- ${KEEP}`;
const cards = (rows: readonly AcpmuxRow[]) => rows.filter((shown) => shown.kind === NEXT_STEP);
const live = (card: AcpmuxRow | undefined) =>
  card?.nextStep?.answer === undefined && card?.nextStep?.superseded === undefined;

/// Leo's chat up to his answer: the first asking, another agent's turn asking it again.
function askedTwice(): AcpmuxRow[] {
  at = 0;
  return [
    prompt("p1", "Next card"),
    reply("a1", asking(FIRST_Q)),
    done("s1"),
    inbound("m1", "[inbox] New messages from other agents in 4 threads."),
    reply("a2", asking(AGAIN_Q)),
    done("s2"),
  ];
}
/// His typed answer: the first asking quoted, then the answer's words.
const typed = (id: string) => prompt(id, `> Claude Code: ${FIRST_Q}\n\n${APPROVE}`);

describe("an ask card the person answered", () => {
  test("reads the decision id its answers carry", () => {
    const [card] = cards(turnView(askedTwice(), new Set()));
    expect(decisionOf(card!.nextStep!.ask)).toBe("d-7ba2b722d3");
  });

  test("a typed answer that quotes another asking settles both askings with that answer", () => {
    const rows = [...askedTwice(), typed("p2")];
    const [first, again] = cards(turnView(rows, new Set()));
    expect(again?.nextStep?.answer).toBe(APPROVE);
    expect(first?.nextStep?.answer).toBe(APPROVE);
    expect(first?.nextStep?.superseded).toBe(true);
    expect(waitingAsks(turnViewFrom(rows, new Set()))).toEqual([]);
  });

  test("a typed answer without its decision id, or with no quote, still picks it", () => {
    const [, again] = cards(turnView(askedTwice(), new Set()));
    const ask = again!.nextStep!.ask;
    expect(pickedAnswer(ask, "approve the dedicated route and client grant")).toBe(APPROVE);
    expect(pickedAnswer(ask, `> Someone: another question?\n\n${KEEP}`)).toBe(KEEP);
    expect(pickedAnswer(ask, "Something else entirely")).toBeUndefined();
  });

  test("an answer made on a later card settles the earlier asking, wherever it came", () => {
    // The person answers through a prompt that only names the decision id, after another card.
    const rows = [
      ...askedTwice(),
      inbound("m2", "CI is green."),
      reply("a3", "Built.\n\n[taste] Which look should ship?\n- Box\n- Inline"),
      done("s3"),
      prompt("p2", "Inline"),
      prompt("p3", "And go ahead on d-7ba2b722d3"),
    ];
    const [first, again, look] = cards(turnView(rows, new Set()));
    expect(first?.nextStep?.answer).toBe("And go ahead on d-7ba2b722d3");
    expect(again?.nextStep?.answer).toBe("And go ahead on d-7ba2b722d3");
    expect(look?.nextStep?.answer).toBe("Inline");
  });
});

describe("an ask card a newer turn asked again", () => {
  test("the older asking folds under the newer one, with no prompt from the person", () => {
    const [first, again] = cards(turnView(askedTwice(), new Set()));
    expect(first?.nextStep?.superseded).toBe(true);
    expect(first?.nextStep?.answer).toBeUndefined();
    // The newer asking is the one that waits.
    expect(live(again)).toBe(true);
  });

  test("the newer asking's later answer reaches the older one, row by row as the chat grows", () => {
    const before = askedTwice();
    const view = turnViewFrom(before, new Set());
    const after = turnViewFrom([...before, typed("p2")], new Set(), {}, view);
    const [first, again] = cards(after.rows);
    expect(again?.nextStep?.answer).toBe(APPROVE);
    expect(first?.nextStep?.answer).toBe(APPROVE);
  });

  test("a different question from another agent's turn still leaves the older one waiting", () => {
    at = 0;
    const rows = [
      prompt("p1", "Next card"),
      reply("a1", asking(FIRST_Q)),
      done("s1"),
      inbound("m1", "Ready to post."),
      reply("a2", "[outward] Should I post the gallery?"),
      done("s2"),
    ];
    const [first, second] = cards(turnView(rows, new Set()));
    expect(live(first)).toBe(true);
    expect(live(second)).toBe(true);
  });
});

// Leo, 2026-11-29 02:03Z: he clicked "Approve ... · d-7ba2b722d3", and the turn that click started
// asked d-7ba2b722d3 again ("Still waiting on you: ..."), which stayed a waiting "Needs your input"
// card: "why the fuck is this showing up still".
describe("an ask card asking a decision the person already answered", () => {
  function answeredThenAskedAgain(): AcpmuxRow[] {
    at = 0;
    return [
      prompt("p1", "Next card"),
      reply("a1", asking(FIRST_Q)),
      done("s1"),
      prompt("p2", APPROVE),
      reply("a2", asking(AGAIN_Q)),
      done("s2"),
    ];
  }

  test("is answered with the earlier answer, and nothing waits", () => {
    const rows = answeredThenAskedAgain();
    const [first, again] = cards(turnView(rows, new Set()));
    expect(first?.nextStep?.answer).toBe(APPROVE);
    expect(again?.nextStep?.answer).toBe(APPROVE);
    expect(waitingAsks(turnViewFrom(rows, new Set()))).toEqual([]);
  });

  test("settles the same when the asking again arrives after the view was drawn", () => {
    const rows = answeredThenAskedAgain();
    const view = turnViewFrom(rows.slice(0, 4), new Set());
    const after = turnViewFrom(rows, new Set(), {}, view);
    const [, again] = cards(after.rows);
    expect(again?.nextStep?.answer).toBe(APPROVE);
    expect(waitingAsks(after)).toEqual([]);
  });

  test("an earlier prompt that only names the decision leaves the asking waiting", () => {
    at = 0;
    const rows = [prompt("p1", "What is d-7ba2b722d3 about?"), reply("a1", asking(AGAIN_Q)), done("s1")];
    const [card] = cards(turnView(rows, new Set()));
    expect(live(card)).toBe(true);
  });
});
