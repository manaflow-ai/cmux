// Every id kind a reply's prose links comes from one registry (proseIds.ts): pull requests,
// commits, nightly builds and Actions runs (Leo 2026-11-10: "should these be linked too?").
import { expect, test } from "bun:test";
import { proseIds } from "./proseIds";

const ids = (text: string, repository?: string, quietCommits = false) =>
  proseIds(text, { repository, quietCommits }).map((id) => ({
    kind: id.kind,
    text: id.text,
    href: "href" in id ? id.href : undefined,
  }));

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

test("a bare SHA is pending, a qualified one links: a digit and a letter, never a word", () => {
  // Whether `abc1234` is a commit, an agent or text is the chat's known ids' answer (TextIdChip.tsx;
  // Leo 2026-12-10: "this shouldn't be linked to the github then").
  expect(
    proseIds("at abc1234, head 1a2b3c4d and o/r@5e4d3c2b", { repository: "o/r" }).map((id) =>
      id.kind === "commit" ? [id.text, Boolean(id.pending), id.fallback ?? id.href] : [],
    ),
  ).toEqual([
    ["abc1234", true, "o/r"],
    ["1a2b3c4d", true, "o/r"],
    ["o/r@5e4d3c2b", false, "https://github.com/o/r/commit/5e4d3c2b"],
  ]);
  expect(ids("deadbeef, facade, 1234567 and 2026", "o/r")).toEqual([]);
});

test("a HOST/NAME or a UUID is a pending agent; a path or a fraction is not", () => {
  expect(
    proseIds("cmux34/opus-lane, 01a1fb14-b643-72a5-b9e4-2458ebd0c54b, src/app.ts and 3/4").map((id) => [
      id.kind,
      id.text,
    ]),
  ).toEqual([
    ["agent", "cmux34/opus-lane"],
    ["agent", "01a1fb14-b643-72a5-b9e4-2458ebd0c54b"],
  ]);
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
