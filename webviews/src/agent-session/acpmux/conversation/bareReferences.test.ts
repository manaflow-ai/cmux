// A bare `#N` and a short `name#N` take their repository from their own message before the
// folder's, and link only to a repository known to have the pull request (bareReferences.ts rules
// 6 and 7; Leo 2026-12-07: "how come we lost more links here", "i feel like the chat should be
// able to predict them tho").
import { expect, test } from "bun:test";
import { forgetRepositories, rememberRepositories } from "../../../githubReferences";
import {
  candidateRepositories,
  chooseRepository,
  dominantRepository,
  ownerCandidates,
  repositoryNamed,
  type ReferenceScope,
} from "./bareReferences";

const scope = (linked: string[]): ReferenceScope => ({
  evidence: { mentions: new Map(), linked, smallest: new Map() },
  turn: new Map(),
  at: 0,
});

test("rule 7: the nearest reference's repository, then the message's, then the folder's", () => {
  expect(
    candidateRepositories("teamleaderleo/leo-workspace", scope([]), 74561, [
      "manaflow-ai/cmuxterm-hq",
      "manaflow-ai/cmux",
    ]),
  ).toEqual(["manaflow-ai/cmuxterm-hq", "manaflow-ai/cmux", "teamleaderleo/leo-workspace"]);
  // No folder repository: the hints alone.
  expect(candidateRepositories(undefined, scope([]), 5, ["manaflow-ai/cmux", undefined])).toEqual(["manaflow-ai/cmux"]);
});

test("rule 7: the first hinted repository that has the pull request", () => {
  const candidates = ["manaflow-ai/cmuxterm-hq", "manaflow-ai/cmux", "teamleaderleo/leo-workspace"];
  expect(chooseRepository(candidates, [false, true, false], "teamleaderleo/leo-workspace")).toEqual({
    repository: "manaflow-ai/cmux",
    alternatives: [],
  });
});

test("ambiguous: a hint nobody confirms leaves the number text, never the folder's or the hint's link", () => {
  const candidates = ["manaflow-ai/cmuxterm-hq", "teamleaderleo/leo-workspace"];
  // Before the cache answers, and after it says neither has it.
  expect(chooseRepository(candidates, undefined, "teamleaderleo/leo-workspace")).toBeUndefined();
  expect(chooseRepository(candidates, [false, false], "teamleaderleo/leo-workspace")).toBeUndefined();
  // With no hint, rule d still stands for the folder's repository.
  expect(chooseRepository(["teamleaderleo/leo-workspace"], undefined, "teamleaderleo/leo-workspace")).toEqual({
    repository: "teamleaderleo/leo-workspace",
    alternatives: [],
  });
});

test("rule 7: the repository a message names most; a tie names none", () => {
  expect(dominantRepository("manaflow-ai/cmux#1, manaflow-ai/cmux#2 and acme/x#3; then #4")).toBe("manaflow-ai/cmux");
  expect(dominantRepository("manaflow-ai/cmux#1 and acme/x#3; then #4")).toBeUndefined();
  expect(dominantRepository("just #4 and #5")).toBeUndefined();
});

test("rule 6: a name the chat links resolves by its abbreviation", () => {
  expect(repositoryNamed("hq", undefined, scope(["manaflow-ai/cmuxterm-hq", "manaflow-ai/cmux"]))).toBe(
    "manaflow-ai/cmuxterm-hq",
  );
  // A full name first: `cmux` is cmux, not an abbreviation of another.
  expect(repositoryNamed("infra", undefined, scope(["a/cmux-infra", "b/infra"]))).toBe("b/infra");
  // Two that shorten alike: text.
  expect(repositoryNamed("hq", undefined, scope(["a/cmuxterm-hq", "b/other-hq"]))).toBeUndefined();
});

test("rule 6: an unknown name is asked under cmux's owner first, then the folder's and this machine's", () => {
  rememberRepositories(["teamleaderleo/leo-workspace", "acme/tools"]);
  try {
    expect(ownerCandidates("cmux-infra", "teamleaderleo/leo-workspace", scope([]))).toEqual([
      "manaflow-ai/cmux-infra",
      "teamleaderleo/cmux-infra",
      "acme/cmux-infra",
    ]);
  } finally {
    forgetRepositories();
  }
  // A guessed owner links only when the cache says it has the number: no fallback.
  expect(
    chooseRepository(["manaflow-ai/cmux-infra", "teamleaderleo/cmux-infra"], [false, false], null),
  ).toBeUndefined();
  expect(chooseRepository(["manaflow-ai/cmux-infra", "teamleaderleo/cmux-infra"], [true, false], null)).toEqual({
    repository: "manaflow-ai/cmux-infra",
    alternatives: [],
  });
});
