import { expect, test } from "bun:test";
import { agentDisplayName, modelChipFallback } from "./agents";

test("the Chief harness is named Chief", () => {
  expect(agentDisplayName("chief")).toBe("Chief");
});

test("first-class provider harnesses keep their product names", () => {
  expect(agentDisplayName("gemini")).toBe("Antigravity");
  expect(agentDisplayName("muse")).toBe("Muse Code");
});

// Lawrence 2026-11-19 (clip 3.37.01 PM): the model menu's update list read "Deepseek", the id
// title-cased; the product is DeepSeek.
test("a harness found on PATH by its id keeps its product's own capitals", () => {
  expect(agentDisplayName("deepseek")).toBe("DeepSeek");
});

test("a harness that offers no models names itself on the model chip, not 'Model'", () => {
  // The Chief picks its own engine: its chat has no model list, so the chip says whose chat it is.
  expect(modelChipFallback({ id: "chief", name: "Chief", models: [] }, [])).toBe("Chief");
  expect(modelChipFallback({ id: "chief", models: [] }, [])).toBe("Chief");
  // A harness with models (in its catalog row or from its session) keeps the generic label.
  expect(modelChipFallback({ id: "claude", name: "Claude Code", models: [{ id: "opus" }] }, [])).toBeUndefined();
  expect(modelChipFallback({ id: "codex", models: [] }, [{ id: "gpt" }])).toBeUndefined();
  expect(modelChipFallback(undefined, [])).toBeUndefined();
});

test("acpmux's placeholder default model is no model", () => {
  // acpmux lists a harness that reports none with `default (agent's choice)` only.
  const only = [{ id: "default", name: "default (agent's choice)" }];
  expect(modelChipFallback({ id: "chief", name: "Chief", models: only }, only)).toBe("Chief");
});

// A Cloud v2 chat runs on cmux's bridge harness, which acpmux lists as "Cloud V2": nothing says that name.
test("the Cloud bridge is never named: a chat on it is its agent's, else Cloud", async () => {
  const { agentName, chatAgentName } = await import("./agents");
  expect(agentName("cloud-v2", "Cloud V2")).toBe("Cloud");
  expect(agentName("cloud-v2")).toBe("Cloud");
  // A name a picker gave the entry (the agent the chat runs, cmux for the included models) is that entry's.
  expect(agentName("cloud-v2", "cmux")).toBe("cmux");
  expect(agentName("cloud-v2", "Claude Code")).toBe("Claude Code");
  expect(agentName("cloud-v2", "cloud-v2")).toBe("Cloud");
  expect(chatAgentName({ harness: "cloud-v2", model: "claude/claude-opus-5-5" }, "Cloud V2")).toBe("Claude Code");
  expect(chatAgentName({ harness: "cloud-v2", model: "codex/default" })).toBe("Codex");
  expect(chatAgentName({ harness: "cloud-v2" }, "Cloud V2")).toBe("Cloud");
  expect(chatAgentName({ harness: "cloud-v2", model: "opus" })).toBe("Cloud");
  // Any other chat: its harness's name, as before.
  expect(chatAgentName({ harness: "claude-sr2", model: "claude/x" }, "Claude Code (sr2)")).toBe("Claude Code (sr2)");
  expect(chatAgentName({ harness: "codex" })).toBe("Codex");
});
