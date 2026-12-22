import { expect, test } from "bun:test";
import { normalizeCatalog } from "./catalog";

test("a profile's declared models keep their efforts from modelDetails", () => {
  const [entry] = normalizeCatalog({
    harnesses: [
      {
        id: "jarvis-codex",
        name: "Jarvis Codex",
        models: [{ id: "gpt-6.3-astra", name: "GPT-6.3 Astra" }],
        modelDetails: [
          {
            id: "gpt-6.3-astra",
            name: "GPT-6.3 Astra",
            shortName: "6.3 Astra",
            family: "GPT",
            efforts: ["low", "medium", "high", "xhigh", "max"],
            defaultEffort: "high",
            contextWindow: 272000,
          },
        ],
      },
    ],
  });
  expect(entry.models).toEqual([
    {
      id: "gpt-6.3-astra",
      name: "GPT-6.3 Astra",
      shortName: "6.3 Astra",
      family: "GPT",
      defaultEffort: "high",
      efforts: ["low", "medium", "high", "xhigh", "max"],
      contextWindow: 272000,
    },
  ]);
});

test("a harness without modelDetails keeps its models list", () => {
  const [entry] = normalizeCatalog({ harnesses: [{ id: "acme", name: "Acme", models: [{ id: "acme-large" }] }] });
  expect(entry.models.map((model) => model.id)).toEqual(["acme-large"]);
});
