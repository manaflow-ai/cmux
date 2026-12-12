import { expect, test } from "bun:test";
import { shrinkFails, shrinkVerdict, splitShrink } from "../scripts/ratchet-shrink.mjs";

test("a shrink fails locally and on a pull request", () => {
  expect(shrinkFails({})).toBe(true);
  expect(shrinkFails({ GITHUB_EVENT_NAME: "pull_request" })).toBe(true);
  expect(shrinkFails({ GITHUB_EVENT_NAME: "pull_request_target" })).toBe(true);
  expect(shrinkVerdict("check-x", ["  a.tsx: 1, baseline 2"], { GITHUB_EVENT_NAME: "pull_request" })).toBe(true);
});

test("a shrink only warns on a base run (a push, the post-merge batch)", () => {
  expect(shrinkFails({ GITHUB_EVENT_NAME: "push" })).toBe(false);
  expect(shrinkFails({ GITHUB_EVENT_NAME: "workflow_dispatch" })).toBe(false);
  expect(shrinkVerdict("check-x", ["  a.tsx: 1, baseline 2"], { GITHUB_EVENT_NAME: "push" })).toBe(false);
});

test("no shrink never fails", () => {
  expect(shrinkVerdict("check-x", [], {})).toBe(false);
});

test("splitShrink keeps growth apart from shrink lines", () => {
  const { shrink, other } = splitShrink([
    "new surface bypass (3 > 2): a.tsx x",
    "baseline can shrink (1 < 2); run u: b",
  ]);
  expect(shrink).toEqual(["baseline can shrink (1 < 2); run u: b"]);
  expect(other).toEqual(["new surface bypass (3 > 2): a.tsx x"]);
});
