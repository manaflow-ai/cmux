// The model chip during a harness switch (ModelPicker.tsx, #65875): a switch the chat already runs
// (harnessSwitch.ts names the target as the summary's harness, with its picked model) draws that
// model at once, never the harness's name first; a launch profile folded into its family's tab
// ("Claude Code pool internal") is in no tab's ids. A harness still being set up draws its name.
import { expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { modelFace, providerMark } from "./chipFace";
import { ModelPicker } from "./ModelPicker";
import type { ModelPickerProps } from "./modelPickerLayout";

const model = (id: string, name: string) => ({ id, name, efforts: ["low", "medium", "high"] });

const catalog: ModelPickerProps["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    pickable: true,
    models: [model("claude-opus-5-5", "Opus 5.5"), model("claude-sonnet-5-5", "Sonnet 5.5")],
  },
  {
    id: "gemini",
    name: "Gemini CLI",
    pickable: true,
    notInstalled: true,
    models: [model("gemini-3.8-flash", "Gemini 3.8 Flash")],
  },
];

const base: ModelPickerProps = {
  catalog,
  harness: "claude",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
  efforts: [],
  recents: [],
  quick: {},
  onLand: () => undefined,
  onEffort: () => undefined,
  onHarness: () => undefined,
  onCombo: () => undefined,
  onSetUpPick: () => undefined,
};

const chip = (props: ModelPickerProps) => renderToStaticMarkup(<ModelPicker {...props} />);

test("a switch the chat already runs draws the picked model, not the harness name", () => {
  const html = chip({
    ...base,
    harness: "claude-pool-internal",
    model: "claude-sonnet-5-5",
    label: "Sonnet 5.5",
    face: modelFace("claude-sonnet-5-5", "Sonnet 5.5", providerMark("claude")),
    switching: { harness: "claude-pool-internal", name: "Claude Code pool internal" },
  });
  expect(html).toContain("Sonnet 5.5");
  expect(html).not.toContain("pool internal");
});

test("a harness still set up first draws its own name", () => {
  const html = chip({
    ...base,
    face: modelFace("claude-opus-5-5", "Opus 5.5", providerMark("claude")),
    switching: { harness: "gemini", name: "Installing Gemini CLI…" },
  });
  expect(html).toContain("Installing Gemini CLI…");
});
