import { expect, test } from "bun:test";
import { newestFirst, newestFirstInPlaces } from "./modelRank";
import { relevantModelSections } from "./relevantModels";

const name = (row: string) => row;

// Leo 2026-12-08: "the ordering of the gemini models on main is awkward". Antigravity's menu, as his
// picker listed it.
const antigravityMenu = [
  "Gemini 4 Neon",
  "Gemini 3.1 Pro Preview",
  "Gemini 3.8 Flash",
  "Gemini 3.5 Flash Lite",
  "Gemini 4 Hydrogen",
  "Gemini 4 Carbon",
  "Gemini 4 Argon",
];

test("one brand's models: newest generation first, then Pro, Flash, Flash Lite; Gemini 4 together", () => {
  expect([...newestFirst(antigravityMenu, name)]).toEqual([
    "Gemini 4 Neon",
    "Gemini 4 Hydrogen",
    "Gemini 4 Carbon",
    "Gemini 4 Argon",
    "Gemini 3.1 Pro Preview",
    "Gemini 3.8 Flash",
    "Gemini 3.5 Flash Lite",
  ]);
});

test("the harness's menu tab orders Antigravity's report the same way", () => {
  const models = [...antigravityMenu, "Claude Sonnet 4.6 (Thinking)", "GPT-OSS 120B (Medium)"].map((model) => ({
    id: model.toLowerCase().replaceAll(" ", "-"),
    name: model,
  }));
  const { shown } = relevantModelSections(
    models,
    models.map((model) => model.id),
  );
  expect(shown.map((model) => model.name)).toEqual([
    "Gemini 4 Neon",
    "Gemini 4 Hydrogen",
    "Gemini 4 Carbon",
    "Gemini 4 Argon",
    "Gemini 3.1 Pro Preview",
    "Gemini 3.8 Flash",
    "Gemini 3.5 Flash Lite",
    "Claude Sonnet 4.6 (Thinking)",
    "GPT-OSS 120B (Medium)",
  ]);
});

test("a Preview follows the stable model of its tier and generation", () => {
  expect([...newestFirst(["Gemini 3.1 Flash Lite Preview", "Gemini 3.1 Flash Lite", "Gemini 2.5 Pro"], name)]).toEqual([
    "Gemini 3.1 Flash Lite",
    "Gemini 3.1 Flash Lite Preview",
    "Gemini 2.5 Pro",
  ]);
});

test("a promoted Gemini model is ranked with the visible rows", () => {
  expect(newestFirstInPlaces(["Gemini 3 Pro", "Gemini 3 Flash"], ["Gemini 4 Flash"], name)).toEqual({
    shown: ["Gemini 4 Flash", "Gemini 3 Pro"],
    more: ["Gemini 3 Flash"],
  });
});

test("Claude's and OpenAI's menus keep their order", () => {
  const claude = ["Opus 5.5", "Sonnet 5.5", "Haiku 5.5", "Fable 5.2"];
  const codex = ["GPT-6.2 Sol", "GPT-6.1 Terra", "GPT-6.1 Luna", "GPT-6.2 Astra"];
  expect(newestFirst(claude, name)).toBe(claude);
  expect(newestFirst(codex, name)).toBe(codex);
  expect(newestFirstInPlaces(codex, ["GPT-5.6", "GPT-6 Sol"], name)).toEqual({
    shown: codex,
    more: ["GPT-6 Sol", "GPT-5.6"],
  });
});
