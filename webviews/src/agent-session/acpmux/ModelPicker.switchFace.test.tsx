// The model chip during a harness switch (ModelPicker.tsx, #65875): a switch the chat already runs
// (harnessSwitch.ts names the target as the summary's harness, with its picked model) draws that
// model at once, never the harness's name first; a launch profile folded into its family's tab
// ("Claude Code SR2 internal") is in no tab's ids. A harness still being set up draws its name.
import { expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { AGENT_BRANDS } from "../shared/agentBrand";
import { harnessFace, modelFace, providerMark } from "./chipFace";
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
    harness: "claude-sr2-internal",
    model: "claude-sonnet-5-5",
    label: "Sonnet 5.5",
    face: modelFace("claude-sonnet-5-5", "Sonnet 5.5", providerMark("claude")),
    switching: { harness: "claude-sr2-internal", name: "Claude Code SR2 internal" },
  });
  expect(html).toContain("Sonnet 5.5");
  expect(html).not.toContain("SR2 internal");
});

test("a harness still set up first draws its own name", () => {
  const html = chip({
    ...base,
    face: modelFace("claude-opus-5-5", "Opus 5.5", providerMark("claude")),
    switching: { harness: "gemini", name: "Installing Gemini CLI…" },
  });
  expect(html).toContain("Installing Gemini CLI…");
});

test("Antigravity composer pill draws each selected model's own pure brand icon", () => {
  const antigravityCatalog: ModelPickerProps["catalog"] = [
    ...catalog,
    {
      id: "antigravity",
      name: "Antigravity",
      pickable: true,
      models: [
        model("gemini-3.1-pro", "Gemini 3.1 Pro"),
        model("claude-sonnet-4-6", "Claude Sonnet 4.6 (Thinking)"),
        model("gpt-oss-120b-medium", "GPT-OSS 120B (Medium)"),
      ],
    },
  ];
  const antigravityPath = AGENT_BRANDS.antigravity.paths[0]!.d;

  const geminiHtml = chip({
    ...base,
    catalog: antigravityCatalog,
    harness: "antigravity",
    model: "gemini-3.1-pro",
    label: "Gemini 3.1 Pro",
    face: modelFace("gemini-3.1-pro", "Gemini 3.1 Pro", "antigravity"),
  });
  expect(geminiHtml).toContain(AGENT_BRANDS.gemini.paths[0]!.d);
  expect(geminiHtml).not.toContain(antigravityPath);

  const claudeHtml = chip({
    ...base,
    catalog: antigravityCatalog,
    harness: "antigravity",
    model: "claude-sonnet-4-6",
    label: "Claude Sonnet 4.6 (Thinking)",
    face: modelFace("claude-sonnet-4-6", "Claude Sonnet 4.6 (Thinking)", "antigravity"),
  });
  expect(claudeHtml).toContain(AGENT_BRANDS.claude.paths[0]!.d);
  expect(claudeHtml).not.toContain(antigravityPath);
  expect(claudeHtml).toContain("Sonnet 4.6 (Thinking)");

  const openaiHtml = chip({
    ...base,
    catalog: antigravityCatalog,
    harness: "antigravity",
    model: "gpt-oss-120b-medium",
    label: "GPT-OSS 120B (Medium)",
    face: modelFace("gpt-oss-120b-medium", "GPT-OSS 120B (Medium)", "antigravity"),
  });
  expect(openaiHtml).toContain(AGENT_BRANDS.openai.paths[0]!.d);
  expect(openaiHtml).not.toContain(antigravityPath);

  // Harness-only / switching faces keep the Antigravity icon.
  const harnessOnlyHtml = chip({
    ...base,
    catalog: antigravityCatalog,
    harness: "antigravity",
    model: undefined,
    label: "Antigravity",
    face: harnessFace("antigravity", "Antigravity"),
  });
  expect(harnessOnlyHtml).toContain(antigravityPath);
});
