// l10n-allow-file: test fixtures.
// Every reasoning level a harness advertises for a model reaches the picker (2026-12-13 live ACP sweep:
// pi-acp 0.0.36 offers `off` on 16 of its 19 models, and OpenCode 1.19.6's `opencode/minimax-m3`
// offers `none`, `thinking` and the agent's `default`). The picker kept only a fixed list, so Pi's `off`
// could never be picked and MiniMax M3 was left with one level and no reasoning toggle at all.
import { expect, test } from "bun:test";
import { buildPickerCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { BUNDLED_MODEL_CATALOG } from "../src/agent-session/acpmux/bundledModelCatalog";
import { reasoningChoices } from "../src/agent-session/acpmux/composerPickerModel";
import { permissionModes } from "../src/agent-session/acpmux/permissionModes";

function efforts(
  harness: { id: string; family: string; name: string },
  model: { id: string; name: string; efforts: string[] },
  session?: Parameters<typeof buildPickerCatalog>[0]["session"],
) {
  const catalog = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [{ ...harness, models: [model] }] as never,
    ...(session ? { session } : {}),
    provisional: false,
  });
  return catalog.harnesses.find((row) => row.id === harness.id)?.models.find((row) => row.id === model.id)?.efforts;
}

const pi = { id: "pi", family: "pi", name: "Pi" };
const opencode = { id: "opencode", family: "opencode", name: "OpenCode" };

test("a probed model keeps every level its harness advertised, Pi's off included", () => {
  expect(
    efforts(pi, {
      id: "anthropic/claude-haiku-4-5",
      name: "Claude Haiku 4.5",
      efforts: ["off", "minimal", "low", "medium", "high"],
    }),
  ).toEqual(["off", "minimal", "low", "medium", "high"]);
});

test("OpenCode's MiniMax M3 keeps its thinking level, so it has a reasoning toggle; the agent's default is no level", () => {
  expect(
    efforts(opencode, { id: "opencode/minimax-m3", name: "MiniMax M3", efforts: ["none", "thinking", "default"] }),
  ).toEqual(["none", "thinking"]);
});

test("a level no list names yet is kept after the known ones, in the harness's order", () => {
  expect(efforts(pi, { id: "example/model-x", name: "Model X", efforts: ["turbo", "high", "low", "deep"] })).toEqual([
    "low",
    "high",
    "turbo",
    "deep",
  ]);
});

test("a running session's own effort option keeps Pi's off", () => {
  const model = "anthropic/claude-opus-4-7";
  const offered = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];
  expect(
    efforts(
      pi,
      { id: model, name: "Claude Opus 4.7", efforts: offered },
      {
        harness: "pi",
        model,
        configOptions: [
          {
            id: "model",
            category: "model",
            type: "select",
            currentValue: model,
            options: [{ value: model, name: "Claude Opus 4.7" }],
          },
          {
            id: "thought_level",
            category: "thought_level",
            type: "select",
            currentValue: "medium",
            options: offered.map((value) => ({ value, name: `Thinking: ${value}` })),
          },
        ] as never,
      },
    ),
  ).toEqual(offered);
});

test("Off and Thinking are named like the other levels", () => {
  const names = reasoningChoices(
    [{ value: "off", name: "Thinking: off" }, { value: "thinking" }, { value: "low" }],
    undefined,
    (key) => key,
  ).map((choice) => choice.name);
  expect(names).toEqual(["effort.level.off", "effort.level.thinking", "effort.level.low"]);
});

// pi-acp 0.0.36 still copies its thinking levels into ACP `modes`: never a Mode (permission) menu.
test("Pi's modes that copy its thinking levels are no permission modes", () => {
  const levels = ["low", "medium", "high", "xhigh", "max"];
  const modes = { currentModeId: "medium", availableModes: levels.map((id) => ({ id, name: `Thinking: ${id}` })) };
  const configOptions = [
    { id: "model", category: "model", options: [{ value: "anthropic/claude-opus-5-5" }] },
    { id: "thought_level", category: "thought_level", options: levels.map((value) => ({ value })) },
  ];
  expect(permissionModes(modes, configOptions)).toBeUndefined();
});
