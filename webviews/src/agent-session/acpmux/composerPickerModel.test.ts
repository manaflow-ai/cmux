import { describe, expect, test } from "bun:test";
import { carriedEffortForModel, sessionDroppedModel } from "./composerPickerModel";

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
});
