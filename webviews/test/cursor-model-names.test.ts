import { expect, test } from "bun:test";
import { LEVEL_KEYS, reasoningChoices } from "../src/agent-session/acpmux/composerPickerModel";
import { heldModelName, modelIdName, ownModelName } from "../src/agent-session/acpmux/defaultChoice";

// Cursor's ACP list (cursor-agent 2026.12.10, signed in, 2026-12-14) names each model by its bare
// slug while its id carries the variant it runs: `claude-opus-5-5[context=300k,effort=medium,
// fast=false]` named "claude-opus-5-5". A Cursor chat's chip read "claude-opus-5-5" (the person's
// screenshot): the slug is no name of its own, and an id's variant bracket never hides the model.
const t = ((key: string, values?: Record<string, string>) =>
  key === "model.wideContext" ? `${values?.name} · 1M context` : key) as Parameters<typeof modelIdName>[1];

test("a Cursor id with its variant bracket reads as the model it runs", () => {
  expect(modelIdName("claude-opus-5-5[context=300k,effort=medium,fast=false]", t)).toBe("Opus 5.5");
  expect(modelIdName("claude-opus-5[thinking=true,context=300k,effort=high,fast=false]", t)).toBe("Opus 5");
  // A context bracket keeps its wide-context name.
  expect(modelIdName("claude-opus-5-5[1m]", t)).toBe("Opus 5.5 · 1M context");
  // Not a Claude id: returned as it is, bracket and all (the exact value the agent takes).
  expect(modelIdName("composer-2.5[fast=true]", t)).toBe("composer-2.5[fast=true]");
});

test("a name that is only the id's slug is no name of the session's own", () => {
  expect(ownModelName("claude-opus-5-5[context=300k,effort=medium,fast=false]", "claude-opus-5-5")).toBeUndefined();
  expect(ownModelName("claude-opus-5-5", "claude-opus-5-5")).toBeUndefined();
  expect(ownModelName("default[]", "Auto")).toBe("Auto");
  expect(ownModelName("gpt-6.3-astra[context=272k]", "GPT-6.3 Astra")).toBe("GPT-6.3 Astra");
  expect(ownModelName("x", undefined)).toBeUndefined();
});

test("Cursor's extra-high and boolean thinking levels map to standard localized labels", () => {
  expect(LEVEL_KEYS["extra-high"]).toBe("effort.level.xhigh");
  expect(LEVEL_KEYS.false).toBe("effort.level.off");
  expect(LEVEL_KEYS.true).toBe("effort.level.thinking");
  const choices = reasoningChoices(
    [{ value: "low" }, { value: "medium" }, { value: "high" }, { value: "extra-high" }],
    { efforts: ["low", "medium", "high", "extra-high"] },
    t as Parameters<typeof reasoningChoices>[2],
  );
  expect(choices.map((c) => [c.id, c.name])).toEqual([
    ["low", "effort.level.low"],
    ["medium", "effort.level.medium"],
    ["high", "effort.level.high"],
    ["extra-high", "effort.level.xhigh"],
  ]);
  const boolChoices = reasoningChoices(
    [{ value: "false" }, { value: "true" }],
    { efforts: ["false", "true"] },
    t as Parameters<typeof reasoningChoices>[2],
  );
  expect(boolChoices.map((c) => [c.id, c.name])).toEqual([
    ["false", "effort.level.off"],
    ["true", "effort.level.thinking"],
  ]);
});

test("a pending model switch prefers a real profile label and leaves unrelated slugs alone", () => {
  const id = "gpt-6.3-astra";
  expect(heldModelName(id, t, id, "Astra (work)")).toBe("Astra (work)");
  expect(heldModelName(id, t, id)).toBe("GPT-6.3-Astra");
  expect(heldModelName("gpt-6.3-private", t)).toBe("gpt-6.3-private");
});
