import { expect, test } from "bun:test";
import { normalizeCatalog } from "./catalog";

// Antigravity's startup probe reports its reasoning as a `thought_level` option (low, medium, high).
// A harness no open chat runs keeps those levels, so the picker's Reasoning column lists them
// instead of "None".
test("a harness's probe-reported reasoning levels reach its catalog entry", () => {
  const [agy, plain] = normalizeCatalog([
    {
      id: "antigravity",
      name: "Antigravity",
      models: [],
      reported: {
        configOptions: [
          { id: "model", category: "model", options: [{ value: "gemini-4-neon" }] },
          {
            id: "thought_level",
            category: "thought_level",
            options: [{ value: "low", name: "Low" }, { value: "medium" }, { value: "high" }],
          },
        ],
      },
    },
    { id: "kiro", name: "Kiro", models: [] },
  ]);
  expect(agy?.reportedEffort).toEqual([
    {
      id: "thought_level",
      category: "thought_level",
      options: [{ value: "low", name: "Low" }, { value: "medium" }, { value: "high" }],
    },
  ]);
  expect(plain?.reportedEffort).toBeUndefined();
});
