import { expect, test } from "bun:test";
import routers from "../../../test/fixtures/lawrence-router-models.json";
import {
  effortWords,
  fitsKeys,
  fitsQuery,
  matchingModels,
  narrows,
  parseQuery,
  queryFlatWords,
  settledWords,
  type ParsedQuery,
  type SearchKeys,
} from "./modelQuery";
import { matchStrength, newestFirstBySection } from "./modelRank";
import { ModelSearchIndex } from "./modelSearch";

type Model = { id: string; name: string; efforts?: string[]; fast?: boolean };
type Entry = { name: string; models: Model[] };

const entries: Entry[] = [
  {
    name: "Claude Code",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high"] },
      { id: "claude-sonnet-5", name: "Sonnet 5", efforts: ["low", "high"], fast: false },
      { id: "claude-haiku-4-5", name: "Haiku 4.5" },
    ],
  },
  {
    name: "Codex",
    models: [
      { id: "gpt-5-mini", name: "GPT-5 mini", efforts: ["minimal", "low", "medium", "high"] },
      { id: "gpt-5.5", name: "GPT-5.5", efforts: ["low", "medium", "high"], fast: true },
      ...Array.from({ length: 200 }, (_, index) => ({ id: `router/m-${index}`, name: `Model ${index} hi-fi` })),
    ],
  },
];
const efforts = effortWords(entries.flatMap((entry) => entry.models));
// The full pass the picker made before the index: matchingModels over every model, with its
// fallback for an effort word still being typed, then each harness's rows in the picker's order
// (modelRank.ts) by the words they were found with.
const full = (query: string) => {
  const parsed = parseQuery(query, efforts);
  const fits = ({ model, entry }: { model: Model; entry: Entry }, words: ParsedQuery) =>
    fitsQuery(model, entry.name, words);
  const found = matchingModels(
    entries.flatMap((entry) => entry.models.map((model) => ({ model, entry }))),
    parsed,
    fits,
  );
  const words = found[0] && !fits(found[0], parsed) ? settledWords(parsed) : parsed.words;
  return newestFirstBySection(
    found,
    (row) => row.entry,
    (row) => row.model.name,
    (row) => matchStrength(row.model.name, words),
  ).map(({ model }) => model.id);
};

test("the index finds what a full pass finds, in the same order, however the query was reached", () => {
  const index = new ModelSearchIndex(
    entries,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  // Typing on, deleting, an effort word ("h" then "hi" then "high"), fast mode, punctuation and
  // spaces ignored, a word that only its compact form matches, and back again.
  const steps = [
    "o",
    "op",
    "opu",
    "opus",
    "opus ",
    "opus 5",
    "opus 5.",
    "opus 5.5",
    "opus 5.",
    "opus",
    "o",
    "",
    "g",
    "gp",
    "gpt",
    "gpt5",
    "gpt5 h",
    "gpt5 hi",
    "gpt5 hig",
    "gpt5 high",
    "gpt5 high fast",
    "gpt5 high",
    "m",
    "mo",
    "model 1",
    "model 12",
    "model 1",
    "hi",
    "hi-",
    "hi-f",
    "hi-fi",
    "hifi",
    "-",
    "-f",
    "c",
    "co",
    "cod",
    "code",
    "codex",
    "codex m",
    "codex mi",
    "codex min",
    "codex mini",
    "codex mi",
  ];
  for (const query of steps) {
    const found = index.find(parseQuery(query, efforts)).map((row) => row.model.id);
    expect(found, JSON.stringify(query)).toEqual(full(query));
  }
});

test("a query narrows an earlier one only when every match of it is one of the earlier's", () => {
  const q = (text: string) => parseQuery(text, efforts);
  expect(narrows(q("op"), q("opu"))).toBe(true);
  expect(narrows(q("opus"), q("opus 5"))).toBe(true);
  expect(narrows(q("gpt5"), q("gpt5 high"))).toBe(true);
  expect(narrows(q("gpt5 high"), q("gpt5 high fast"))).toBe(true);
  expect(narrows(q("opus 5"), q("opus"))).toBe(false);
  expect(narrows(q("opu"), q("op"))).toBe(false);
  // "hi" is an effort, not a word: the word "h" is gone.
  expect(narrows(q("gpt5 h"), q("gpt5 hi"))).toBe(false);
  expect(narrows(q("gpt5 high"), q("gpt5"))).toBe(false);
  // A word with no letters or digits matches as typed only.
  expect(narrows(q("-"), q("-f"))).toBe(false);
  // "astra-6.2" also names "gpt-6.2-astra", which "astra-6" before it did not match.
  expect(narrows(q("astra-6"), q("astra-6.2"))).toBe(false);
});

test("typing a family-version word on finds the model its reversed id names", () => {
  const index = new ModelSearchIndex(
    [{ name: "Codex", models: [{ id: "gpt-6.2-astra", name: "Astra" }] }],
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const ids = (query: string) => index.find(parseQuery(query, efforts)).map((row) => row.model.id);
  expect(ids("astra-6")).toEqual([]);
  expect(ids("astra-6.2")).toEqual(["gpt-6.2-astra"]);
});

test("an effort word still being typed keeps the models the rest of the query finds", () => {
  const index = new ModelSearchIndex(
    entries,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const ids = (query: string) => index.find(parseQuery(query, efforts)).map((row) => row.model.id);
  // "m" on the way to "medium": Opus stays listed while it is typed, as the full picker kept it.
  expect(ids("opus 5.5 m")).toEqual(["claude-opus-5-5"]);
  expect(ids("opus 5.5 med")).toEqual(["claude-opus-5-5"]);
  expect(ids("opus 5.5 medium")).toEqual(["claude-opus-5-5"]);
});

// Lawrence 2026-12-03 ("make search heuristic put bigger numbers first"): the full picker's search
// lists each harness's matches with a line's higher versions first, however the query was reached.
test("the index lists each harness's bigger versions first, harnesses in catalog order", () => {
  const fable: Entry[] = [
    {
      name: "Claude Code",
      models: [
        { id: "claude-fable-5-1", name: "Fable 5.1" },
        { id: "claude-fable-5-2", name: "Fable 5.2" },
        { id: "claude-fable-5", name: "Fable 5" },
      ],
    },
    {
      name: "OpenCode",
      models: [
        { id: "openrouter/anthropic/claude-fable-5", name: "Claude Fable 5" },
        { id: "openrouter/anthropic/claude-fable-5.1", name: "Claude Fable 5.1" },
        { id: "openrouter/anthropic/claude-fable-5.2", name: "Claude Fable 5.2" },
        { id: "fable-5-9", name: "Fable 5.9" },
        { id: "fable-5-10", name: "Fable 5.10" },
      ],
    },
  ];
  const index = new ModelSearchIndex(
    fable,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const names = (query: string) =>
    index.find(parseQuery(query, effortWords([]))).map((row) => `${row.entry.name}: ${row.model.name}`);
  const expected = [
    "Claude Code: Fable 5.2",
    "Claude Code: Fable 5.1",
    "Claude Code: Fable 5",
    "OpenCode: Claude Fable 5.2",
    "OpenCode: Claude Fable 5.1",
    "OpenCode: Claude Fable 5",
    "OpenCode: Fable 5.10",
    "OpenCode: Fable 5.9",
  ];
  for (const step of ["f", "fa", "fab", "fabl"]) names(step);
  expect(names("fable")).toEqual(expected);
  // The same order typed at once, and the same array for the same query.
  const fresh = new ModelSearchIndex(
    fable,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(fresh.find(parseQuery("fable", effortWords([]))).map((row) => `${row.entry.name}: ${row.model.name}`)).toEqual(
    expected,
  );
  expect(index.find(parseQuery("fable", effortWords([])))).toBe(index.find(parseQuery("fable", effortWords([]))));
  // The whole name typed stays first.
  expect(names("fable 5").slice(0, 3)).toEqual([
    "Claude Code: Fable 5",
    "Claude Code: Fable 5.2",
    "Claude Code: Fable 5.1",
  ]);
});

// A router lists thousands of models whose id is their name (cmux#74194: Pi's and OpenCode's lists ten
// times over held 21 MB, and the page's first collection came on a key). Each model's keys hold its name
// once, and a harness's name once for all its models; a query finds what one text of name, id and
// harness name found.
test("a router model's search keys hold its name once and share its harness's", () => {
  const router: Entry = { name: "Pi", models: routers.pi.map((id) => ({ id, name: id })) };
  const all = [...entries, router];
  const index = new ModelSearchIndex(
    all,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const routed = index.rows.filter((row) => row.entry === router);
  expect(routed.length).toBeGreaterThan(100);
  for (const row of routed) expect(row.keys.text).toBe(row.model.id.toLowerCase());
  expect(new Set(routed.map((row) => row.keys.harness)).size).toBe(1);
  // The keys before: name, id and harness name in one text, and the same with only letters and digits.
  const compact = (text: string) => text.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");
  const before = (model: Model, harness: string): SearchKeys => ({
    text: `${model.name} ${model.id} ${harness}`.toLowerCase(),
    flat: `${compact(model.name)} ${compact(model.id)} ${compact(harness)}`,
    harness: { text: "", flat: "" },
  });
  const queries = [
    "o",
    "op",
    "opus",
    "pi",
    "claude",
    "code",
    "claude code",
    "5.5",
    "gpt-5",
    "gpt5",
    "openai/",
    "hi-fi",
  ];
  for (const query of queries) {
    const parsed = parseQuery(query, new Set());
    const flats = queryFlatWords(parsed);
    const expected = all.flatMap((entry) =>
      entry.models.filter((model) => fitsKeys(before(model, entry.name), model, parsed, flats)),
    );
    expect(expected.length, query).toBeGreaterThan(0);
    expect(
      index.matches(parsed).map((row) => row.model),
      query,
    ).toEqual(expected);
  }
});
