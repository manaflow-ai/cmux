// A completed turn folds its work into one disclosure; its final answer stays in sight, and earlier
// narration folds with the work (Lawrence, 2026-11-19: "in collapsed, literally everything but
// final assistant message should be collapsed"). An earlier answer a person is meant to read (a list,
// a table, a second paragraph) never folds (Leo: "bro the text getting overly hidden bug is here
// again"; turn-fold-answer-prose.test.ts). The arms that keep every reply in sight (Leo, 2026-11-06) are tested in
// turn-fold-keeps-replies.test.ts.
// Short narration between steps folds with them. While running, intermediate dialogue remains visible.
import { afterEach, expect, test, beforeEach } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { isTakeaway, turnFoldFor, turnView, toggleTurnFold } from "../src/agent-session/acpmux/conversation/turns";

// These pin how a running turn's calls draw in sight, the `open` live arm they were written for;
// the shipped `folded` keeps them under a closed "Working for" (#50987, live-turn-folds-to-line.test.ts).
let armsBefore: typeof globalThis.cmuxExperiments;
beforeEach(() => {
  armsBefore = globalThis.cmuxExperiments;
  globalThis.cmuxExperiments = { ...armsBefore, "live-turn-work": "open" };
});
afterEach(() => {
  if (armsBefore === undefined) delete globalThis.cmuxExperiments;
  else globalThis.cmuxExperiments = armsBefore;
});

/// These cases read a steered turn as one fold (turnFoldSteered `nested-open`); its in-order default,
/// each message that came in mid-turn ending a fold, is turn-fold-in-order.test.ts's.
const oneFoldPerTurn = () => {
  globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, "turn-fold-steered": "nested-open" };
};
afterEach(() => {
  if (globalThis.cmuxExperiments) delete (globalThis.cmuxExperiments as Record<string, string>)["turn-fold-steered"];
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const ran = (id: string) =>
  row(id, "activity", {
    items: [
      {
        kind: "tool",
        text: "",
        tool: { id, title: id, kind: "execute", status: "completed" },
      },
    ],
  });
const say = (id: string, text: string) => row(id, "assistant", { text });
/// A user-facing answer with a list, as in Leo's screenshot (synthetic text).
const answer = (id: string) =>
  say(
    id,
    `${id}: the import moves your shell history, bookmarks and themes into the app.\n\nTwo things for you:\n1. Pick the profile to import.\n2. Say whether to keep the old one.`,
  );
const summary = (id = "end") => row(id, "turnSummary", { status: "completed", durationMs: 9_000 });

const drawn = (rows: AcpmuxRow[], expanded: ReadonlySet<string> = new Set(), working = false) =>
  turnView(rows, expanded, { working })
    .filter((shaped) => shaped.kind !== "date")
    .map((shaped) => `${shaped.kind}:${shaped.id}`);

/// Leo's shape: four commands, an answer with a list, two commands, an answer.
const leosTurn = () => [
  row("u", "user"),
  ran("ran-1"),
  ran("ran-2"),
  ran("ran-3"),
  ran("ran-4"),
  answer("first"),
  ran("ran-5"),
  ran("ran-6"),
  answer("second"),
  summary(),
];

test("closed, the work folds and both list answers stay in sight, in order", () => {
  expect(drawn(leosTurn())).toEqual([
    "user:u",
    "worked:worked-u",
    "assistant:first",
    "assistant:second",
    "turnSummary:end",
  ]);
});

test("the one fold opens every intermediate answer and command in order", () => {
  const rows = leosTurn();
  expect(drawn(rows, new Set(["worked-u"]))).toEqual([
    "user:u",
    "worked:worked-u",
    "activity:ran-1",
    "assistant:first",
    "activity:ran-5",
    "assistant:second",
    "turnSummary:end",
  ]);
  // Runs with nothing drawn between them are one line, holding every call in order (Leo, 2026-11-12,
  // ask-bc2af01f6e: "how come these aren't folded?"; transcript-run-seams.test.ts).
  const open = turnView(rows, new Set(["worked-u"]), {});
  expect(open.find((shaped) => shaped.id === "ran-1")?.joined).toEqual(["ran-1", "ran-2", "ran-3", "ran-4"]);
  expect(open.find((shaped) => shaped.id === "ran-5")?.joined).toEqual(["ran-5", "ran-6"]);
});

test("Find opens the fold that holds the row", () => {
  const rows = leosTurn();
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "ran-2"),
    ),
  ).toBe("worked-u");
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "ran-6"),
    ),
  ).toBe("worked-u");
});

test("short narration folds with the turn and remains separate from its tool groups when opened", () => {
  const rows = [
    row("u", "user"),
    ran("read"),
    say("check", "Let me check the host next."),
    ran("grep"),
    say("running", "Both audits still running."),
    ran("test"),
    answer("final"),
    summary(),
  ];
  expect(drawn(rows)).toEqual(["user:u", "worked:worked-u", "assistant:final", "turnSummary:end"]);
  const open = turnView(rows, new Set(["worked-u"]));
  expect(
    open.filter((shaped) => shaped.kind === "activity" || shaped.kind === "assistant").map((shaped) => shaped.id),
  ).toEqual(["read", "check", "grep", "running", "test", "final"]);
  expect(open.find((shaped) => shaped.id === "check")?.text).toBe("Let me check the host next.");
  expect(open.find((shaped) => shaped.id === "running")?.text).toBe("Both audits still running.");
});

test("long reply, then a tool, then 'Pushed.': the long reply stays visible beside the closed fold", () => {
  const rows = [row("u", "user"), ran("read"), answer("reply"), ran("git push"), say("pushed", "Pushed."), summary()];
  expect(drawn(rows)).toEqual(["user:u", "worked:worked-u", "assistant:reply", "assistant:pushed", "turnSummary:end"]);
  // Opened, the long reply reads in its place among the work.
  expect(drawn(rows, new Set(["worked-u"]))).toEqual([
    "user:u",
    "worked:worked-u",
    "activity:read",
    "assistant:reply",
    "activity:git push",
    "assistant:pushed",
    "turnSummary:end",
  ]);
});

test("an answer with a table before a tool and its short receipt stays visible, live and ended", () => {
  const substantive = say(
    "answer-before-tool",
    "Small is slower because startup dominates.\n\n| lane | time |\n| --- | ---: |\n| small | 14s |\n| huge | 3s |\n\nThe larger lane amortizes the setup cost.",
  );
  const rows = [row("u", "user"), substantive, ran("ask-lane"), say("receipt", "I sent the question."), summary()];
  expect(drawn(rows)).toEqual([
    "user:u",
    "worked:worked-u",
    "assistant:answer-before-tool",
    "assistant:receipt",
    "turnSummary:end",
  ]);
  // The live projection uses the same rows before a summary arrives; nothing folds while the turn runs.
  expect(drawn(rows.slice(0, -1), new Set(), true)).toEqual([
    "user:u",
    "worked:worked-u",
    "assistant:answer-before-tool",
    "activity:ask-lane",
    "assistant:receipt",
    "thinking:thinking-live",
  ]);
});

test("completed compactions and a subagent's end fold, while refusals stay available", () => {
  const rows = [
    row("u", "user"),
    ran("read"),
    row("compacted", "compaction", {
      compaction: {
        state: "completed",
        preTokens: 123_000,
        postTokens: 13_000,
      },
    }),
    row("cef-done", "subagentDone", { text: "CEF audit" }),
    row("refused", "notice", { text: "The prompt was refused" }),
    answer("final"),
    summary(),
  ];
  expect(drawn(rows)).toEqual(["user:u", "worked:worked-u", "notice:refused", "assistant:final", "turnSummary:end"]);
});

test("a running turn draws as before: nothing folds", () => {
  const shaped = drawn(leosTurn().slice(0, -1), new Set(), true);
  // Its one line is the turn's header in its running phase, the row its end draws Worked for in.
  expect(shaped.filter((entry) => entry.startsWith("worked:"))).toEqual(["worked:worked-u"]);
  expect(shaped).toContain("assistant:first");
});

// Its Worked for line stays, closed over nothing, where its Working for stood (turns.ts `holdsHeader`, #51896);
// nothing folds under it. Leo, 2026-11-22: "accounting for space for the worked for/working heading should always be there anyways so it disappearing means there's multiple problems".
test("a turn with only its answer keeps its Worked for line, and nothing folds under it", () => {
  expect(drawn([row("u", "user"), answer("only"), summary()])).toEqual([
    "user:u",
    "worked:worked-u",
    "assistant:only",
    "turnSummary:end",
  ]);
});

test("an empty last message never takes the answer's place", () => {
  const rows = [row("u", "user"), ran("read"), answer("reply"), ran("push"), say("empty", " "), summary()];
  const shaped = drawn(rows);
  expect(shaped.slice(0, 3)).toEqual(["user:u", "worked:worked-u", "assistant:reply"]);
  expect(shaped).not.toContain("assistant:empty");
});

test("what reads as a takeaway: long prose, a question, a list or a link; not short narration", () => {
  expect(isTakeaway(say("a", "Let me check…"))).toBe(false);
  expect(isTakeaway(say("b", "Both audits still running."))).toBe(false);
  expect(isTakeaway(say("c", "Should I also bump the timeout?"))).toBe(true);
  expect(isTakeaway(say("d", "Done:\n- one\n- two"))).toBe(true);
  expect(isTakeaway(say("e", "Opened [#123](https://example.com/123)."))).toBe(true);
  expect(isTakeaway(say("f", "word ".repeat(60)))).toBe(true);
  expect(isTakeaway(say("g", "one\ntwo\nthree\nfour"))).toBe(true);
  expect(isTakeaway(say("h", "First sentence. Second sentence. Third sentence."))).toBe(true);
  expect(isTakeaway(say("i", "First sentence. Second sentence."))).toBe(true);
  expect(isTakeaway(say("j", "Let me check. Running the tests."))).toBe(false);
  expect(isTakeaway(say("k", "Let me check. Running the tests. Reading the logs."))).toBe(true);
  expect(isTakeaway(say("l", "Let me check. The cache is stale."))).toBe(true);
  expect(isTakeaway(say("m", "Small is slower because startup dominates."))).toBe(true);
  expect(isTakeaway(say("n", "lane | time\n--- | ---\nsmall | 14s"))).toBe(true);
  expect(isTakeaway(say("o", "Running two tasks is faster than one."))).toBe(true);
  expect(isTakeaway(say("p", "Reading from cache is faster than disk."))).toBe(true);
  expect(isTakeaway(say("q", "Let me check the logs; the cache is stale."))).toBe(true);
  expect(isTakeaway(say("r", "Both audits are running."))).toBe(false);
  expect(isTakeaway(say("s", "Running the tests."))).toBe(false);
});

test("a gerund that is the subject of a finding stays visible; narration about it still folds (#42279 F1)", () => {
  // Findings: the action is the sentence's subject and a verb after it reports the result.
  expect(isTakeaway(say("a", "Running two tasks faster than one."))).toBe(true);
  expect(isTakeaway(say("b", "Checking the cache found no errors."))).toBe(true);
  expect(isTakeaway(say("c", "Reading the log showed the crash."))).toBe(true);
  expect(isTakeaway(say("d", "Testing both builds took two minutes."))).toBe(true);
  expect(isTakeaway(say("e", "Running the suite twice fails once."))).toBe(true);
  expect(isTakeaway(say("f", "Let me check. Searching the repo turned up nothing."))).toBe(true);
  // Narration: the words after the action only name what it acts on.
  expect(isTakeaway(say("g", "Checking the failed jobs."))).toBe(false);
  expect(isTakeaway(say("h", "Reading `client.ts` next."))).toBe(false);
  expect(isTakeaway(say("i", "Let me check the logs."))).toBe(false);
  expect(isTakeaway(say("j", "Running the tests for the updated branch."))).toBe(false);
  expect(isTakeaway(say("k", "I'm verifying the merged head."))).toBe(false);
});

test("Find opens the right fold past a prompt that failed to send mid-turn", () => {
  const rows = [
    row("u", "user"),
    ran("tool1"),
    answer("longA"),
    row("p", "user", { text: "also this", failed: true }),
    ran("tool2"),
    answer("longB"),
    summary(),
  ];
  expect(drawn(rows).filter((entry) => entry.startsWith("worked:"))).toEqual(["worked:worked-u"]);
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "tool2"),
    ),
  ).toBe("worked-u");
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "tool1"),
    ),
  ).toBe("worked-u");
});

test("a stopped turn says so on its one Worked for line", () => {
  const stopped = (rows: AcpmuxRow[]) =>
    turnView([...rows, row("end", "turnSummary", { status: "cancelled", durationMs: 9_000 })], new Set())
      .filter((shaped) => shaped.kind === "worked")
      .map((shaped) => `${shaped.id}:${shaped.status ?? ""}`);
  // Intermediate answers fold with every other completed step.
  expect(stopped([row("u", "user"), ran("a"), answer("first"), ran("b"), say("tail", "Stopping here.")])).toEqual([
    "worked-u:cancelled",
  ]);
  // A short closing answer leaves the same stop line.
  expect(stopped([row("u", "user"), ran("a"), answer("first"), say("tail", "Stopping here.")])).toEqual([
    "worked-u:cancelled",
  ]);
});

test("Find opens the right fold for a row after a summary a steer continued", () => {
  oneFoldPerTurn();
  const rows = [
    row("u", "user"),
    ran("tool1"),
    answer("longA"),
    row("cut", "turnSummary", { status: "cancelled", continued: true }),
    ran("tool2"),
    answer("longB"),
    row("s1", "user", { text: "and the tests", steer: "landed" }),
    ran("tool3"),
    answer("longC"),
    summary(),
  ];
  const folds = drawn(rows).filter((entry) => entry.startsWith("worked:"));
  expect(folds).toEqual(["worked:worked-u"]);
  const opened = turnView(rows, toggleTurnFold(rows, new Set(), "worked-u"));
  expect(opened.find((entry) => entry.id === "worked-u")?.foldOpen).toBe(true);
  expect(opened.some((entry) => entry.id === "tool1")).toBe(true);
  expect(opened.some((entry) => entry.id === "tool3")).toBe(true);
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "tool2"),
    ),
  ).toBe("worked-u");
  expect(
    turnFoldFor(
      rows,
      rows.findIndex((entry) => entry.id === "tool3"),
    ),
  ).toBe("worked-u");
});

test("a code block keeps a reply in sight; a note naming a file inline still folds", () => {
  expect(isTakeaway(say("fence", "~~~\nbun test\n~~~"))).toBe(true);
  expect(isTakeaway(say("ticks", "```\nbun test\n```"))).toBe(true);
  expect(isTakeaway(say("inline", "Reading `client.ts` next."))).toBe(false);
});
