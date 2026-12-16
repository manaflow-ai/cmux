import { expect, test } from "bun:test";
import { inferenceModeOf, withIncludedModels } from "../apps/cmux-bridge/src/bridge.ts";

// A started Cloud chat on one of the plan's included models listed that model alone: the app keeps one list of
// models for the bridge and refuses a pick that is not on it, and the list named only the model the chat was on.
const OFFERS = [
  { agent: "claude", model: "particle-ai/particle-1", name: "Lil Cmux" },
  { agent: "claude", model: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
  { agent: "codex", model: "other/model" },
];
test("ACP can restrict free usage, but never authorize credit billing from untrusted metadata", () => {
  for (const inferenceMode of ["free", "free_zdr", "zdr"] as const)
    expect(inferenceModeOf({ _meta: { acpmux: { inferenceMode } } })).toBe(inferenceMode);
  for (const inferenceMode of ["credits", "paid", true, 1, null])
    expect(() => inferenceModeOf({ _meta: { acpmux: { inferenceMode } } })).toThrow("Unknown inference mode");
  expect(inferenceModeOf({})).toBeUndefined();
  expect(withIncludedModels([], [{ ...OFFERS[0]!, creditsRequired: true }], ["claude"])).toEqual([]);
});

const OWN = [
  { id: "claude/opus", name: "Opus 5.5", description: "the agent's own" },
  { id: "codex/default", name: "Codex default" },
];

test("every included model of the listed agents follows the agents' own, by the offer's names", () => {
  expect(withIncludedModels(OWN, OFFERS, ["claude", "codex"])).toEqual([
    ...OWN,
    { id: "claude/particle-ai/particle-1", name: "Lil Cmux" },
    { id: "claude/moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
    // An offer with no name is listed by its id.
    { id: "codex/other/model", name: "other/model" },
  ]);
});

test("a started chat lists its own agent's included models only, and one already listed is not listed twice", () => {
  const own = [OWN[0]!, { id: "claude/particle-ai/particle-1", name: "particle-ai/particle-1" }];
  expect(withIncludedModels(own, OFFERS, ["claude"])).toEqual([...own, { id: "claude/moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" }]);
  expect(withIncludedModels(OWN, [], ["claude"])).toEqual(OWN);
  expect(withIncludedModels(OWN, OFFERS, [])).toEqual(OWN);
});
