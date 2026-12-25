import { describe, expect, test } from "bun:test";
import { carriedEffortForModel, reasoningChoices, sessionDroppedModel } from "./composerPickerModel";
import { translateKey } from "./i18n";

describe("carriedEffortForModel", () => {
  test("keeps the current level when the new model offers it", () => {
    expect(
      carriedEffortForModel("high", {
        efforts: ["low", "medium", "high", "xhigh"],
        defaultEffort: "medium",
      }),
    ).toBe("high");
  });

  test("clamps to the nearest supported level when the new model lacks the current level", () => {
    expect(
      carriedEffortForModel("xhigh", {
        efforts: ["low", "medium", "high"],
        defaultEffort: "medium",
      }),
    ).toBe("high");
  });

  test("falls back to the new model defaultEffort when switching from no effort or default", () => {
    expect(
      carriedEffortForModel(undefined, {
        efforts: ["low", "medium", "high"],
        defaultEffort: "medium",
      }),
    ).toBe("medium");
    expect(
      carriedEffortForModel("default", {
        efforts: ["low", "medium", "high"],
        defaultEffort: "high",
      }),
    ).toBe("high");
  });

  test("returns undefined when the new model has no thinking levels", () => {
    expect(carriedEffortForModel("high", { efforts: [] })).toBeUndefined();
    expect(carriedEffortForModel("high", undefined)).toBeUndefined();
  });
});

describe("sessionDroppedModel", () => {
  const shrunk = [
    {
      id: "model",
      category: "model",
      options: [{ value: "gemini-4-hydrogen" }, { value: "claude-opus-5-5" }],
    },
  ];

  test("returns true when the live session model option dropped the picked model", () => {
    expect(sessionDroppedModel("gemini-4-neon", shrunk)).toBe(true);
    expect(sessionDroppedModel("gemini-4-carbon", shrunk)).toBe(true);
  });

  test("returns false when the live session still offers the model or lists no model options", () => {
    expect(sessionDroppedModel("gemini-4-hydrogen", shrunk)).toBe(false);
    expect(sessionDroppedModel("claude-opus-5-5", shrunk)).toBe(false);
    expect(sessionDroppedModel("gemini-4-neon", [{ id: "model", options: [] }])).toBe(false);
    expect(sessionDroppedModel("gemini-4-neon", undefined)).toBe(false);
  });

  test("the model the session runs is never a dropped one, even when its option does not list it", () => {
    const running = [{ ...shrunk[0]!, currentValue: "gemini-4-neon" }];
    expect(sessionDroppedModel("gemini-4-neon", running)).toBe(false);
    expect(sessionDroppedModel("gemini-4-carbon", running)).toBe(true);
  });

  test("Claude Code's list of known releases never means a newer one was dropped", () => {
    const claude = [{ id: "model", category: "model", currentValue: "claude-fable-5-2", options: [{ value: "opus" }] }];
    expect(sessionDroppedModel("claude-opus-5-6", claude, "claude-stdio")).toBe(false);
    expect(sessionDroppedModel("claude-opus-5-6", claude, "acp")).toBe(true);
  });
});

// An included model (Cloud v2): the agent that runs it offers no levels for it, so the row's own are the list.
test("an included model's row lists its own reasoning levels, None among them, its default marked", () => {
  const row = { efforts: ["none", "low", "medium", "high"], defaultEffort: "medium" };
  const t = (key: Parameters<typeof translateKey>[0]) => translateKey(key, {}, "en");
  // Before the chat starts there is no effort option: the levels are the row's.
  const held = reasoningChoices(
    row.efforts.map((value) => ({ value })),
    row,
    t,
  );
  expect(held.map((choice) => [choice.id, choice.name, choice.recommended ?? false])).toEqual([
    ["none", "None", false],
    ["low", "Low", false],
    ["medium", "Medium", true],
    ["high", "High", false],
  ]);
  // Once it runs, the chat's effort option lists the same levels (the bridge's): none is filtered out.
  expect(
    reasoningChoices(
      [
        { value: "none", name: "None" },
        { value: "high", name: "High" },
      ],
      row,
      t,
    ).map((c) => c.id),
  ).toEqual(["none", "high"]);
  // Nothing picked: the model's default. A level it lacks: the nearest it has.
  expect(carriedEffortForModel(undefined, row)).toBe("medium");
  expect(carriedEffortForModel("none", row)).toBe("none");
  expect(carriedEffortForModel("max", row)).toBe("high");
});
