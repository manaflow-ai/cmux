import { expect, test } from "bun:test";
import { isDefaultChoiceName } from "./defaultChoice";
import {
  effortWords,
  fitsKeys,
  fitsQuery,
  parseQuery,
  queryFlatWords,
  searchKeys,
  type QueryModel,
} from "./modelQuery";
import {
  compareVersions,
  matchStrength,
  newestFirst,
  newestFirstBySection,
  newestFirstInPlaces,
  versionKey,
  type VersionKey,
} from "./modelRank";
import { ModelSearchIndex, namesHarness } from "./modelSearch";

// Reference regex implementation of versionKey to verify ASCII fast-path equivalence.
const REF_DATE = /(?<!\d)((?:19|20)\d{2})[-./]?(0[1-9]|1[0-2])(?:[-./]?(0[1-9]|[12]\d|3[01]))?(?!\d)/u;
const REF_VERSION = /\d+(?:\.\d+)*(?![\p{L}\d])/u;
const refWords = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

function referenceVersionKey(name: string): VersionKey {
  const head = name.split(" · ")[0] ?? name;
  const dated = REF_DATE.exec(head);
  const date = dated ? Number(dated[1]) * 10_000 + Number(dated[2]) * 100 + Number(dated[3] ?? 0) : 0;
  const undated = dated ? head.slice(0, dated.index) + " " + head.slice(dated.index + dated[0].length) : head;
  const found = REF_VERSION.exec(undated);
  return {
    line: refWords(undated)
      .map((word) => (/\d/u.test(word) ? (/^\p{L}+(?=\d)/u.exec(word)?.[0] ?? "") : word))
      .filter(Boolean)
      .join(" "),
    version: found ? found[0].split(".").map(Number) : [],
    date,
  };
}

test("versionKey matches reference regex parser across ASCII, dates, backtracking, and Unicode", () => {
  const samples = [
    "",
    "   ",
    "---",
    "Opus 5.5",
    "Opus 5.5 · 1M context",
    "Claude Fable 5.10 · 2026-01-15",
    "Claude Fable 5.2 (2025-06-14)",
    "Claude Fable 5.2 20250614",
    "Claude Fable 2025-06",
    "Legacy 1999.12.31 Model",
    "NotADate 120250614 v2",
    "NotADate 20251301 v2",
    "DeepSeek V4.1 Flash",
    "DeepSeek R1",
    "Llama 3.3 70B Instruct",
    "GPT-4o",
    "GPT-4o mini",
    "Qwen 2.5 72B",
    "Model 4.5b",
    "Model 4.5.1b",
    "Model 4.50b",
    "Model 4.5.",
    "Model 4.5.b",
    "Model 123b 6.7",
    "Model 70B 1M 4o",
    "Model v4a 2.1",
    "Model 999999999999999999999",
    "Model 12345678901234567.89",
    "claude-opus model 123 v4",
    "Claude Fable Latest",
    "Claude Fable Beta Latest",
    "Default (Claude Code's choice)",
    "Claude Café 5.2",
    "Модель 3.1 (2026-03-01)",
    "モデル 2.0 70B",
    "Éclair V2.3b · 1M",
  ];
  for (const sample of samples) {
    expect(versionKey(sample), sample).toEqual(referenceVersionKey(sample));
  }
});

test("isDefaultChoiceName fast path matches word-boundary regex semantics", () => {
  expect(isDefaultChoiceName(undefined)).toBe(false);
  expect(isDefaultChoiceName("")).toBe(false);
  expect(isDefaultChoiceName("def")).toBe(false);
  expect(isDefaultChoiceName("Default")).toBe(true);
  expect(isDefaultChoiceName("default")).toBe(true);
  expect(isDefaultChoiceName("DEFAULT (agent's choice)")).toBe(true);
  expect(isDefaultChoiceName("Default-model")).toBe(true);
  expect(isDefaultChoiceName("Defaults")).toBe(false);
  expect(isDefaultChoiceName("Defaulted")).toBe(false);
  expect(isDefaultChoiceName("Opus 5.5")).toBe(false);
});

test("matchStrength handles single-char, multi-word, punctuation-bridging, and Unicode queries", () => {
  expect(matchStrength("Opus 5.5", [])).toBe(0);
  expect(matchStrength("Opus 5.5", ["opus", "5.5"])).toBe(0);
  expect(matchStrength("Opus 5.5", ["opus55"])).toBe(0);
  expect(matchStrength("Opus", ["opus"])).toBe(1); // unversioned whole name stays tier 1
  expect(matchStrength("Opus 5.5", ["o"])).toBe(1);
  expect(matchStrength("Sonnet 5", ["o"])).toBe(2);
  expect(matchStrength("Gemini 3", ["o"])).toBe(3);
  expect(matchStrength("Claude Opus 5.5", ["op"])).toBe(1);
  expect(matchStrength("Claude Sonnet 5", ["op"])).toBe(3);
  expect(matchStrength("O-P 5.5", ["op"])).toBe(1);
  expect(matchStrength("Foo O-P 5.5", ["op"])).toBe(1);
  expect(matchStrength("A-O-P 5.5", ["op"])).toBe(1);
  expect(matchStrength("Foo Bar", ["o", "b"])).toBe(2);
  expect(matchStrength("Foo Bar", ["o", "z"])).toBe(3);
  expect(matchStrength("Hi-Fi 2", ["-"])).toBe(2);
  expect(matchStrength("Hi-Fi 2", ["-", "fi"])).toBe(2);
  expect(matchStrength("Hi-Fi 2", ["-", "zzz"])).toBe(3);
  expect(matchStrength("Opus 5.5", ["-"])).toBe(3);
  expect(matchStrength("Café 5.2", ["café"])).toBe(1);
  expect(matchStrength("Café 5.2", ["café", "5.2"])).toBe(0);
  expect(matchStrength("Модель 3.1", ["мод"])).toBe(1);
});

test("newestFirst preserves identity when unchanged, handles alias folding, defaults, and arbitrary strengths", () => {
  const already = [{ name: "Fable 5.2" }, { name: "Fable 5.1" }, { name: "Fable 5" }];
  expect(newestFirst(already, (r) => r.name)).toBe(already);

  const aliased = [
    { name: "Default (model's choice)" },
    { name: "Claude Fable Beta Latest" },
    { name: "Claude Fable 5" },
    { name: "Claude Fable 5.2" },
    { name: "Other Latest" },
  ];
  expect(newestFirst(aliased, (r) => r.name).map((r) => r.name)).toEqual([
    "Default (model's choice)",
    "Claude Fable 5.2",
    "Claude Fable 5",
    "Claude Fable Beta Latest",
    "Other Latest",
  ]);

  // Non-small-int strengths exercise the general fallback sort path.
  const scored = [
    { name: "Fable 5", s: 12.5 },
    { name: "Fable 5.2", s: 12.5 },
    { name: "Sonnet 4", s: -3.5 },
    { name: "Sonnet 4.5", s: -3.5 },
  ];
  expect(
    newestFirst(
      scored,
      (r) => r.name,
      (r) => r.s,
    ).map((r) => r.name),
  ).toEqual(["Sonnet 4.5", "Sonnet 4", "Fable 5.2", "Fable 5"]);

  expect(compareVersions(versionKey("Fable 5.2.1"), versionKey("Fable 5.2"))).toBeLessThan(0);
  expect(compareVersions(versionKey("Fable 5.2 2026-02-01"), versionKey("Fable 5.2 2026-01-01"))).toBeLessThan(0);
});

test("newestFirstBySection and newestFirstInPlaces keep section order and upgrade folded versions", () => {
  const rows = [
    { h: "A", name: "Opus 5" },
    { h: "A", name: "Opus 5.5" },
    { h: "B", name: "GPT 5.1" },
    { h: "B", name: "GPT 5.2" },
  ];
  expect(
    newestFirstBySection(
      rows,
      (r) => r.h,
      (r) => r.name,
    ).map((r) => r.name),
  ).toEqual(["Opus 5.5", "Opus 5", "GPT 5.2", "GPT 5.1"]);
  const sorted = [rows[1]!, rows[0]!, rows[3]!, rows[2]!];
  expect(
    newestFirstBySection(
      sorted,
      (r) => r.h,
      (r) => r.name,
    ),
  ).toBe(sorted);

  const placed = newestFirstInPlaces(
    [{ name: "Fable 5.1" }, { name: "Default" }],
    [{ name: "Fable 5.2" }, { name: "Fable 5" }],
    (r) => r.name,
  );
  expect(placed.shown.map((r) => r.name)).toEqual(["Fable 5.2", "Default"]);
  expect(placed.more.map((r) => r.name)).toEqual(["Fable 5.1", "Fable 5"]);
});

test("ModelSearchIndex reuses SearchIndex on identical cloned catalogs and returns current row instances", () => {
  const makeEntries = (): { name: string; own: boolean; modes: string[]; models: QueryModel[] }[] => [
    {
      name: "Claude Code",
      own: true,
      modes: ["ultracode"],
      models: [
        { id: "claude-opus-5", name: "Opus 5", efforts: ["low", "high", "xhigh"] },
        { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh"], fast: true },
      ],
    },
    {
      name: "OpenRouter",
      own: false,
      modes: [],
      models: [
        { id: "anthropic/claude-opus-5", name: "Opus 5" },
        { id: "anthropic/claude-sonnet-5", name: "Sonnet 5" },
      ],
    },
  ];
  const ownFn = (e: { own: boolean }) => e.own;
  const modesFn = (e: { modes: string[] }) => e.modes;
  const entries1 = makeEntries();
  const entries2 = makeEntries();
  const efforts = effortWords(entries1.flatMap((e) => e.models));

  const idx1 = new ModelSearchIndex(
    entries1,
    (e) => e.models,
    (e) => e.name,
    { own: ownFn, modes: modesFn },
  );
  const r1 = idx1.find(parseQuery("opus", efforts));
  expect(r1[0]!.entry).toBe(entries1[0]!);
  expect(r1[0]!.model).toBe(entries1[0]!.models[1]!);

  // Second index with brand-new cloned objects but identical catalog values reuses text index & cache.
  const idx2 = new ModelSearchIndex(
    entries2,
    (e) => e.models,
    (e) => e.name,
    { own: ownFn, modes: modesFn },
  );
  // Cached query returns entries2/models2 references (not stale entries1).
  const r2Cached = idx2.find(parseQuery("opus", efforts));
  expect(r2Cached[0]!.entry).toBe(entries2[0]!);
  expect(r2Cached[0]!.model).toBe(entries2[0]!.models[1]!);
  // Uncached query (with level + mode) on reused text index also returns entries2/models2 references.
  const r2Uncached = idx2.find(parseQuery("opus ultracode fast", efforts));
  expect(r2Uncached.length).toBeGreaterThan(0);
  expect(r2Uncached[0]!.entry).toBe(entries2[0]!);
  expect(r2Uncached[0]!.model).toBe(entries2[0]!.models[1]!);
  // Empty query on reused text index returns current rows.
  const r2Empty = idx2.findInOrder(parseQuery("", efforts));
  expect(r2Empty.length).toBe(4);
  expect(r2Empty[0]!.entry).toBe(entries2[0]!);

  expect(namesHarness("GitHub Copilot", ["copilot"])).toBe(true);
  expect(namesHarness("GitHub Copilot", ["c"])).toBe(false);
  expect(namesHarness("Café Runner", ["café"])).toBe(true);
});

test("fitsQuery matches fitsKeys(searchKeys(...)) across ASCII, Unicode, reversed ids, and spaces", () => {
  const models: { model: QueryModel; harness: string }[] = [
    {
      model: { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "high"], fast: true },
      harness: "Claude Code",
    },
    { model: { id: "gpt-6.2-astra", name: "GPT-6.2 Astra", efforts: ["medium"], fast: false }, harness: "Codex" },
    { model: { id: "openrouter/café-3", name: "Café 3.1", efforts: ["High"] }, harness: "OpenRouter" },
    { model: { id: "tr/istanbul-1", name: "İstanbul 1" }, harness: "Router" },
    { model: { id: "plain", name: "Plain Model" }, harness: "Local" },
  ];
  const efforts = effortWords(models.map((m) => m.model));
  const queries = [
    "",
    "o",
    "m",
    "opus",
    "OPUS 5.5",
    "opus55",
    "opus high fast",
    "astra-6.2",
    "astra-6.2 medium",
    "astra-6.2 fast",
    "café",
    "cafe",
    "istanbul",
    "codex gpt62",
    "nonexistent",
  ];
  for (const raw of queries) {
    const parsed = parseQuery(raw, efforts);
    const flatWords = queryFlatWords(parsed);
    for (const { model, harness } of models) {
      const expected = fitsKeys(searchKeys(model, harness), model, parsed, flatWords);
      expect(fitsQuery(model, harness, parsed), `${raw} @ ${model.id}`).toBe(expected);
    }
  }
  // Synthetic query word containing a space falls back cleanly.
  const spaced = { words: ["opus 5.5"] };
  expect(fitsQuery(models[0]!.model, models[0]!.harness, spaced)).toBe(
    fitsKeys(searchKeys(models[0]!.model, models[0]!.harness), models[0]!.model, spaced, queryFlatWords(spaced)),
  );
});
