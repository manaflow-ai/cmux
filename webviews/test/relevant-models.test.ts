import { expect, test } from "bun:test";
import { relevantModelSections } from "../src/agent-session/acpmux/relevantModels";

const ids = (rows: readonly { id: string }[]) => rows.map((row) => row.id);
// Twelve lines, one model each: a line's versions order themselves (the first test below).
const models = [
  "Alpha",
  "Bravo",
  "Charlie",
  "Delta",
  "Echo",
  "Foxtrot",
  "Golf",
  "Hotel",
  "India",
  "Juliett",
  "Kilo",
  "Lima",
].map((name, index) => ({ id: `model-${index}`, name }));

// Lawrence 2026-12-03: "make search heuristic put bigger numbers first since usually we want models
// with bigger numbers", then that his Claude Code tab still showed Fable 5.1 where he wants 5.2. The
// harness's menu sets the order of its lines; within one line the higher version goes first, and
// takes the place the menu gave an older one. The agent's Default stays where the menu put it.
test("the harness's menu orders its lines; within a line the bigger version goes first, in its place", () => {
  const catalog = [
    { id: "default", name: "Default" },
    { id: "opus-5-5", name: "Opus 5.5" },
    { id: "sonnet-5-5", name: "Sonnet 5.5" },
    { id: "fable-5-2", name: "Fable 5.2" },
    { id: "fable-5-1", name: "Fable 5.1" },
    { id: "fable-5", name: "Fable 5" },
    { id: "fable-5-9", name: "Fable 5.9" },
    { id: "fable-5-10", name: "Fable 5.10" },
  ];
  // The menu names Fable 5.1, the catalog also has 5.2: 5.2 takes 5.1's row, Sonnet stays before Opus.
  const menu = relevantModelSections(catalog.slice(0, 6), ["default", "fable-5-1", "sonnet-5-5", "opus-5-5"]);
  expect(ids(menu.shown)).toEqual(["default", "fable-5-2", "sonnet-5-5", "opus-5-5"]);
  expect(ids(menu.more)).toEqual(["fable-5-1", "fable-5"]);
  // 5.10 above 5.9, whatever order the menu names them in.
  expect(ids(relevantModelSections(catalog, ["fable-5-9", "fable-5-10"]).shown)).toEqual(["fable-5-10", "fable-5-9"]);
});

test("only a strictly bigger version of the same line takes a menu row; the running model stays", () => {
  const catalog = [
    { id: "sonnet-4", name: "Sonnet 4" },
    { id: "fable-latest", name: "Claude Fable Latest" },
    { id: "gpt-4o", name: "GPT-4o" },
    { id: "opus-wide", name: "Opus 5.5 · 1M context" },
    { id: "fable-5-1", name: "Fable 5.1" },
    { id: "sonnet-4-20250514", name: "Sonnet 4 2025-05-14" },
    { id: "claude-fable-5-2", name: "Claude Fable 5.2" },
    { id: "gpt-4", name: "GPT-4" },
    { id: "opus-5-6", name: "Opus 5.6" },
    { id: "fable-5-2", name: "Fable 5.2" },
  ];
  const top = ["sonnet-4", "fable-latest", "gpt-4o", "opus-wide", "fable-5-1"];
  // A dated snapshot, a numbered release beside an alias, an older number beside GPT-4o, and another
  // detail never take a row; Fable 5.2 takes Fable 5.1's.
  expect(ids(relevantModelSections(catalog, top).shown)).toEqual([
    "sonnet-4",
    "fable-latest",
    "gpt-4o",
    "opus-wide",
    "fable-5-2",
  ]);
  // The chat runs Fable 5.1: it keeps its row, after the bigger version.
  expect(ids(relevantModelSections(catalog, top, "fable-5-1").shown)).toEqual([
    ...top.slice(0, 4),
    "fable-5-2",
    "fable-5-1",
  ]);
});

test("a bigger version the person can't pick never takes the menu's row", () => {
  const catalog = [
    { id: "fable-5-2", name: "Fable 5.2", unavailable: "Not on your plan" },
    { id: "fable-5-1", name: "Fable 5.1" },
  ];
  const result = relevantModelSections(catalog, ["fable-5-1"]);
  expect(ids(result.shown)).toEqual(["fable-5-1"]);
  expect(ids(result.more)).toEqual(["fable-5-2"]);
});

test("the harness's menu order wins over catalog order across lines, without a fixed count", () => {
  const lines = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"].map((name) => ({
    id: name.toLowerCase(),
    name,
  }));
  for (const top of [["bravo", "alpha"], ids(lines).reverse()]) {
    const result = relevantModelSections(lines, top);
    expect(ids(result.shown)).toEqual(top);
    expect(ids(result.more)).toEqual(ids(lines).filter((id) => !top.includes(id)));
  }
});

test("the harness's menu includes each model once and leaves its other models folded", () => {
  const result = relevantModelSections(models, ["model-2", "model-2", "model-8"]);
  expect(ids(result.shown)).toEqual(["model-2", "model-8"]);
  expect(ids(result.more)).toContain("model-0");
});

test("a provider alias names the same grouped row and unavailable models stay folded", () => {
  const grouped = {
    id: "provider-a/opus",
    name: "Opus",
    offers: [
      { id: "provider-a/opus", release: "opus-5" },
      { id: "provider-b/opus", unavailable: "Signed out" },
    ],
  };
  const blocked = { id: "blocked", name: "Blocked", unavailable: "No access" };
  const result = relevantModelSections(
    [grouped, blocked, ...models],
    ["opus-5", "provider-b/opus", "blocked", "absent"],
  );
  expect(result.shown).toEqual([grouped]);
  expect(result.more).toEqual([blocked, ...models]);
});

// https://github.com/manaflow-ai/cmux/issues/29915: Codex reports its whole live list as its menu,
// so its tab listed 13 models flat while Claude's folded the rest under Legacy models.
test("a harness menu that lists older versions of a catalog family folds them, keeping variants", () => {
  const catalog = [
    { id: "gpt-6.1-sol", name: "GPT-6.1 Sol", family: "Sol" },
    { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra" },
    { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol" },
    { id: "gpt-5.6-terra", name: "GPT-5.6 Terra", family: "Terra" },
    { id: "gpt-6-astra", name: "GPT-6 Astra", family: "Astra" },
    { id: "gpt-5.5", name: "GPT-5.5", family: "GPT" },
    { id: "opus[1m]", name: "Opus 5.5 · 1M context", family: "Opus", release: "claude-opus-5-5" },
    { id: "opus", name: "Opus 5.5", family: "Opus", release: "claude-opus-5-5" },
    { id: "plain", name: "Plain", family: "Opus" },
  ];
  const result = relevantModelSections(catalog, ids(catalog));
  expect(ids(result.shown)).toEqual([
    "gpt-6.1-sol",
    "gpt-6.1-terra",
    "gpt-6-astra",
    "gpt-5.5",
    "opus[1m]",
    "opus",
    "plain",
  ]);
  expect(ids(result.more)).toEqual(["gpt-6-sol", "gpt-5.6-terra"]);
});

test("a vendor-wide family folds within one product line only", () => {
  const catalog = [
    { id: "openai/gpt-6.1-sol", name: "GPT-6.1 Sol", family: "OpenAI" },
    { id: "openai/gpt-6-astra", name: "GPT-6 Astra", family: "OpenAI" },
    { id: "openai/gpt-5.4-mini", name: "GPT-5.4 mini", family: "OpenAI" },
    { id: "openai/gpt-6-sol", name: "GPT-6 Sol", family: "OpenAI" },
    { id: "gpt-5.6", name: "GPT-5.6", family: "Sol" },
    { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol" },
  ];
  const result = relevantModelSections(catalog, ids(catalog));
  // One brand's newest generation first (modelRank.ts): GPT-6 Sol comes up beside GPT-6 Astra.
  expect(ids(result.shown)).toEqual([
    "openai/gpt-6.1-sol",
    "openai/gpt-6-astra",
    "gpt-6-sol",
    "openai/gpt-5.4-mini",
    "gpt-5.6",
  ]);
  expect(ids(result.more)).toEqual(["openai/gpt-6-sol"]);
});

test("the running model keeps its row and a dated snapshot never folds its alias", () => {
  const catalog = [
    { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra" },
    { id: "gpt-5.6-terra", name: "GPT-5.6 Terra", family: "Terra" },
    { id: "claude-opus-4-5-20251101", name: "", family: "Opus" },
    { id: "claude-opus-4-5", name: "", family: "Opus" },
  ];
  const result = relevantModelSections(catalog, ids(catalog), "gpt-5.6-terra");
  expect(ids(result.shown)).toEqual(ids(catalog));
  expect(ids(relevantModelSections(catalog, ids(catalog)).more)).toEqual(["gpt-5.6-terra"]);
});

test("without a harness menu, newest provider families are inferred without model-name allowlists", () => {
  const catalog = [
    { id: "gpt-6-sol", name: "GPT-6-Sol" },
    { id: "gpt-6.1-sol", name: "GPT-6.1-Sol" },
    { id: "gpt-6-astra", name: "GPT-6-Astra" },
    { id: "gpt-5.6-terra", name: "GPT-5.6-Terra" },
    { id: "gpt-6.1-terra", name: "GPT-6.1-Terra" },
    { id: "gpt-6-luna", name: "GPT-6-Luna" },
    { id: "gpt-6.1-luna", name: "GPT-6.1-Luna" },
  ];
  expect(ids(relevantModelSections(catalog, undefined).shown)).toEqual([
    "gpt-6.1-sol",
    "gpt-6.1-terra",
    "gpt-6.1-luna",
    "gpt-6-astra",
  ]);
});

test("catalog family metadata is authoritative and context variants do not duplicate its newest row", () => {
  const catalog = [
    { id: "wide[1m]", name: "Opus 5.5 · 1M context", family: "Opus" },
    { id: "opus-old", name: "Opus 4.1", family: "Opus" },
    { id: "opus", name: "Opus 5.5", family: "Opus" },
    { id: "sonnet", name: "Sonnet 5.5", family: "Sonnet" },
    { id: "haiku", name: "Haiku 5.5", family: "Haiku" },
    { id: "fable", name: "Fable 5.1", family: "Fable" },
  ];
  expect(ids(relevantModelSections(catalog, undefined).shown)).toEqual(["opus", "sonnet", "haiku", "fable"]);
});

test("a different provider's same family name remains distinct", () => {
  const catalog = [
    { id: "openrouter/qwen/coder-3", name: "Coder 3", family: "Coder" },
    { id: "openrouter/mistral/coder-2", name: "Coder 2", family: "Coder" },
  ];
  expect(relevantModelSections(catalog, undefined).shown).toEqual(catalog);
});

// Nov 9: Claude Code listed claude-fable-5-2 before the catalog knew it. The new release has no
// catalog family, so it never led its line: Fable 5.1 stayed beside it and Fable 5.2 read as an
// unrelated model. A release the catalog lacks takes the family its id's line already has.
test("a release the catalog has not seen leads its line and folds the older version", () => {
  const menu = [
    { id: "opus", name: "Opus 5.5", family: "Opus", release: "claude-opus-5-5" },
    { id: "claude-fable-5-2", name: "Claude Fable 5.2" },
    { id: "claude-fable-5-1", name: "Fable 5.1", family: "Fable" },
    { id: "claude-fable-5", name: "Fable 5", family: "Fable" },
    { id: "sonnet", name: "Sonnet 5.5", family: "Sonnet", release: "claude-sonnet-5-5" },
  ];
  const result = relevantModelSections(menu, ids(menu));
  expect(ids(result.shown)).toEqual(["opus", "claude-fable-5-2", "sonnet"]);
  expect(ids(result.more)).toEqual(["claude-fable-5-1", "claude-fable-5"]);
});
