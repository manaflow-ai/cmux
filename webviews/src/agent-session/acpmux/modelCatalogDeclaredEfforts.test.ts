import { expect, test } from "bun:test";
import { mergeModelCatalog } from "./modelCatalog";

test("a declared model without efforts takes the probed model's levels; one with efforts keeps its own", () => {
  const [entry] = mergeModelCatalog(
    {
      harnesses: [
        {
          id: "jarvis-codex",
          models: [
            { id: "gpt-6.3-astra", name: "GPT-6.3 Astra" },
            { id: "gpt-6.2-sol", name: "GPT-6.2 Sol" },
          ],
          modelDetails: [
            { id: "gpt-6.3-astra", name: "GPT-6.3 Astra" },
            { id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: ["low", "high"] },
          ],
        },
      ],
    },
    {
      harnesses: [
        {
          harness: "jarvis-codex",
          models: [
            { id: "gpt-6.3-astra", name: "gpt-6.3-astra", efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "high" },
            { id: "gpt-6.2-sol", name: "gpt-6.2-sol", efforts: ["low", "medium", "high"], defaultEffort: "medium" },
            { id: "gpt-6.1-terra", name: "gpt-6.1-terra", efforts: ["low"] },
          ],
        },
      ],
    },
  );
  expect(entry.models.map((model) => [model.id, model.name, model.efforts, model.defaultEffort])).toEqual([
    ["gpt-6.3-astra", "GPT-6.3 Astra", ["low", "medium", "high", "xhigh", "max"], "high"],
    ["gpt-6.2-sol", "GPT-6.2 Sol", ["low", "high"], undefined],
  ]);
});
