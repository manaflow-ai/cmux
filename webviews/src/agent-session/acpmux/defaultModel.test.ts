import { expect, test } from "bun:test";
import { defaultModel } from "./harnessSwitch";
import type { AcpmuxSnapshot } from "./model";

type Catalog = AcpmuxSnapshot["catalog"];

const catalog: Catalog = [
  {
    id: "codex-sr2",
    name: "Codex SR2",
    models: [
      { id: "gpt-6.1-sol", name: "GPT-6.1 Sol" },
      { id: "gpt-6.2-sol", name: "GPT-6.2 Sol" },
    ],
    start: { model: "gpt-6.1-sol", modelSource: "saved" },
  },
];

test("a remembered model pick wins over a stale saved start model", () => {
  expect(defaultModel("codex-sr2", catalog, undefined, undefined, false, "gpt-6.2-sol")).toBe("gpt-6.2-sol");
});

test("a start without a remembered pick keeps the saved model", () => {
  expect(defaultModel("codex-sr2", catalog)).toBe("gpt-6.1-sol");
});
