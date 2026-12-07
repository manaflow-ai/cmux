import { expect, test } from "bun:test";
import { includedChatModels } from "../apps/cmux-bridge/src/bridge.ts";

// A started Cloud chat on one of the plan's included models listed that model alone (the machine's agent knows
// none of the others), so the person could not move to another included model from the chat.
const OFFERS = [
  { agent: "claude", model: "particle-ai/particle-1", name: "Lil Cmux" },
  { agent: "claude", model: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
  { agent: "codex", model: "other/model" },
];

test("a started chat on an included model lists every included model of its agent, by the offer's names", () => {
  expect(includedChatModels("claude", "moonshotai/kimi-k3.1-pro", OFFERS)).toEqual([
    { id: "claude/particle-ai/particle-1", name: "Lil Cmux" },
    { id: "claude/moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
  ]);
  // An offer with no name is listed by its id.
  expect(includedChatModels("codex", "other/model", OFFERS)).toEqual([{ id: "codex/other/model", name: "other/model" }]);
});

test("a chat on the agent's own model, or with none said, keeps its agent's list", () => {
  expect(includedChatModels("claude", "claude-opus-5-5", OFFERS)).toBeUndefined();
  expect(includedChatModels("claude", undefined, OFFERS)).toBeUndefined();
  expect(includedChatModels("claude", "other/model", OFFERS)).toBeUndefined();
});
