// Several profiles of one service (a company gateway's Claude Code and Codex launchers) can share
// one picker heading: cmux.json `agentPane.models.harnesses.<id>.group` names it. The heading
// lists every member's models, and each row starts the profile that offers it.
import { expect, test } from "bun:test";
import { BUNDLED_MODEL_CATALOG } from "../src/agent-session/acpmux/bundledModelCatalog";
import { composerPickerEntries } from "../src/agent-session/acpmux/composerPickerEntries";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { buildPickerCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { uniqueHarnesses } from "../src/agent-session/acpmux/modelPickerModel";

const acpmux = [
  {
    id: "acme-claude",
    name: "Acme Claude",
    family: "acme-claude",
    models: [{ id: "claude-opus-5-6", name: "Claude Opus 5.6", efforts: ["low", "high"] }],
  },
  {
    id: "acme-codex",
    name: "Acme Codex",
    family: "acme-codex",
    models: [{ id: "gpt-6.3-astra", name: "GPT-6.3 Astra", efforts: ["low", "medium", "high"] }],
  },
] as AcpmuxSnapshot["catalog"];

const choices = (user: unknown) => {
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, user, acpmux });
  const snapshot = { catalog: acpmux } as AcpmuxSnapshot;
  return uniqueHarnesses(composerPickerEntries(snapshot, picker)).filter((choice) => choice.id.startsWith("acme"));
};

test("profiles with one group share a heading that lists every member's models", () => {
  const user = { harnesses: { "acme-claude": { group: "Acme" }, "acme-codex": { group: "Acme" } } };
  const shown = choices(user);
  expect(shown.map((choice) => choice.name)).toEqual(["Acme"]);
  expect(shown[0]!.ids).toEqual(["acme-claude", "acme-codex"]);
  expect(shown[0]!.models.map((model) => [model.id, model.harness, model.efforts])).toEqual([
    ["claude-opus-5-6", "acme-claude", ["low", "high"]],
    ["gpt-6.3-astra", "acme-codex", ["low", "medium", "high"]],
  ]);
});

test("profiles without a group keep a heading each, with rows that name no profile", () => {
  const shown = choices({ harnesses: { "acme-claude": { group: "  " } } });
  expect(shown.map((choice) => choice.name)).toEqual(["Acme Claude", "Acme Codex"]);
  expect(shown.flatMap((choice) => choice.models.map((model) => model.harness))).toEqual([undefined, undefined]);
});
