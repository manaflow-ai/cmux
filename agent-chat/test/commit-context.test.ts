import { expect, test } from "bun:test";
import { commitContext } from "../src/commitContext";
import { referenceNodes } from "../src/githubReferences";

// The same cases as cmux-github-refs agent_refs.rs `commit_context`, the canonical rule.
function commit(text: string, sha: string): boolean {
  const start = text.indexOf(sha);
  return commitContext(text, start, start + sha.length);
}

test("commit words, ranges, at/onto and pull request refs read as commits", () => {
  expect(commit("merged as 3f2a9c1d", "3f2a9c1d")).toBe(true);
  expect(commit("commit 3f2a9c1d in cmux", "3f2a9c1d")).toBe(true);
  expect(commit("main is at 3f2a9c1", "3f2a9c1")).toBe(true);
  expect(commit("rebased onto 3f2a9c1", "3f2a9c1")).toBe(true);
  expect(commit("3f2a9c1..b4e5d6f", "3f2a9c1")).toBe(true);
  expect(commit("3f2a9c1..b4e5d6f", "b4e5d6f")).toBe(true);
  expect(commit("hq#2563 (db0677c6)", "db0677c6")).toBe(true);
  expect(commit("land --sha 3f2a9c1d", "3f2a9c1d")).toBe(true);
  const full = "3f2a9c1d0e4b5a6c7d8e9f0a1b2c3d4e5f6a7b8c";
  expect(commit(`x ${full}`, full)).toBe(true);
});

test("helper and task ids are not commits", () => {
  expect(commit("sent to af6ac0a5 for the fix", "af6ac0a5")).toBe(false);
  expect(commit("helper af6ac0a5 is done", "af6ac0a5")).toBe(false);
  expect(commit("merged it. Helper af6ac0a5 next", "af6ac0a5")).toBe(false);
  expect(commit("commit landed\nab12cd34 started", "ab12cd34")).toBe(false);
});

test("the transcript links a commit only when the prose writes one", () => {
  const linked = (text: string) =>
    (referenceNodes(text, "manaflow-ai/cmux") ?? []).filter((n) => n.type === "link").map((n) => n.url);
  expect(linked("helper af6ac0a5 finished")).toEqual([]);
  expect(linked("merged as 3f2a9c1d.")).toEqual(["https://github.com/manaflow-ai/cmux/commit/3f2a9c1d"]);
  expect(linked("see #847 and helper af6ac0a5")).toEqual(["https://github.com/manaflow-ai/cmux/issues/847"]);
});
