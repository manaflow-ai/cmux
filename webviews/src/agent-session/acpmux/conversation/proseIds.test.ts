// Every id kind a reply's prose links comes from one registry (proseIds.ts): pull requests,
// commits, nightly builds and Actions runs (Leo 2026-11-10: "should these be linked too?").
import { expect, test } from "bun:test";
import { proseIds } from "./proseIds";

const ids = (text: string, repository?: string, quietCommits = false) =>
  proseIds(text, { repository, quietCommits }).map(({ kind, text, href }) => ({ kind, text, href }));

test("the screenshot's sentence links its build", () => {
  expect(ids("Merged cmux#39931; it ships in build 4270949510401, live now.", "teamleaderleo/leo-workspace")).toEqual([
    { kind: "reference", text: "cmux#39931", href: "https://github.com/manaflow-ai/cmux/pull/39931" },
    { kind: "run", text: "4270949510401", href: "https://github.com/manaflow-ai/cmux/actions/runs/42709495104" },
  ]);
});

test("a run takes the repository of the reference before it, else the chat's", () => {
  expect(ids("cmux#12 failed in run 42709495104; run 42709495105 too", "o/r").map((id) => id.href)).toEqual([
    "https://github.com/manaflow-ai/cmux/pull/12",
    "https://github.com/manaflow-ai/cmux/actions/runs/42709495104",
    "https://github.com/manaflow-ai/cmux/actions/runs/42709495105",
  ]);
  expect(ids("run 42709495104 failed", "o/r").map((id) => id.href)).toEqual([
    "https://github.com/o/r/actions/runs/42709495104",
  ]);
});

test("a run or SHA in a sentence about the nightly is cmux's, not the repository the chat mentioned last", () => {
  // Leo 2026-12-05's screenshot: this linked https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/47442234064.
  expect(
    ids(" the last nightly build, run 47442234064, built commit 28876c6.", "manaflow-ai/cmuxterm-hq", true).map(
      (id) => id.href,
    ),
  ).toEqual([
    "https://github.com/manaflow-ai/cmux/actions/runs/47442234064",
    "https://github.com/manaflow-ai/cmux/commit/28876c6",
  ]);
  // Another sentence keeps the chat's.
  expect(ids("The nightly is out. Run 47442234064 failed.", "o/r").map((id) => id.href)).toEqual([
    "https://github.com/o/r/actions/runs/47442234064",
  ]);
  // A named repository before it still wins.
  expect(
    ids("hq#5 nightly docs, run 47442234064", "o/r")
      .map((id) => id.href)
      .at(-1),
  ).toBe("https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/47442234064");
});

test("a run takes the repository of a reference after it in the same text before the chat's", () => {
  expect(ids("run 47442234064 is the one cmux#74425 broke", "o/r").map((id) => id.href)).toEqual([
    "https://github.com/manaflow-ai/cmux/actions/runs/47442234064",
    "https://github.com/manaflow-ai/cmux/pull/74425",
  ]);
});

test("commit SHAs still link as before: a digit and a letter, never a word", () => {
  expect(ids("at abc1234, head 1a2b3c4d", "o/r").map((id) => id.href)).toEqual([
    "https://github.com/o/r/commit/abc1234",
    "https://github.com/o/r/commit/1a2b3c4d",
  ]);
  expect(ids("deadbeef, facade, 1234567 and 2026", "o/r")).toEqual([]);
  // No repository, no link (an agent's message draws it as quiet text instead).
  expect(ids("at abc1234")).toEqual([]);
});

test("an id inside a URL or a path is part of it", () => {
  expect(
    ids(
      "see https://github.com/manaflow-ai/cmux/actions/runs/42709495104 and /tmp/build 4270949510401/x",
      "o/r",
    ).filter((id) => id.kind !== "reference"),
  ).toEqual([]);
  expect(ids("https://x.test/app.js?v=3a7bd3e2 then run 42709495104", "o/r").map((id) => id.kind)).toEqual(["run"]);
});
