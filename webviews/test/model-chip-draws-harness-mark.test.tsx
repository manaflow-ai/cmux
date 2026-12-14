// cmux#80027: an Antigravity chat running Opus 5.5 drew the Claude mark in the composer's model chip,
// because the chip's logo followed the model's maker. Every surface that marks a chat (its tab, its
// sidebar row, the picker's rail, notifications, iOS) draws the harness it runs on, and so does the
// chip: an Antigravity chat on a Claude model draws Antigravity's mark, whichever brand the catalog
// gives Antigravity (agentBrand), never Claude's.
import { expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { chipFace, modelFace, providerMark } from "../src/agent-session/acpmux/chipFace";
import { ModelPicker } from "../src/agent-session/acpmux/ModelPicker";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";
import { agentBrand } from "../src/agent-session/shared/AgentMark";
import { providerMarkId } from "../src/agent-session/shared/harnessIcons";

const model = (id: string, name: string) => ({ id, name, efforts: ["low", "medium", "high"] });

const catalog: ModelPickerProps["catalog"] = [
  {
    id: "antigravity",
    name: "Antigravity",
    pickable: true,
    models: [model("claude-opus-5-5", "Opus 5.5"), model("gemini-3.8-pro", "Gemini 3.8 Pro")],
  },
  { id: "claude", name: "Claude Code", pickable: true, models: [model("claude-opus-5-5", "Opus 5.5")] },
];

const base: ModelPickerProps = {
  catalog,
  harness: "antigravity",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
  detail: "Low",
  efforts: [],
  recents: [],
  quick: {},
  onLand: () => undefined,
  onEffort: () => undefined,
  onHarness: () => undefined,
  onCombo: () => undefined,
  onSetUpPick: () => undefined,
};

/// The brands the chip's marks draw (AgentMark `data-agent`).
const chipMarks = (html: string) => [...html.matchAll(/data-agent="([^"]+)"/g)].map((match) => match[1]);

test("Antigravity has a mark of its own, not Claude's", () => {
  expect(agentBrand("antigravity")).toBeDefined();
  expect(agentBrand("antigravity")).not.toBe(agentBrand("claude"));
});

test("an Antigravity chat on a Claude model: the chip's face is Antigravity's mark", () => {
  expect(chipFace("claude-opus-5-5", "Opus 5.5", "antigravity").mark).toBe("antigravity");
  expect(modelFace("anthropic/claude-opus-5-5", "Opus 5.5", "antigravity").mark).toBe("antigravity");
});

test("an Antigravity chat on a Claude model draws the Antigravity mark in the composer chip", () => {
  // The chip the composer hands the picker (ComposerPickers.tsx `chipFace`).
  const given = renderToStaticMarkup(
    <ModelPicker {...base} face={chipFace("claude-opus-5-5", "Opus 5.5", "antigravity")} />,
  );
  // The face the picker makes itself when it is given none.
  const own = renderToStaticMarkup(<ModelPicker {...base} />);
  for (const html of [given, own]) {
    expect(html).toContain("Opus 5.5");
    expect(chipMarks(html)).toContain(agentBrand("antigravity")!);
    expect(chipMarks(html)).not.toContain(agentBrand("claude")!);
  }
});

test("every harness draws its own mark over another maker's model", () => {
  expect(chipFace("claude-opus-5-5", "Opus 5.5", "codex").mark).toBe("codex");
  expect(chipFace("gpt-6.1", "GPT-6.1", "claude").mark).toBe("claude");
  expect(chipFace("gemini-3.8-pro", "Gemini 3.8 Pro", "opencode").mark).toBe("opencode");
});

test("the model's maker shows only without a harness mark, or for a model cmux includes", () => {
  expect(chipFace("claude-opus-5-5", "Opus 5.5", undefined).mark).toBe(providerMark("claude-opus-5-5"));
  expect(chipFace("particle-1", "Particle 1", "claude").mark).toBe(providerMarkId("cmux"));
  // A chip that names no model draws its harness.
  expect(chipFace(undefined, "Antigravity", "antigravity").mark).toBe("antigravity");
});
