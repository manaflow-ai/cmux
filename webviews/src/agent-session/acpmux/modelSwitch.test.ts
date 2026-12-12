// A model switch's line named each side by its raw harness id ("antigravity → claude"): the pane's
// cached catalog was empty, and the fork recorded no models. Each side now names its harness and its
// model as the model menu does.
import { describe, expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "./model";
import { modelSwitchNames, modelSwitchSideDisplay, modelSwitchSideName } from "./modelSwitch";

const catalog: AcpmuxSnapshot["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    models: [{ id: "claude-opus-5-5", name: "Claude Opus 5.5", shortName: "Opus 5.5" }],
  },
  {
    id: "antigravity",
    name: "Antigravity",
    models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon", shortName: "4 Neon" }],
  },
];

describe("model switch names", () => {
  test("each side names its harness and its model, less the vendor word", () => {
    expect(
      modelSwitchNames(
        {
          from: { harness: "antigravity", model: "gemini-4-neon" },
          to: { harness: "claude", model: "claude-opus-5-5" },
        },
        catalog,
      ),
    ).toEqual({ from: "Antigravity · Gemini 4 Neon", to: "Claude Code · Opus 5.5" });
  });

  test("a side with no known model names its harness, never its id", () => {
    expect(modelSwitchSideName({ harness: "antigravity" }, catalog)).toBe("Antigravity");
    expect(modelSwitchSideName({ harness: "claude", model: "default" }, catalog)).toBe("Claude Code");
    expect(modelSwitchSideName({ harness: "antigravity" }, [])).toBe("Antigravity");
  });

  test("a Claude model the catalog does not list reads as people say it", () => {
    expect(modelSwitchSideName({ harness: "claude", model: "claude-sonnet-5-5" }, [])).toBe("Claude Code · Sonnet 5.5");
  });

  test("the line shows the model after the harness's mark, and the harness only with no known model", () => {
    expect(modelSwitchSideDisplay({ harness: "claude", model: "claude-opus-5-5" }, catalog)).toEqual({
      name: "Opus 5.5",
      title: "Claude Code · Opus 5.5",
    });
    expect(modelSwitchSideDisplay({ harness: "antigravity", model: "gemini-4-neon" }, catalog).name).toBe(
      "Gemini 4 Neon",
    );
    expect(modelSwitchSideDisplay({ harness: "antigravity" }, catalog).name).toBe("Antigravity");
  });
});
