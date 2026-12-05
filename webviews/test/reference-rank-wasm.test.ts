// Leo 2026-12-05: "honestly cant we have fast semantic search?". The bare `#N` ranking's wasm
// (chips/reference_rank.wasm, cmux-tui crate cmux-reference-rank), loaded from disk as the page
// loads it: the sentence's words pick the repository whose pull request N they match.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import {
  putPullRequest,
  rankRepositories,
  repositoriesNamedIn,
  sentenceAround,
  setReferenceRankInstance,
} from "../src/agent-session/acpmux/chips/referenceRank";

const HQ = "manaflow-ai/cmuxterm-hq";
const CMUX = "manaflow-ai/cmux";
const WORKSPACE = "teamleaderleo/leo-workspace";

test("the committed wasm ranks by the sentence, names repositories, and answers in microseconds", async () => {
  // Puts before the wasm loads wait for it.
  putPullRequest(HQ, 48596, "RFD: rebuild move to Cloud on AutoCloud's path rfd/autocloud-path");
  const bytes = readFileSync(new URL("../src/agent-session/acpmux/chips/reference_rank.wasm", import.meta.url));
  setReferenceRankInstance((await WebAssembly.instantiate(bytes)).instance);
  putPullRequest(CMUX, 48596, "Composer: keep the draft when the picker closes");
  putPullRequest(WORKSPACE, 19225, "approve service: approve a PR once its CI passes");
  putPullRequest(CMUX, 19225, "Sidebar: fix the scroll jump");

  expect(rankRepositories("the design write-up for AutoCloud's path, #48596", 48596, [CMUX, HQ])?.[0]).toBe(HQ);
  expect(rankRepositories("The approve service #19225 merges when its CI passes.", 19225, [CMUX, WORKSPACE])?.[0]).toBe(
    WORKSPACE,
  );
  // No word in common: the candidates' order stands.
  expect(rankRepositories("#19225 is green.", 19225, [CMUX, WORKSPACE])).toEqual([CMUX, WORKSPACE]);
  // A repository without N is no answer.
  expect(rankRepositories("#48596", 48596, [WORKSPACE])).toEqual([]);

  expect(repositoriesNamedIn("the design write-up PR (hq #48596)", [CMUX, HQ, WORKSPACE])).toEqual([HQ]);
  expect(repositoriesNamedIn("leo-workspace #19225", [CMUX, HQ, WORKSPACE])).toEqual([WORKSPACE]);
  expect(repositoriesNamedIn("nothing named #12", [CMUX, HQ, WORKSPACE])).toEqual([]);

  const started = performance.now();
  for (let index = 0; index < 1_000; index++)
    rankRepositories("approve service CI passes #19225", 19225, [CMUX, WORKSPACE]);
  expect((performance.now() - started) / 1_000).toBeLessThan(1);
});

test("a number's sentence ends at a period, a line break or 240 characters", () => {
  const text = "First thing. The approve service #19225 merges when CI passes. Next one.";
  const at = text.indexOf("#19225");
  expect(sentenceAround(text, at, at + 6)).toBe(" The approve service #19225 merges when CI passes");
  expect(sentenceAround("a\nhq #1\nb", 2, 7)).toBe("hq #1");
});
